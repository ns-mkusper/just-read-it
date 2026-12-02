import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:just_read_it/services/tts_service.dart';
import 'package:just_read_it/services/text_analysis.dart';

void main() {
  test('splits long markdown into bounded platform TTS chunks without loss',
      () async {
    final fixture =
        await File('test/fixtures/long_markdown_fixture.md').readAsString();
    final chunks = splitPlatformTtsText(fixture, maxChars: 900);

    expect(fixture.length, greaterThan(8000));
    expect(chunks.length, greaterThan(8));
    expect(chunks.every((chunk) => chunk.length <= 900), isTrue);
    final joined = chunks.join('\n\n');
    expect(joined, contains('long-form markdown fixture verifies'));
    expect(joined, contains('See you at the end'));
    expect(joined.replaceAll(RegExp(r'\s+'), ' '),
        contains('without relying on any named copyrighted work'));
  });

  test('Flite chunks preserve text and never split a token', () {
    final text = '  alpha ${'longword' * 60} beta  *** gamma 😀 end';
    final chunks = splitFliteText(text, maxChars: 30);
    expect(chunks.join(), text);
    expect(chunks.any((chunk) => chunk.contains('longword' * 60)), isTrue);
    expect(chunks.expand(computeWordBoundaries).length,
        computeWordBoundaries(text).length);
  });

  test('stitches platform WAV chunks into one valid PCM WAV', () async {
    final dir = await Directory.systemTemp.createTemp('jri_wav_stitch_');
    addTearDown(() => dir.delete(recursive: true));

    final first = File('${dir.path}/first.wav');
    final second = File('${dir.path}/second.wav');
    final output = File('${dir.path}/out.wav');
    await first.writeAsBytes(_wav([100, -100, 200, -200]));
    await second.writeAsBytes(_wav([300, -300]));

    await stitchWavFiles([first, second], output);
    final bytes = await output.readAsBytes();
    final data = ByteData.sublistView(bytes);

    expect(String.fromCharCodes(bytes.sublist(0, 4)), 'RIFF');
    expect(String.fromCharCodes(bytes.sublist(8, 12)), 'WAVE');
    expect(data.getUint16(22, Endian.little), 1);
    expect(data.getUint32(24, Endian.little), 22050);
    expect(data.getUint16(34, Endian.little), 16);
    expect(data.getUint32(40, Endian.little), 12);
    expect(data.getInt16(44, Endian.little), 100);
    expect(data.getInt16(52, Endian.little), 300);
  });

  test('reads duration and stitches noncanonical PCM chunks', () async {
    final dir = await Directory.systemTemp.createTemp('jri_wav_chunks_');
    addTearDown(() => dir.delete(recursive: true));
    final first = File('${dir.path}/first.wav');
    final second = File('${dir.path}/second.wav');
    final output = File('${dir.path}/out.wav');
    final format = _formatChunk(channels: 2, rate: 22050, bits: 24, extra: 4);
    final pcm = List<int>.generate(18, (i) => i + 1); // Three stereo frames.
    await first.writeAsBytes(_riff([
      _chunk('JUNK', [1, 2, 3]),
      _chunk('data', pcm),
      _chunk('LIST', [4]),
      _chunk('fmt ', format),
    ]));
    await second.writeAsBytes(_riff([
      _chunk('fmt ', format),
      _chunk('JUNK', [9, 8, 7]),
      _chunk('data', pcm),
    ]));

    expect(await wavDuration(first), const Duration(microseconds: 136));
    await stitchWavFiles([first, second], output);
    final stitched = await output.readAsBytes();
    expect(stitched.sublist(44), [...pcm, ...pcm]);
    expect(await wavDuration(output), const Duration(microseconds: 272));
  });

  test('calculates durations from complete PCM frames and pads odd output',
      () async {
    final dir = await Directory.systemTemp.createTemp('jri_wav_sizes_');
    addTearDown(() => dir.delete(recursive: true));
    final input = File('${dir.path}/input.wav');
    final output = File('${dir.path}/out.wav');
    for (final bits in [8, 16, 20, 24, 32, 64]) {
      final frameBytes = (bits + 7) ~/ 8;
      await input.writeAsBytes(_riff([
        _chunk('fmt ', _formatChunk(channels: 1, rate: 22050, bits: bits)),
        _chunk('data', List.filled(frameBytes * 3, 1)),
      ]));
      expect(await wavDuration(input), const Duration(microseconds: 136),
          reason: '$bits-bit PCM');
      await stitchWavFiles([input], output);
      final bytes = await output.readAsBytes();
      final header = ByteData.sublistView(bytes);
      expect(header.getUint32(4, Endian.little), bytes.length - 8);
      expect(header.getUint32(40, Endian.little), frameBytes * 3);
      expect(await wavDuration(output), const Duration(microseconds: 136));
      if ((frameBytes * 3).isOdd) expect(bytes.last, 0);
    }
  });

  test('writes 16-bit PCM only for complete samples', () async {
    final dir = await Directory.systemTemp.createTemp('jri_pcm_write_');
    addTearDown(() => dir.delete(recursive: true));
    final output = File('${dir.path}/out.wav');
    await expectLater(
        writePcmWav(Uint8List.fromList([1]), 22050, output), throwsStateError);
    expect(await output.exists(), isFalse);
    await writePcmWav(Uint8List.fromList([1, 2, 3, 4]), 22050, output);
    final bytes = await output.readAsBytes();
    final header = ByteData.sublistView(bytes);
    expect(header.getUint32(4, Endian.little), bytes.length - 8);
    expect(header.getUint32(40, Endian.little), 4);
    expect(bytes.sublist(44), [1, 2, 3, 4]);
    expect(await wavDuration(output), const Duration(microseconds: 91));
  });

  test('reads and stitches float WAV without changing sample bytes', () async {
    final dir = await Directory.systemTemp.createTemp('jri_float_wav_');
    addTearDown(() => dir.delete(recursive: true));
    final first = File('${dir.path}/first.wav');
    final second = File('${dir.path}/second.wav');
    final output = File('${dir.path}/out.wav');
    for (final bits in [32, 64]) {
      final samples = ByteData(3 * 2 * (bits ~/ 8));
      for (var i = 0; i < 6; i++) {
        if (bits == 32) {
          samples.setFloat32(i * 4, (i - 3) / 4, Endian.little);
        } else {
          samples.setFloat64(i * 8, (i - 3) / 4, Endian.little);
        }
      }
      final pcm = samples.buffer.asUint8List();
      final format = _formatChunk(
          channels: 2, rate: 22050, bits: bits, format: 3, extra: 2);
      await first.writeAsBytes(_riff([
        _chunk('JUNK', [1, 2, 3]),
        _chunk('fmt ', format),
        _chunk('data', pcm),
      ]));
      await second.writeAsBytes(_riff([
        _chunk('data', pcm),
        _chunk('fmt ', format),
      ]));
      expect(await wavDuration(first), const Duration(microseconds: 136));
      await stitchWavFiles([first, second], output);
      final bytes = await output.readAsBytes();
      final header = ByteData.sublistView(bytes);
      expect(header.getUint32(4, Endian.little), bytes.length - 8);
      expect(header.getUint32(16, Endian.little), 18);
      expect(header.getUint16(20, Endian.little), 3);
      expect(header.getUint16(34, Endian.little), bits);
      expect(String.fromCharCodes(bytes.sublist(38, 42)), 'fact');
      expect(header.getUint32(46, Endian.little), 6);
      expect(String.fromCharCodes(bytes.sublist(50, 54)), 'data');
      expect(header.getUint32(54, Endian.little), pcm.length * 2);
      expect(bytes.sublist(58), [...pcm, ...pcm]);
      expect(await wavDuration(output), const Duration(microseconds: 272));
    }
  });

  test('stitching still rejects mismatched PCM formats', () async {
    final dir = await Directory.systemTemp.createTemp('jri_wav_mismatch_');
    addTearDown(() => dir.delete(recursive: true));
    final first = File('${dir.path}/first.wav');
    final second = File('${dir.path}/second.wav');
    final output = File('${dir.path}/out.wav');
    await first.writeAsBytes(_wav([1, 2]));
    await second.writeAsBytes(_riff([
      _chunk('fmt ', _formatChunk(channels: 1, rate: 16000, bits: 16)),
      _chunk('data', [1, 2]),
    ]));
    await expectLater(
        stitchWavFiles([first, second], output), throwsStateError);
    await first.writeAsBytes(_riff([
      _chunk('fmt ', _formatChunk(channels: 1, rate: 22050, bits: 32)),
      _chunk('data', [1, 2, 3, 4]),
    ]));
    await second.writeAsBytes(_riff([
      _chunk(
          'fmt ', _formatChunk(channels: 1, rate: 22050, bits: 32, format: 3)),
      _chunk('data', [1, 2, 3, 4]),
    ]));
    await expectLater(
        stitchWavFiles([first, second], output), throwsStateError);
    await second.writeAsBytes(_riff([
      _chunk(
          'fmt ', _formatChunk(channels: 1, rate: 22050, bits: 64, format: 3)),
      _chunk('data', List.filled(8, 0)),
    ]));
    await first.writeAsBytes(_riff([
      _chunk(
          'fmt ', _formatChunk(channels: 1, rate: 22050, bits: 32, format: 3)),
      _chunk('data', List.filled(4, 0)),
    ]));
    await expectLater(
        stitchWavFiles([first, second], output), throwsStateError);
  });

  test('rejects malformed, truncated and unsupported WAV audio', () async {
    final dir = await Directory.systemTemp.createTemp('jri_wav_invalid_');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/invalid.wav');
    final output = File('${dir.path}/out.wav');
    final valid = _wav([1, 2, 3]);
    Uint8List change(int offset, int value, {bool short = false}) {
      final bytes = Uint8List.fromList(valid);
      final data = ByteData.sublistView(bytes);
      if (short) {
        data.setUint16(offset, value, Endian.little);
      } else {
        data.setUint32(offset, value, Endian.little);
      }
      return bytes;
    }

    final oddChunk = _riff([
      _chunk('fmt ', _formatChunk(channels: 1, rate: 22050, bits: 8)),
      _chunk('data', [1, 2, 3]),
    ]);
    final missingPadding =
        Uint8List.fromList(oddChunk.sublist(0, oddChunk.length - 1));
    ByteData.sublistView(missingPadding)
        .setUint32(4, missingPadding.length - 8, Endian.little);
    final invalidExtension = Uint8List.fromList(
        _formatChunk(channels: 1, rate: 22050, bits: 16, extra: 2));
    ByteData.sublistView(invalidExtension).setUint16(16, 2, Endian.little);
    final malformed = <String, List<int>>{
      'not a WAV': [1, 2, 3],
      'truncated RIFF': valid.sublist(0, valid.length - 1),
      'truncated chunk header': _riff([
        [1, 2, 3]
      ]),
      'truncated data': change(40, 100),
      'missing odd padding': missingPadding,
      'missing fmt': _riff([
        _chunk('data', [1, 2])
      ]),
      'short fmt': _riff([
        _chunk('fmt ', [1, 2]),
        _chunk('data', [1, 2])
      ]),
      'truncated fmt extension header': _riff([
        _chunk(
            'fmt ', _formatChunk(channels: 1, rate: 22050, bits: 16, extra: 1)),
        _chunk('data', [1, 2]),
      ]),
      'truncated fmt extension': _riff([
        _chunk('fmt ', invalidExtension),
        _chunk('data', [1, 2]),
      ]),
      'duplicate fmt': _riff([
        _chunk('fmt ', _formatChunk(channels: 1, rate: 22050, bits: 16)),
        _chunk('fmt ', _formatChunk(channels: 1, rate: 22050, bits: 16)),
        _chunk('data', [1, 2]),
      ]),
      'missing data': _riff(
          [_chunk('fmt ', _formatChunk(channels: 1, rate: 22050, bits: 16))]),
      'empty data': _riff([
        _chunk('fmt ', _formatChunk(channels: 1, rate: 22050, bits: 16)),
        _chunk('data', [])
      ]),
      'unsupported encoding': change(20, 6, short: true),
      'float with 16-bit samples': change(20, 3, short: true),
      'float with 24-bit samples': _riff([
        _chunk('fmt ',
            _formatChunk(channels: 1, rate: 22050, bits: 24, format: 3)),
        _chunk('data', [1, 2, 3]),
      ]),
      'float with partial frame': _riff([
        _chunk('fmt ',
            _formatChunk(channels: 1, rate: 22050, bits: 32, format: 3)),
        _chunk('data', [1, 2, 3]),
      ]),
      'zero channels': change(22, 0, short: true),
      'zero rate': change(24, 0),
      'bad byte rate': change(28, 1),
      'bad block align': change(32, 1, short: true),
      'zero bits': change(34, 0, short: true),
      'partial frame': _riff([
        _chunk('fmt ', _formatChunk(channels: 1, rate: 22050, bits: 16)),
        _chunk('data', [1, 2, 3])
      ]),
      'duplicate data': _riff([
        _chunk('fmt ', _formatChunk(channels: 1, rate: 22050, bits: 16)),
        _chunk('data', [1, 2]),
        _chunk('data', [3, 4])
      ]),
    };
    for (final entry in malformed.entries) {
      await file.writeAsBytes(entry.value);
      await expectLater(wavDuration(file), throwsStateError, reason: entry.key);
      await expectLater(stitchWavFiles([file], output), throwsStateError,
          reason: entry.key);
    }
  });
}

