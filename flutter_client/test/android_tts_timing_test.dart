import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_read_it/services/android_tts_timing.dart';
import 'package:just_read_it/services/text_analysis.dart';

void main() {
  const duration = Duration(seconds: 3);

  List<(int, int, int, int)> values(List<SpokenWordTiming> timings) => [
        for (final timing in timings)
          (
            timing.textStart,
            timing.textEnd,
            timing.start.inMicroseconds,
            timing.end.inMicroseconds,
          ),
      ];

  test('decodes documented individual ranges and exact intervals', () {
    final timings = androidWordTimings(
      text: 'Hello world',
      ranges: const [
        AndroidSpeechRange(0, 5, 2400),
        AndroidSpeechRange(6, 11, 12000),
      ],
      sampleRate: 24000,
      duration: duration,
    );
    expect(values(timings), [(0, 5, 100000, 500000), (6, 11, 500000, 3000000)]);
    expect(timings.map((timing) => timing.hasReliableEnd), [true, true]);
  });

  test('decodes permuted callbacks including grouped date ranges', () {
    const text = 'On 21 March 2025 today';
    final timings = androidWordTimings(
      text: text,
      ranges: const [
        AndroidSpeechRange(360, 0, 2),
        AndroidSpeechRange(4559, 3, 11),
        AndroidSpeechRange(30479, 12, 16),
        AndroidSpeechRange(48000, 17, 22),
      ],
      sampleRate: 24000,
      duration: duration,
    );
    expect(values(timings), [
      (0, 2, 15000, 189958),
      (3, 11, 189958, 1269958),
      (12, 16, 1269958, 2000000),
      (17, 22, 2000000, 3000000),
    ]);
    expect(
        text.substring(timings[1].textStart, timings[1].textEnd), '21 March');
  });

  test('single grouped marker is not split or interpolated', () {
    const exactDuration = Duration(microseconds: 3123457);
    final timings = androidWordTimings(
      text: '21 March',
      ranges: const [AndroidSpeechRange(0, 8, 4559)],
      sampleRate: 24000,
      duration: exactDuration,
    );
    expect(values(timings), [(0, 8, 189958, 3123457)]);
  });

  test('keeps reported punctuation and uses its marker as an interval boundary',
      () {
    final timings = androidWordTimings(
      text: 'Hi ! there',
      ranges: const [
        AndroidSpeechRange(0, 2, 2400),
        AndroidSpeechRange(3, 4, 4800),
        AndroidSpeechRange(5, 10, 9600),
      ],
      sampleRate: 24000,
      duration: duration,
    );
    expect(values(timings), [
      (0, 2, 100000, 200000),
      (3, 4, 200000, 400000),
      (5, 10, 400000, 3000000),
    ]);
  });

  test('does not trim punctuation from reported offsets', () {
    final timings = androidWordTimings(
      text: '(Hi!), next',
      ranges: const [
        AndroidSpeechRange(0, 6, 2400),
        AndroidSpeechRange(7, 11, 12000),
      ],
      sampleRate: 24000,
      duration: duration,
    );
    expect(values(timings), [(0, 6, 100000, 500000), (7, 11, 500000, 3000000)]);
  });

  test('normalizes code-point offsets to UTF-16 without splitting emoji', () {
    final timings = androidWordTimings(
      text: '😀 and a',
      ranges: const [
        AndroidSpeechRange(1000, 0, 1),
        AndroidSpeechRange(2400, 2, 5),
        AndroidSpeechRange(12000, 6, 7),
      ],
      sampleRate: 24000,
      duration: duration,
    );
    expect(values(timings), [
      (0, 2, 41666, 100000),
      (3, 6, 100000, 500000),
      (7, 8, 500000, 3000000),
    ]);
  });

  test('preserves unambiguous UTF-16 offsets after emoji', () {
    final timings = androidWordTimings(
      text: '😀 and a',
      ranges: const [
        AndroidSpeechRange(0, 2, 1000),
        AndroidSpeechRange(3, 6, 2400),
        AndroidSpeechRange(7, 8, 12000),
      ],
      sampleRate: 24000,
      duration: duration,
    );
    expect(values(timings), [
      (0, 2, 41666, 100000),
      (3, 6, 100000, 500000),
      (7, 8, 500000, 3000000),
    ]);
  });

  test('unagreed Unicode offsets are omitted, not snapped to a word', () {
    final timings = androidWordTimings(
      text: '😀 hello',
      ranges: const [AndroidSpeechRange(3, 5, 2400)],
      sampleRate: 24000,
      duration: duration,
    );
    expect(timings, isEmpty);
  });

  test('agreed interval still ends at an ambiguous raw marker', () {
    final timings = androidWordTimings(
      text: 'one 😀 a',
      ranges: const [
        AndroidSpeechRange(0, 3, 2400),
        AndroidSpeechRange(4, 6, 4800),
      ],
      sampleRate: 24000,
      duration: duration,
    );
    expect(values(timings), [(0, 3, 100000, 200000)]);
  });

  test('does not choose between plausible argument orders', () {
    final timings = androidWordTimings(
      text: 'abcde',
      ranges: const [
        AndroidSpeechRange(0, 1, 2),
        AndroidSpeechRange(3, 4, 5),
      ],
      sampleRate: 1000,
      duration: duration,
    );
    expect(timings, isEmpty);
  });

  test('missing markers remain gaps and do not acquire invented positions', () {
    final timings = androidWordTimings(
      text: '21 March 2025',
      ranges: const [
        AndroidSpeechRange(0, 2, 2400),
        AndroidSpeechRange(9, 13, 24000),
      ],
      sampleRate: 24000,
      duration: duration,
    );
    expect(values(timings), [
      (0, 2, 100000, 1000000),
      (9, 13, 1000000, 3000000),
    ]);
    expect(timings.map((timing) => timing.hasReliableEnd), [false, true]);
  });

  test('keeps the onset when a middle word leaves its end unknown', () {
    final timings = androidWordTimings(
      text: 'one two three',
      ranges: const [
        AndroidSpeechRange(0, 3, 2400),
        AndroidSpeechRange(8, 13, 24000),
      ],
      sampleRate: 24000,
      duration: duration,
    );
    expect(
        values(timings), [(0, 3, 100000, 1000000), (8, 13, 1000000, 3000000)]);
    expect(timings.map((timing) => timing.hasReliableEnd), [false, true]);

    final chunk =
        SourceTimingChunk(textStart: 0, textLength: 13, timings: timings);
    final words = computeWordBoundaries('one two three');
    expect(sourceTimingForWord(chunk, words[0])?.start,
        const Duration(milliseconds: 100));
    expect(sourceTimingForWord(chunk, words[1]), isNull);
    expect(sourceTimingForWord(chunk, words[2])?.start,
        const Duration(seconds: 1));
    expect(sourceRangeAtPosition(chunk, const Duration(milliseconds: 100)),
        isNull);
    expect(sourceRangeAtPosition(chunk, const Duration(milliseconds: 500)),
        isNull);
    expect(sourceRangeAtPosition(chunk, const Duration(milliseconds: 999)),
        isNull);
    expect(sourceRangeAtPosition(chunk, const Duration(seconds: 1)),
        const TextRange(start: 8, end: 13));
  });

  test('keeps earlier boundaries when the next end is unknown', () {
    final timings = androidWordTimings(
      text: 'zero one missing three',
      ranges: const [
        AndroidSpeechRange(0, 4, 2400),
        AndroidSpeechRange(5, 8, 4800),
        AndroidSpeechRange(17, 22, 9600),
      ],
      sampleRate: 24000,
      duration: duration,
    );
    expect(values(timings), [
      (0, 4, 100000, 200000),
      (5, 8, 200000, 400000),
      (17, 22, 400000, 3000000),
    ]);
    expect(timings.map((timing) => timing.hasReliableEnd), [true, false, true]);
  });

  test('keeps a grouped onset if later words are unmarked', () {
    final timings = androidWordTimings(
      text: '21 March 2025',
      ranges: const [AndroidSpeechRange(0, 8, 4559)],
      sampleRate: 24000,
      duration: duration,
    );
    expect(values(timings), [(0, 8, 189958, 3000000)]);
    expect(timings.single.hasReliableEnd, isFalse);
    final chunk =
        SourceTimingChunk(textStart: 0, textLength: 13, timings: timings);
    final words = computeWordBoundaries('21 March 2025');
    expect(sourceTimingForWord(chunk, words[0])?.start,
        const Duration(microseconds: 189958));
    expect(sourceTimingForWord(chunk, words[1])?.start,
        const Duration(microseconds: 189958));
    expect(sourceTimingForWord(chunk, words[2]), isNull);
    expect(sourceRangeAtPosition(chunk, const Duration(microseconds: 189958)),
        isNull);
    expect(sourceRangeAtPosition(chunk, const Duration(seconds: 1)), isNull);
  });

  test('leading missing words do not invent a previous interval', () {
    final timings = androidWordTimings(
      text: 'zero one two',
      ranges: const [
        AndroidSpeechRange(5, 8, 2400),
        AndroidSpeechRange(9, 12, 4800),
      ],
      sampleRate: 24000,
      duration: duration,
    );
    expect(values(timings), [(5, 8, 100000, 200000), (9, 12, 200000, 3000000)]);
  });

  test('unmarked trailing words leave the final end unknown', () {
    final timings = androidWordTimings(
      text: 'one two three',
      ranges: const [
        AndroidSpeechRange(0, 3, 2400),
        AndroidSpeechRange(4, 7, 4800),
      ],
      sampleRate: 24000,
      duration: duration,
    );
    expect(values(timings), [(0, 3, 100000, 200000), (4, 7, 200000, 3000000)]);
    expect(timings.map((timing) => timing.hasReliableEnd), [true, false]);
  });

  test('unmarked punctuation after a group makes its end unknown', () {
    const text = '21 March, — 2025';
    final nextStart = text.indexOf('2025');
    final timings = androidWordTimings(
      text: text,
      ranges: [
        const AndroidSpeechRange(0, 8, 4559),
        AndroidSpeechRange(nextStart, nextStart + 4, 30479),
      ],
      sampleRate: 24000,
      duration: duration,
    );
    expect(values(timings), [
      (0, 8, 189958, 1269958),
      (nextStart, nextStart + 4, 1269958, 3000000),
    ]);
    expect(timings.map((timing) => timing.hasReliableEnd), [false, true]);
  });

  test('punctuation covered by a group marker is not an unmarked gap', () {
    const text = '21 March, — 2025!';
    final nextStart = text.indexOf('2025');
    final timings = androidWordTimings(
      text: text,
      ranges: [
        AndroidSpeechRange(0, nextStart, 4559),
        AndroidSpeechRange(nextStart, text.length, 30479),
      ],
      sampleRate: 24000,
      duration: duration,
    );
    expect(values(timings), [
      (0, nextStart, 189958, 1269958),
      (nextStart, text.length, 1269958, 3000000),
    ]);
    expect(timings.map((timing) => timing.hasReliableEnd), [true, true]);
  });

  test('unmarked punctuation inside a display token leaves end unknown', () {
    final timings = androidWordTimings(
      text: 'one—two',
      ranges: const [
        AndroidSpeechRange(0, 3, 2400),
        AndroidSpeechRange(4, 7, 4800),
      ],
      sampleRate: 24000,
      duration: duration,
    );
    expect(values(timings), [(0, 3, 100000, 200000), (4, 7, 200000, 3000000)]);
    expect(timings.map((timing) => timing.hasReliableEnd), [false, true]);
  });

  test('unmarked trailing punctuation leaves the final end unknown', () {
    final uncovered = androidWordTimings(
      text: 'one!',
      ranges: const [AndroidSpeechRange(0, 3, 2400)],
      sampleRate: 24000,
      duration: duration,
    );
    expect(values(uncovered), [(0, 3, 100000, 3000000)]);
    expect(uncovered.single.hasReliableEnd, isFalse);
    final covered = androidWordTimings(
      text: 'one!',
      ranges: const [AndroidSpeechRange(0, 4, 2400)],
      sampleRate: 24000,
      duration: duration,
    );
    expect(values(covered), [(0, 4, 100000, 3000000)]);
    expect(covered.single.hasReliableEnd, isTrue);
  });

  test('whitespace-only gaps preserve source intervals', () {
    const text = 'one \t\n  two \n';
    final nextStart = text.indexOf('two');
    final timings = androidWordTimings(
      text: text,
      ranges: [
        const AndroidSpeechRange(0, 3, 2400),
        AndroidSpeechRange(nextStart, nextStart + 3, 4800),
      ],
      sampleRate: 24000,
      duration: duration,
    );
    expect(values(timings), [
      (0, 3, 100000, 200000),
      (nextStart, nextStart + 3, 200000, 3000000),
    ]);
    expect(timings.map((timing) => timing.hasReliableEnd), [true, true]);
  });

  test('unmarked Unicode words and symbols leave the end unknown', () {
    for (final text in ['one 東京 three', 'one 😀 three']) {
      final nextStart = text.indexOf('three');
      final timings = androidWordTimings(
        text: text,
        ranges: [
          const AndroidSpeechRange(0, 3, 2400),
          AndroidSpeechRange(nextStart, nextStart + 5, 4800),
        ],
        sampleRate: 24000,
        duration: duration,
      );
      expect(values(timings), [
        (0, 3, 100000, 200000),
        (nextStart, nextStart + 5, 200000, 3000000),
      ]);
      expect(timings.map((timing) => timing.hasReliableEnd), [false, true]);
    }
  });

  test('detects missing words after code-point to UTF-16 conversion', () {
    final timings = androidWordTimings(
      text: '😀 one two three',
      ranges: const [
        AndroidSpeechRange(1000, 0, 1),
        AndroidSpeechRange(2400, 2, 5),
        AndroidSpeechRange(12000, 10, 15),
      ],
      sampleRate: 24000,
      duration: duration,
    );
    expect(values(timings), [
      (0, 2, 41666, 100000),
      (3, 6, 100000, 500000),
      (11, 16, 500000, 3000000),
    ]);
    expect(timings.map((timing) => timing.hasReliableEnd), [true, false, true]);
  });

  test('ambiguous offsets retain only agreed onsets with conservative end', () {
    final timings = androidWordTimings(
      text: 'one 😀 a b',
      ranges: const [
        AndroidSpeechRange(0, 3, 2400),
        AndroidSpeechRange(7, 8, 4800),
      ],
      sampleRate: 24000,
      duration: duration,
    );
    expect(values(timings), [(0, 3, 100000, 200000)]);
    expect(timings.single.hasReliableEnd, isFalse);
  });

  test('rejects malformed, overlapping and non-monotonic sequences', () {
    for (final ranges in <List<AndroidSpeechRange>>[
      [const AndroidSpeechRange(-1, 2, 100)],
      [const AndroidSpeechRange(0, 0, 100)],
      [const AndroidSpeechRange(0, 14, 100)],
      [const AndroidSpeechRange(0, 2, 72000)],
      [const AndroidSpeechRange(0, 2, -1)],
      [
        const AndroidSpeechRange(0, 2, 100),
        const AndroidSpeechRange(3, 8, 90000)
      ],
      [
        const AndroidSpeechRange(0, 2, 100),
        const AndroidSpeechRange(3, 8, 100)
      ],
      [const AndroidSpeechRange(0, 2, 100), const AndroidSpeechRange(3, 8, 99)],
      [
        const AndroidSpeechRange(3, 8, 100),
        const AndroidSpeechRange(0, 2, 200)
      ],
      [
        const AndroidSpeechRange(0, 2, 100),
        const AndroidSpeechRange(1, 8, 200)
      ],
    ]) {
      expect(
        androidWordTimings(
            text: '21 March 2025',
            ranges: ranges,
            sampleRate: 24000,
            duration: duration),
        isEmpty,
      );
    }
    expect(
      androidWordTimings(
          text: '😀',
          ranges: const [AndroidSpeechRange(1, 2, 100)],
          sampleRate: 24000,
          duration: duration),
      isEmpty,
    );
  });

  test('rejects absent audio information and sub-microsecond collisions', () {
    expect(
        androidWordTimings(
            text: 'hello',
            ranges: const [],
            sampleRate: 24000,
            duration: duration),
        isEmpty);
    expect(
        androidWordTimings(
            text: '',
            ranges: const [AndroidSpeechRange(0, 1, 0)],
            sampleRate: 24000,
            duration: duration),
        isEmpty);
    expect(
        androidWordTimings(
            text: 'hello',
            ranges: const [AndroidSpeechRange(0, 5, 0)],
            sampleRate: 0,
            duration: duration),
        isEmpty);
    expect(
        androidWordTimings(
            text: 'hello',
            ranges: const [AndroidSpeechRange(0, 5, 0)],
            sampleRate: 24000,
            duration: Duration.zero),
        isEmpty);
    expect(
        androidWordTimings(
            text: 'a b',
            ranges: const [
              AndroidSpeechRange(0, 1, 0),
              AndroidSpeechRange(2, 3, 1),
            ],
            sampleRate: 2000000,
            duration: duration),
        isEmpty);
  });
}
