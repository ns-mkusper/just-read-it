import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:just_read_it/services/wav_silence.dart';

void main() {
  test('inserts frame-exact silence around mono Flite PCM16', () {
    final original = _wav(rate: 1000, bits: 16, samples: [1, 2, 3, 4]);
    final result = insertWavSilence(original,
        before: const Duration(milliseconds: 3),
        after: const Duration(milliseconds: 2));
    expect(result.prefixFrames, 3);
    expect(result.suffixFrames, 2);
    expect(result.sampleRate, 1000);
    expect(result.prefixDuration, const Duration(milliseconds: 3));
    expect(_payload(result.bytes, 'data'),
        [0, 0, 0, 0, 0, 0, 1, 2, 3, 4, 0, 0, 0, 0]);
    expect(_u32(result.bytes, 4), result.bytes.length - 8);
  });

  test('rounds requested durations to frames and exposes the exact fraction',
      () {
    final result = insertWavSilence(
      _wav(rate: 44100, bits: 16, samples: [7, 8]),
      before: const Duration(microseconds: 34),
      after: const Duration(microseconds: 11),
    );
    expect(result.prefixFrames, 1); // 1.4994 frames
    expect(result.suffixFrames, 0);
    expect(result.sampleRate, 44100); // exact prefix: 1/44100 seconds
    expect(result.prefixDuration, const Duration(microseconds: 23));
    expect(_payload(result.bytes, 'data'), [0, 0, 7, 8]);
  });

  test('uses unsigned midpoint for stereo 8-bit samples', () {
    final result = insertWavSilence(
      _wav(rate: 10, channels: 2, bits: 8, samples: [0, 255, 30, 40]),
      before: const Duration(milliseconds: 100),
      after: const Duration(milliseconds: 200),
    );
    expect(_payload(result.bytes, 'data'),
        [128, 128, 0, 255, 30, 40, 128, 128, 128, 128]);
  });

  test('handles odd data padding and preserves safe chunks on both sides', () {
    final info = _chunk('LIST', [
      73,
      78,
      70,
      79,
      ..._chunk('INAM', [65])
    ]);
    final original = _riff([
      _chunk('JUNK', [1, 2, 3], pad: 77),
      _chunk('fmt ', _fmt(rate: 2, bits: 8)),
      _chunk('data', [1, 2, 3], pad: 88),
      info,
      _chunk('PAD ', [9], pad: 66),
    ]);
    final result =
        insertWavSilence(original, before: const Duration(milliseconds: 500));
    expect(_payload(result.bytes, 'data'), [128, 1, 2, 3]);
    expect(_rawChunk(result.bytes, 'JUNK'), _rawChunk(original, 'JUNK'));
    expect(_rawChunk(result.bytes, 'LIST'), _rawChunk(original, 'LIST'));
    expect(_rawChunk(result.bytes, 'PAD '), _rawChunk(original, 'PAD '));
    expect(_u32(result.bytes, 4), result.bytes.length - 8);
    final backToOdd = insertWavSilence(result.bytes,
        after: const Duration(milliseconds: 500));
    expect(_payload(backToOdd.bytes, 'data'), [128, 1, 2, 3, 128]);
    expect(_rawChunk(backToOdd.bytes, 'data').last, 0);
  });

  test('preserves float samples and updates fact even after data', () {
    final original = _riff([
      _chunk('fmt ', _fmt(rate: 4, channels: 2, bits: 32, format: 3, extra: 2)),
      _chunk('data', [0, 0, 128, 63, 0, 0, 0, 192]),
      _chunk('fact', _uint32(1)),
    ]);
    final result = insertWavSilence(original,
        before: const Duration(milliseconds: 250),
        after: const Duration(milliseconds: 250));
    expect(_payload(result.bytes, 'data'), [
      ...List<int>.filled(8, 0),
      0,
      0,
      128,
      63,
      0,
      0,
      0,
      192,
      ...List<int>.filled(8, 0),
    ]);
    expect(_u32(Uint8List.fromList(_payload(result.bytes, 'fact')), 0), 3);
  });

  test('supports signed 24/32-bit PCM and 64-bit float', () {
    for (final formatBits in [(1, 24), (1, 32), (3, 64)]) {
      final sample = List<int>.generate(formatBits.$2 ~/ 8, (i) => i + 1);
      final result = insertWavSilence(
        _wav(
            rate: 1,
            bits: formatBits.$2,
            format: formatBits.$1,
            samples: sample),
        before: const Duration(seconds: 1),
      );
      expect(_payload(result.bytes, 'data'),
          [...List<int>.filled(sample.length, 0), ...sample]);
    }
  });

  test('preserves extensible PCM and IEEE float formats while padding frames',
      () {
    for (final variant in [
      (format: 1, bits: 8, validBits: 8, channels: 2, mask: 3),
      (format: 1, bits: 8, validBits: 4, channels: 1, mask: 4),
      (format: 1, bits: 24, validBits: 20, channels: 2, mask: 3),
      (format: 1, bits: 32, validBits: 24, channels: 1, mask: 4),
      (format: 1, bits: 32, validBits: 0, channels: 1, mask: 0),
      (format: 3, bits: 32, validBits: 32, channels: 2, mask: 0),
      (format: 3, bits: 64, validBits: 64, channels: 1, mask: 4),
    ]) {
      final frameSize = variant.channels * (variant.bits ~/ 8);
      final samples = List<int>.generate(frameSize * 2, (index) => index + 1);
      final original = _riff([
        _chunk(
            'fmt ',
            _extensibleFmt(
              rate: 4,
              bits: variant.bits,
              validBits: variant.validBits,
              channels: variant.channels,
              channelMask: variant.mask,
              subformat: variant.format,
              extra: variant.channels == 2 ? const [] : const [42, 43, 44],
            )),
        _chunk('data', samples),
        _chunk('fact', _uint32(2)),
      ]);
      final unchanged = Uint8List.fromList(original);
      final result = insertWavSilence(original,
          before: const Duration(milliseconds: 250),
          after: const Duration(milliseconds: 500));
      final silenceByte = variant.format == 1 && variant.bits == 8 ? 128 : 0;
      expect(result.prefixFrames, 1, reason: '$variant');
      expect(result.suffixFrames, 2, reason: '$variant');
      expect(result.sampleRate, 4, reason: '$variant');
      expect(result.prefixDuration, const Duration(milliseconds: 250));
      expect(_rawChunk(result.bytes, 'fmt '), _rawChunk(original, 'fmt '),
          reason:
              'Subtype GUID, valid bits, channel mask and extensions survive');
      expect(
          _payload(result.bytes, 'data'),
          [
            ...List<int>.filled(frameSize, silenceByte),
            ...samples,
            ...List<int>.filled(frameSize * 2, silenceByte),
          ],
          reason: '$variant');
      expect(_u32(Uint8List.fromList(_payload(result.bytes, 'fact')), 0), 5);
      expect(_u32(result.bytes, 4), result.bytes.length - 8);
      expect(original, unchanged, reason: 'Input must not be modified');
      expect(insertWavSilence(original).bytes, original,
          reason: 'No-op must preserve extensible bytes');
    }
  });

  test('extensible PCM preserves odd padding and exact fractional frame shift',
      () {
    final original = _riff([
      _chunk(
          'fmt ',
          _extensibleFmt(
            rate: 44100,
            bits: 24,
            validBits: 20,
            channels: 1,
            channelMask: 0,
            subformat: 1,
          )),
      _chunk('JUNK', [7], pad: 93),
      _chunk('fact', _uint32(1)),
      _chunk('data', [1, 2, 3], pad: 91),
      _chunk('PAD ', [9], pad: 94),
    ]);
    final result =
        insertWavSilence(original, before: const Duration(microseconds: 34));
    expect(result.prefixFrames, 1);
    expect(result.prefixDuration, const Duration(microseconds: 23));
    expect(_payload(result.bytes, 'data'), [0, 0, 0, 1, 2, 3]);
    expect(_rawChunk(result.bytes, 'fmt '), _rawChunk(original, 'fmt '));
    expect(_rawChunk(result.bytes, 'JUNK'), _rawChunk(original, 'JUNK'));
    expect(_rawChunk(result.bytes, 'PAD '), _rawChunk(original, 'PAD '));
    expect(_u32(Uint8List.fromList(_payload(result.bytes, 'fact')), 0), 2);
    expect(_u32(result.bytes, 4), result.bytes.length - 8);
  });

  test('rejects malformed extensible PCM formats', () {
    final valid = _extensibleFmt(
        rate: 4,
        bits: 24,
        validBits: 20,
        channels: 2,
        channelMask: 3,
        subformat: 1);
    List<int> altered(int offset, int value, {int width = 2}) {
      final copy = Uint8List.fromList(valid);
      final data = ByteData.sublistView(copy);
      if (width == 2) {
        data.setUint16(offset, value, Endian.little);
      } else {
        data.setUint32(offset, value, Endian.little);
      }
      return copy;
    }

    final invalid = <String, List<int>>{
      'short extension': valid.sublist(0, 39),
      'short cbSize': altered(16, 21),
      'oversized cbSize': altered(16, 23),
      'too many valid bits': altered(18, 25),
      'wrong channel count in mask': altered(20, 4, width: 4),
      'reserved channel mask': altered(20, 0x40000, width: 4),
      'unsupported subtype': altered(24, 6, width: 4),
      'float in 24-bit container': altered(24, 3, width: 4),
      'GUID tail mismatch': altered(36, 0, width: 4),
    };
    for (final entry in invalid.entries) {
      final wav = _riff([
        _chunk('fmt ', entry.value),
        _chunk('data', List<int>.filled(6, 0)),
      ]);
      expect(() => insertWavSilence(wav), throwsFormatException,
          reason: entry.key);
    }
  });

  test('creates pure silence from an empty PCM data chunk', () {
    final original = _wav(rate: 2, bits: 8, samples: []);
    final result = insertWavSilence(original,
        before: const Duration(milliseconds: 500),
        after: const Duration(milliseconds: 500));
    expect(_payload(result.bytes, 'data'), [128, 128]);
    expect(result.prefixFrames, 1);
    expect(result.suffixFrames, 1);
    expect(insertWavSilence(original).bytes, original);
  });

  test('no-op validates and preserves input byte for byte without aliasing',
      () {
    final original = _wav(rate: 1, bits: 8, samples: [128, 128, 128]);
    final result =
        insertWavSilence(original, before: const Duration(microseconds: 1));
    expect(result.bytes, original);
    expect(identical(result.bytes, original), isFalse);
    expect(result.prefixFrames, 0);
    expect(result.prefixDuration, Duration.zero);
    result.bytes[0] = 0;
    expect(original[0], 82);
    expect(() => insertWavSilence(Uint8List(0)), throwsFormatException);
  });

  test('rejects malformed and unsupported WAVs', () {
    final valid = _wav(rate: 1000, bits: 16, samples: [1, 2, 3, 4]);
    Uint8List altered(int offset, int value, {bool short = false}) {
      final copy = Uint8List.fromList(valid);
      final data = ByteData.sublistView(copy);
      if (short) {
        data.setUint16(offset, value, Endian.little);
      } else {
        data.setUint32(offset, value, Endian.little);
      }
      return copy;
    }

    final missingPad = _riff([
      _chunk('fmt ', _fmt(rate: 1, bits: 8)),
      _chunk('data', [1])
    ]);
    final truncatedPad =
        Uint8List.fromList(missingPad.sublist(0, missingPad.length - 1));
    ByteData.sublistView(truncatedPad)
        .setUint32(4, truncatedPad.length - 8, Endian.little);
    final invalid = <String, Uint8List>{
      'short': Uint8List(3),
      'truncated RIFF': Uint8List.fromList(valid.sublist(0, valid.length - 1)),
      'trailing data': Uint8List.fromList([...valid, 0]),
      'truncated data': altered(40, 100),
      'missing pad': truncatedPad,
      'unsupported encoding': altered(20, 6, short: true),
      'unsupported bits': altered(34, 12, short: true),
      'zero channels': altered(22, 0, short: true),
      'zero rate': altered(24, 0),
      'bad byte rate': altered(28, 1),
      'bad align': altered(32, 1, short: true),
      'missing fmt': _riff([
        _chunk('data', [1, 2])
      ]),
      'missing data': _riff([_chunk('fmt ', _fmt(rate: 1, bits: 16))]),
      'partial frame': _riff([
        _chunk('fmt ', _fmt(rate: 1, bits: 16)),
        _chunk('data', [1])
      ]),
      'duplicate fmt': _riff([
        _chunk('fmt ', _fmt(rate: 1, bits: 8)),
        _chunk('fmt ', _fmt(rate: 1, bits: 8)),
        _chunk('data', [1])
      ]),
      'duplicate data': _riff([
        _chunk('fmt ', _fmt(rate: 1, bits: 8)),
        _chunk('data', [1]),
        _chunk('data', [2])
      ]),
      'short fmt extension': _riff([
        _chunk('fmt ', _fmt(rate: 1, bits: 8, extra: 1)),
        _chunk('data', [1])
      ]),
      'unsupported fmt extension': _riff([
        _chunk('fmt ', [..._fmt(rate: 1, bits: 8, extra: 2)..[16] = 1]),
        _chunk('data', [1])
      ]),
      'inconsistent fact': _riff([
        _chunk('fmt ', _fmt(rate: 1, bits: 8)),
        _chunk('fact', _uint32(2)),
        _chunk('data', [1])
      ]),
      'positional metadata': _riff([
        _chunk('fmt ', _fmt(rate: 1, bits: 8)),
        _chunk('cue ', _uint32(0)),
        _chunk('data', [1])
      ]),
      'unknown LIST': _riff([
        _chunk('fmt ', _fmt(rate: 1, bits: 8)),
        _chunk('LIST', [119, 97, 118, 108]),
        _chunk('data', [1])
      ]),
      'malformed INFO': _riff([
        _chunk('fmt ', _fmt(rate: 1, bits: 8)),
        _chunk('LIST', [73, 78, 70, 79, 1]),
        _chunk('data', [1])
      ]),
    };
    for (final entry in invalid.entries) {
      expect(() => insertWavSilence(entry.value), throwsFormatException,
          reason: entry.key);
    }
    expect(
        () => insertWavSilence(valid, before: const Duration(microseconds: -1)),
        throwsArgumentError);
    expect(() => insertWavSilence(valid, after: const Duration(days: 1000000)),
        throwsFormatException);
  });
}

