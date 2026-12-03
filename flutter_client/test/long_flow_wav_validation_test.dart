import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import '../integration_test/emulator_long_markdown_flow_test.dart'
    show validateLongPlaybackWav;

void main() {
  test('validates a complete long PCM WAV and its actual played interval', () {
    final input = _wav();
    final wav = validateLongPlaybackWav(input);
    expect(wav.sampleRate, 8000);
    expect(wav.frameCount, 56000);
    expect(
        () => wav.expectPlayedAudio(
            const Duration(seconds: 1), const Duration(seconds: 2)),
        returnsNormally);
    expect(
        () => wav.expectPlayedAudio(
            Duration.zero, const Duration(milliseconds: 500)),
        throwsFormatException);
    expect(
        () => wav.expectPlayedAudio(
            const Duration(seconds: 6), const Duration(seconds: 8)),
        throwsFormatException);
    input[0] = 0;
    expect(wav.bytes[0], 'R'.codeUnitAt(0),
        reason: 'The exported snapshot must not follow later file changes');
    expect(() => wav.bytes[0] = 0, throwsUnsupportedError);
  });

  test('requires the original strict size and complete RIFF data', () {
    final short = _wav(frames: 40000);
    expect(() => validateLongPlaybackWav(short), throwsFormatException);
    final full = _wav();
    final truncated = Uint8List.sublistView(full, 0, full.length - 2);
    expect(() => validateLongPlaybackWav(truncated), throwsFormatException);
    final badChunk = Uint8List.fromList(full);
    ByteData.sublistView(badChunk).setUint32(40, full.length, Endian.little);
    expect(() => validateLongPlaybackWav(badChunk), throwsFormatException);
    final malformed = Uint8List.fromList(full);
    ByteData.sublistView(malformed).setUint16(32, 4, Endian.little);
    expect(() => validateLongPlaybackWav(malformed), throwsFormatException);
  });

  test('rejects silent and insufficiently voiced files', () {
    expect(() => validateLongPlaybackWav(_wav(silent: true)),
        throwsFormatException);
    final oneWindow = _wav(silent: true);
    ByteData.sublistView(oneWindow)
        .setInt16(44 + 8000 * 2, 1500, Endian.little);
    expect(() => validateLongPlaybackWav(oneWindow), throwsFormatException);
    final spikeInPlayedRange = _wav();
    final samples = ByteData.sublistView(spikeInPlayedRange);
    for (var i = 8000; i < 16000; i++) {
      samples.setInt16(44 + i * 2, 0, Endian.little);
    }
    samples.setInt16(44 + 8000 * 2, 1500, Endian.little);
    final validOutsideRange = validateLongPlaybackWav(spikeInPlayedRange);
    expect(
        () => validOutsideRange.expectPlayedAudio(
            const Duration(seconds: 1), const Duration(seconds: 2)),
        throwsFormatException);
  });

  test('parses padded ancillary chunks without fixed-offset assumptions', () {
    final original = _wav();
    final withChunk = Uint8List(original.length + 10);
    withChunk.setRange(0, 36, original);
    withChunk.setRange(36, 40, 'JUNK'.codeUnits);
    final data = ByteData.sublistView(withChunk);
    data.setUint32(40, 1, Endian.little);
    withChunk[44] = 1;
    withChunk.setRange(46, withChunk.length, original, 36);
    data.setUint32(4, withChunk.length - 8, Endian.little);
    expect(validateLongPlaybackWav(withChunk).dataOffset, 54);
    final missingPad =
        Uint8List.sublistView(withChunk, 0, withChunk.length - 1);
    expect(() => validateLongPlaybackWav(missingPad), throwsFormatException);
  });
}

Uint8List _wav({int frames = 56000, bool silent = false}) {
  const rate = 8000;
  final result = Uint8List(44 + frames * 2);
  final data = ByteData.sublistView(result);
  result.setRange(0, 4, 'RIFF'.codeUnits);
  data.setUint32(4, result.length - 8, Endian.little);
  result.setRange(8, 12, 'WAVE'.codeUnits);
  result.setRange(12, 16, 'fmt '.codeUnits);
  data.setUint32(16, 16, Endian.little);
  data.setUint16(20, 1, Endian.little);
  data.setUint16(22, 1, Endian.little);
  data.setUint32(24, rate, Endian.little);
  data.setUint32(28, rate * 2, Endian.little);
  data.setUint16(32, 2, Endian.little);
  data.setUint16(34, 16, Endian.little);
  result.setRange(36, 40, 'data'.codeUnits);
  data.setUint32(40, frames * 2, Endian.little);
  if (!silent) {
    for (var i = rate; i < frames; i++) {
      data.setInt16(44 + i * 2, i % 10 < 5 ? 1500 : -1500, Endian.little);
    }
  }
  return result;
}