List<int> _formatChunk(
    {required int channels,
    required int rate,
    required int bits,
    int format = 1,
    int extra = 0}) {
  final bytes = ByteData(16 + extra);
  final align = channels * ((bits + 7) ~/ 8);
  bytes.setUint16(0, format, Endian.little);
  bytes.setUint16(2, channels, Endian.little);
  bytes.setUint32(4, rate, Endian.little);
  bytes.setUint32(8, rate * align, Endian.little);
  bytes.setUint16(12, align, Endian.little);
  bytes.setUint16(14, bits, Endian.little);
  return bytes.buffer.asUint8List();
}

List<int> _chunk(String id, List<int> content) {
  final header = ByteData(8);
  for (var i = 0; i < 4; i++) {
    header.setUint8(i, id.codeUnitAt(i));
  }
  header.setUint32(4, content.length, Endian.little);
  return [
    ...header.buffer.asUint8List(),
    ...content,
    if (content.length.isOdd) 0
  ];
}

Uint8List _riff(List<List<int>> chunks) {
  final body = chunks.expand((chunk) => chunk).toList();
  final header = ByteData(12);
  header.setUint32(0, 0x52494646, Endian.big);
  header.setUint32(4, body.length + 4, Endian.little);
  header.setUint32(8, 0x57415645, Endian.big);
  return Uint8List.fromList([...header.buffer.asUint8List(), ...body]);
}

Uint8List _wav(List<int> samples) {
  final pcm = Uint8List(samples.length * 2);
  final pcmData = ByteData.sublistView(pcm);
  for (var i = 0; i < samples.length; i++) {
    pcmData.setInt16(i * 2, samples[i], Endian.little);
  }
  final header = ByteData(44);
  header.setUint32(0, 0x52494646, Endian.big);
  header.setUint32(4, 36 + pcm.length, Endian.little);
  header.setUint32(8, 0x57415645, Endian.big);
  header.setUint32(12, 0x666d7420, Endian.big);
  header.setUint32(16, 16, Endian.little);
  header.setUint16(20, 1, Endian.little);
  header.setUint16(22, 1, Endian.little);
  header.setUint32(24, 22050, Endian.little);
  header.setUint32(28, 44100, Endian.little);
  header.setUint16(32, 2, Endian.little);
  header.setUint16(34, 16, Endian.little);
  header.setUint32(36, 0x64617461, Endian.big);
  header.setUint32(40, pcm.length, Endian.little);
  return Uint8List(44 + pcm.length)
    ..setRange(0, 44, header.buffer.asUint8List())
    ..setRange(44, 44 + pcm.length, pcm);
}
