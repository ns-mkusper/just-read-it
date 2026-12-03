import 'dart:convert';
import 'dart:typed_data';

/// WAV bytes and the exact lengths of the inserted silence in sample frames.
class WavSilenceResult {
  const WavSilenceResult({
    required this.bytes,
    required this.prefixFrames,
    required this.suffixFrames,
    required this.sampleRate,
  });

  final Uint8List bytes;
  final int prefixFrames;
  final int suffixFrames;
  final int sampleRate;

  /// The prefix length rounded to the nearest microsecond, for APIs using
  /// [Duration]. Its exact value in seconds is [prefixFrames] / [sampleRate];
  /// a sample frame is not always representable as a whole microsecond.
  Duration get prefixDuration => Duration(
        microseconds: (prefixFrames * 1000000 + sampleRate ~/ 2) ~/ sampleRate,
      );
}

/// Inserts silence before and after uncompressed PCM or IEEE-float WAV audio.
///
/// Requested durations are rounded to the nearest whole sample frame. The
/// result reports the actual prefix frame count and sample rate so consumers
/// can shift engine-provided timing markers without estimating word timings.
///
/// Supports integer PCM at 8, 16, 24 or 32 bits and IEEE float at 32 or 64
/// bits, including WAVE_FORMAT_EXTENSIBLE with verified PCM/float subtypes.
/// Safe ancillary chunks and their padding are preserved, and `fact`
/// sample counts are updated. Unsupported chunks, including positional metadata
/// that would need rewriting, are rejected rather than silently invalidated.
/// Invalid or unsupported WAVs throw [FormatException]. Negative durations
/// throw [ArgumentError].
WavSilenceResult insertWavSilence(
  Uint8List wavBytes, {
  Duration before = Duration.zero,
  Duration after = Duration.zero,
}) {
  if (before.isNegative || after.isNegative) {
    throw ArgumentError('Silence durations must not be negative.');
  }
  Never invalid(String message) => throw FormatException(message);
  if (wavBytes.length < 12) invalid('Truncated WAV header.');
  final data = ByteData.sublistView(wavBytes);
  String idAt(int offset) =>
      ascii.decode(wavBytes.sublist(offset, offset + 4), allowInvalid: true);
  if (idAt(0) != 'RIFF' || idAt(8) != 'WAVE') {
    invalid('Expected a RIFF WAVE file.');
  }
  if (data.getUint32(4, Endian.little) + 8 != wavBytes.length) {
    invalid('Invalid RIFF length.');
  }

  final chunks = <_WavChunk>[];
  _WavChunk? formatChunk;
  _WavChunk? audioChunk;
  _WavChunk? factChunk;
  var offset = 12;
  while (offset < wavBytes.length) {
    if (wavBytes.length - offset < 8) invalid('Truncated WAV chunk header.');
    final id = idAt(offset);
    final size = data.getUint32(offset + 4, Endian.little);
    final start = offset + 8;
    final end = start + size;
    final next = end + (size & 1);
    if (next > wavBytes.length) invalid('Truncated WAV chunk or padding.');
    final chunk = _WavChunk(id, offset, start, size, next);
    switch (id) {
      case 'fmt ':
        if (formatChunk != null) invalid('Multiple fmt chunks.');
        formatChunk = chunk;
      case 'data':
        if (audioChunk != null) invalid('Multiple data chunks.');
        audioChunk = chunk;
      case 'fact':
        if (factChunk != null || size != 4) invalid('Invalid fact chunk.');
        factChunk = chunk;
      case 'JUNK':
      case 'PAD ':
        break;
      case 'LIST':
        // INFO contains descriptive metadata, not sample positions. Validate
        // nested chunk lengths instead of copying a malformed list.
        if (size < 4 || idAt(start) != 'INFO') {
          invalid('Unsupported LIST chunk.');
        }
        var item = start + 4;
        while (item < end) {
          if (end - item < 8) invalid('Truncated INFO item.');
          final itemSize = data.getUint32(item + 4, Endian.little);
          item += 8 + itemSize + (itemSize & 1);
          if (item > end) invalid('Truncated INFO item or padding.');
        }
      default:
        invalid('Unsupported WAV chunk: $id.');
    }
    chunks.add(chunk);
    offset = next;
  }
  if (formatChunk == null || audioChunk == null) {
    invalid('Missing fmt or data chunk.');
  }
  final fmt = formatChunk;
  final audio = audioChunk;
  if (fmt.size < 16) invalid('Unsupported or invalid fmt chunk.');
  final formatTag = data.getUint16(fmt.start, Endian.little);
  final channels = data.getUint16(fmt.start + 2, Endian.little);
  final sampleRate = data.getUint32(fmt.start + 4, Endian.little);
  final byteRate = data.getUint32(fmt.start + 8, Endian.little);
  final blockAlign = data.getUint16(fmt.start + 12, Endian.little);
  final bits = data.getUint16(fmt.start + 14, Endian.little);
  var format = formatTag;
  if (formatTag == 0xfffe) {
    if (fmt.size < 40) invalid('Truncated extensible fmt chunk.');
    final extensionSize = data.getUint16(fmt.start + 16, Endian.little);
    if (extensionSize < 22 || extensionSize != fmt.size - 18) {
      invalid('Invalid extensible fmt extension size.');
    }
    final validBits = data.getUint16(fmt.start + 18, Endian.little);
    // A zero value leaves precision unspecified; the subtype and container
    // width still determine the silence representation.
    if (validBits > bits) {
      invalid('Invalid extensible valid bits.');
    }
    final channelMask = data.getUint32(fmt.start + 20, Endian.little);
    var maskBits = channelMask;
    var speakerCount = 0;
    while (maskBits != 0) {
      maskBits &= maskBits - 1;
      speakerCount++;
    }
    if ((channelMask & ~0x3ffff) != 0 ||
        (channelMask != 0 && speakerCount != channels)) {
      invalid('Invalid extensible channel mask.');
    }
    format = data.getUint32(fmt.start + 24, Endian.little);
    const guidTail = [0, 0, 0x10, 0, 0x80, 0, 0, 0xaa, 0, 0x38, 0x9b, 0x71];
    for (var i = 0; i < guidTail.length; i++) {
      if (wavBytes[fmt.start + 28 + i] != guidTail[i]) {
        invalid('Unsupported extensible subtype GUID.');
      }
    }
  } else {
    if (fmt.size != 16 && fmt.size != 18) {
      invalid('Unsupported or invalid fmt chunk.');
    }
    if (fmt.size == 18 && data.getUint16(fmt.start + 16, Endian.little) != 0) {
      invalid('Unsupported or truncated fmt extension.');
    }
  }
  if (!((format == 1 && [8, 16, 24, 32].contains(bits)) ||
          (format == 3 && [32, 64].contains(bits))) ||
      channels == 0 ||
      sampleRate == 0 ||
      blockAlign != channels * (bits ~/ 8) ||
      byteRate != sampleRate * blockAlign ||
      audio.size % blockAlign != 0) {
    invalid('Unsupported or invalid PCM format or audio frames.');
  }
  final originalFrames = audio.size ~/ blockAlign;
  if (factChunk != null &&
      data.getUint32(factChunk.start, Endian.little) != originalFrames) {
    invalid('fact sample count does not match audio.');
  }

  int framesFor(Duration duration) {
    final frames =
        (BigInt.from(duration.inMicroseconds) * BigInt.from(sampleRate) +
                BigInt.from(500000)) ~/
            BigInt.from(1000000);
    if (frames > BigInt.from(0xffffffff)) invalid('Silence is too long.');
    return frames.toInt();
  }

  final prefixFrames = framesFor(before);
  final suffixFrames = framesFor(after);
  final totalFrames = originalFrames + prefixFrames + suffixFrames;
  final newDataSize = totalFrames * blockAlign;
  final newLength = wavBytes.length -
      audio.size -
      (audio.size & 1) +
      newDataSize +
      (newDataSize & 1);
  if (totalFrames > 0xffffffff ||
      newDataSize > 0xffffffff ||
      newLength - 8 > 0xffffffff) {
    invalid('Result exceeds the RIFF size limit.');
  }
  if (prefixFrames == 0 && suffixFrames == 0) {
    return WavSilenceResult(
      bytes: Uint8List.fromList(wavBytes),
      prefixFrames: 0,
      suffixFrames: 0,
      sampleRate: sampleRate,
    );
  }

  final output = Uint8List(newLength);
  output.setRange(0, 12, wavBytes);
  final outputData = ByteData.sublistView(output);
  outputData.setUint32(4, newLength - 8, Endian.little);
  var write = 12;
  for (final chunk in chunks) {
    if (chunk.id == 'data') {
      output.setRange(write, write + 4, wavBytes, chunk.offset);
      outputData.setUint32(write + 4, newDataSize, Endian.little);
      final samplesStart = write + 8;
      final prefixBytes = prefixFrames * blockAlign;
      if (format == 1 && bits == 8) {
        output.fillRange(samplesStart, samplesStart + newDataSize, 128);
      }
      output.setRange(samplesStart + prefixBytes,
          samplesStart + prefixBytes + audio.size, wavBytes, audio.start);
      write = samplesStart + newDataSize + (newDataSize & 1);
    } else {
      final length = chunk.next - chunk.offset;
      output.setRange(write, write + length, wavBytes, chunk.offset);
      if (chunk.id == 'fact') {
        outputData.setUint32(write + 8, totalFrames, Endian.little);
      }
      write += length;
    }
  }
  return WavSilenceResult(
    bytes: output,
    prefixFrames: prefixFrames,
    suffixFrames: suffixFrames,
    sampleRate: sampleRate,
  );
}

class _WavChunk {
  const _WavChunk(this.id, this.offset, this.start, this.size, this.next);

  final String id;
  final int offset;
  final int start;
  final int size;
  final int next;
}
