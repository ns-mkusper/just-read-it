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

  test('keeps individual anchors around a grouped date', () {
    const text = 'On 21 March 2025 today';
    final timings = androidWordTimings(
      text: text,
      ranges: const [
        AndroidSpeechRange(0, 2, 2400),
        AndroidSpeechRange(3, 16, 4800),
        AndroidSpeechRange(17, 22, 48000),
      ],
      sampleRate: 24000,
      duration: duration,
    );
    expect(timings.map((t) => text.substring(t.textStart, t.textEnd)),
        ['On', 'today']);
    expect(timings.map((t) => t.start),
        [const Duration(milliseconds: 100), const Duration(seconds: 2)]);
  });

  test('keeps available markers when a word is missing', () {
    const text = '21 March 2025';
    final timings = androidWordTimings(
      text: text,
      ranges: const [
        AndroidSpeechRange(0, 2, 2400),
        AndroidSpeechRange(9, 13, 24000),
      ],
      sampleRate: 24000,
      duration: duration,
    );
    expect(timings.map((t) => text.substring(t.textStart, t.textEnd)),
        ['21', '2025']);
    expect(timings.map((t) => t.start),
        [const Duration(milliseconds: 100), const Duration(seconds: 1)]);
  });

  test('rejects grouped-only, malformed and non-monotonic markers', () {
    for (final ranges in [
      [const AndroidSpeechRange(0, 13, 100)],
      [
        const AndroidSpeechRange(0, 2, 100),
        const AndroidSpeechRange(3, 8, 90000)
      ],
      [
        const AndroidSpeechRange(0, 2, 100),
        const AndroidSpeechRange(3, 8, 100)
      ],
      [
        const AndroidSpeechRange(3, 8, 100),
        const AndroidSpeechRange(0, 2, 200)
      ],
      [const AndroidSpeechRange(0, 2, 100), const AndroidSpeechRange(3, 8, 99)],
      [
        const AndroidSpeechRange(0, 2, 100),
        const AndroidSpeechRange(1, 8, 200)
      ],
      [
        const AndroidSpeechRange(0, 2, 100),
        const AndroidSpeechRange(9, 14, 200)
      ],
      [const AndroidSpeechRange(-1, 2, 100)],
    ]) {
      expect(
          androidWordTimings(
              text: '21 March 2025',
              ranges: ranges,
              sampleRate: 24000,
              duration: duration),
          isEmpty,
          reason: 'Invalid sequence: $ranges');
    }
  });

  test('does not resolve ambiguous argument order', () {
    expect(
      androidWordTimings(
        text: 'ab cd',
        ranges: const [AndroidSpeechRange(0, 2, 4)],
        sampleRate: 1000,
        duration: duration,
      ),
      isEmpty,
    );
  });

  test('keeps only markers agreed across UTF-16 and code-point offsets', () {
    const text = 'one 😀 a b';
    final timings = androidWordTimings(
      text: text,
      ranges: const [
        AndroidSpeechRange(0, 3, 2400),
        AndroidSpeechRange(7, 8, 4800),
      ],
      sampleRate: 24000,
      duration: duration,
    );
    expect(timings.map((t) => text.substring(t.textStart, t.textEnd)), ['one']);
  });
}
