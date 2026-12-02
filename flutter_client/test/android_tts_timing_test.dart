import 'package:flutter_test/flutter_test.dart';
import 'package:just_read_it/services/android_tts_timing.dart';

void main() {
  const duration = Duration(seconds: 3);
  test('decodes documented Android range callbacks', () {
    final timings = androidWordTimings(
      text: 'Hello world',
      ranges: const [
        AndroidSpeechRange(0, 5, 2400),
        AndroidSpeechRange(6, 11, 12000)
      ],
      sampleRate: 24000,
      duration: duration,
    );
    expect(timings.map((t) => t.start),
        [const Duration(milliseconds: 100), const Duration(milliseconds: 500)]);
  });

  test('decodes permuted file callbacks and code point offsets', () {
    final timings = androidWordTimings(
      text: '😀 and a',
      ranges: const [
        AndroidSpeechRange(1000, 0, 1),
        AndroidSpeechRange(2400, 2, 5),
        AndroidSpeechRange(12000, 6, 7)
      ],
      sampleRate: 24000,
      duration: duration,
    );
    expect(timings.map((t) => t.start),
        [const Duration(milliseconds: 100), const Duration(milliseconds: 500)]);
    expect(timings.map((t) => t.textStart), [3, 7]);
  });

  test('rejects multiword, missing, and invalid markers', () {
    for (final ranges in [
      [const AndroidSpeechRange(0, 12, 100)],
      [const AndroidSpeechRange(0, 2, 100)],
      [
        const AndroidSpeechRange(0, 2, 100),
        const AndroidSpeechRange(3, 8, 90000)
      ],
    ]) {
      expect(
          androidWordTimings(
              text: '21 March 2025',
              ranges: ranges,
              sampleRate: 24000,
              duration: duration),
          isEmpty);
    }
  });
}