Uint8List _wav(
        {required int rate,
        required int bits,
        required List<int> samples,
        int channels = 1,
        int format = 1}) =>
    _riff([
      _chunk('fmt ',
          _fmt(rate: rate, bits: bits, channels: channels, format: format)),
      _chunk('data', samples)
    ]);

List<int> _fmt(
    {required int rate,
    required int bits,
    int channels = 1,
    int format = 1,
    int extra = 0}) {
  final data = ByteData(16 + extra);
  final align = channels * (bits ~/ 8);
  data.setUint16(0, format, Endian.little);
  data.setUint16(2, channels, Endian.little);
  data.setUint32(4, rate, Endian.little);
  data.setUint32(8, rate * align, Endian.little);
  data.setUint16(12, align, Endian.little);
  data.setUint16(14, bits, Endian.little);
  return data.buffer.asUint8List();
}

List<int> _extensibleFmt({
  required int rate,
  required int bits,
  required int validBits,
  required int channels,
  required int channelMask,
  required int subformat,
  List<int> extra = const [],
}) {
  final bytes = Uint8List.fromList([
    ..._fmt(rate: rate, bits: bits, channels: channels, format: 0xfffe),
    ...List<int>.filled(24 + extra.length, 0),
  ]);
  final data = ByteData.sublistView(bytes);
  data.setUint16(16, 22 + extra.length, Endian.little);
  data.setUint16(18, validBits, Endian.little);
  data.setUint32(20, channelMask, Endian.little);
  bytes.setRange(24, 40, [
    subformat,
    0,
    0,
    0,
    0,
    0,
    0x10,
    0,
    0x80,
    0,
    0,
    0xaa,
    0,
    0x38,
    0x9b,
    0x71
  ]);
  bytes.setRange(40, bytes.length, extra);
  return bytes;
}

List<int> _uint32(int value) {
  final data = ByteData(4)..setUint32(0, value, Endian.little);
  return data.buffer.asUint8List();
}

List<int> _chunk(String id, List<int> bytes, {int pad = 0}) => [
      ...id.codeUnits,
      ..._uint32(bytes.length),
      ...bytes,
      if (bytes.length.isOdd) pad
    ];

Uint8List _riff(List<List<int>> chunks) {
  final contents = [87, 65, 86, 69, ...chunks.expand((chunk) => chunk)];
  return Uint8List.fromList(
      [82, 73, 70, 70, ..._uint32(contents.length), ...contents]);
}

int _u32(Uint8List bytes, int offset) =>
    ByteData.sublistView(bytes).getUint32(offset, Endian.little);

List<int> _rawChunk(Uint8List bytes, String wanted) {
  for (var offset = 12; offset < bytes.length;) {
    final id = String.fromCharCodes(bytes.sublist(offset, offset + 4));
    final size = _u32(bytes, offset + 4);
    final next = offset + 8 + size + (size & 1);
    if (id == wanted) return bytes.sublist(offset, next);
    offset = next;
  }
  throw StateError('Missing chunk $wanted');
}

List<int> _payload(Uint8List bytes, String id) {
  final chunk = Uint8List.fromList(_rawChunk(bytes, id));
  return chunk.sublist(8, 8 + _u32(chunk, 4));
}
