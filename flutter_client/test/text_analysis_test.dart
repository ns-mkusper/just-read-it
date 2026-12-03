import 'dart:math';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_read_it/services/android_tts_timing.dart';
import 'package:just_read_it/services/text_analysis.dart';

void main() {
  test('computeWordBoundaries ignores non-spoken symbol tokens', () {
    const text = 'Intro *** — ∙ © Outro';

    final boundaries = computeWordBoundaries(text);
    final words = [
      for (final boundary in boundaries)
        text.substring(boundary.start, boundary.end),
    ];

    expect(words, const ['Intro', 'Outro']);
    expect(boundaries.map((boundary) => boundary.index), const [0, 1]);
  });

  test('computeWordBoundaries trims markdown asterisks around words', () {
    const text = '**Bold** *italic* plain ***';

    final boundaries = computeWordBoundaries(text);
    final words = [
      for (final boundary in boundaries)
        text.substring(boundary.start, boundary.end),
    ];

    expect(words, const ['Bold', 'italic', 'plain']);
  });
  test('boundary scanner matches the original UTF-16 and whitespace rules', () {
    final interior = StringBuffer();
    final isolated = StringBuffer();
    for (var unit = 0; unit <= 0xffff; unit++) {
      interior
        ..write('a')
        ..writeCharCode(unit)
        ..write('b ');
      isolated
        ..writeCharCode(unit)
        ..write(' ');
    }
    for (final text in [interior.toString(), isolated.toString()]) {
      expect(_boundarySpans(text), _legacyBoundarySpans(text));
    }

    final random = Random(317);
    final fragments = [
      'abc',
      'ÀéøƔ',
      '*',
      '—',
      '😀',
      '𐐀',
      '\u0301',
      '\u0085',
      '\u180e',
      '\u00a0',
      '\u2028',
      '\ufeff',
      '\r\n',
      String.fromCharCode(0xd800),
      String.fromCharCode(0xdc00),
    ];
    for (var sample = 0; sample < 100; sample++) {
      final text = List.generate(
        100,
        (_) => fragments[random.nextInt(fragments.length)],
      ).join();
      expect(_boundarySpans(text), _legacyBoundarySpans(text),
          reason: 'Mixed Unicode sample $sample');
    }
  });

  test('wordIndexForPosition uses cue windows with binary-search boundaries',
      () {
    final cues = buildWordCues(4, const Duration(seconds: 4));

    expect(wordIndexForPosition(Duration.zero, cues), 0);
    expect(wordIndexForPosition(const Duration(milliseconds: 999), cues), 0);
    expect(wordIndexForPosition(const Duration(seconds: 1), cues), 1);
    expect(wordIndexForPosition(const Duration(seconds: 3), cues), 3);
    expect(wordIndexForPosition(const Duration(seconds: 5), cues), 3);
  });

  test('chunked word cues use measured chunk durations for highlighting', () {
    final cues = buildChunkedWordCues(
      chunkWordCounts: const [2, 2],
      chunkDurations: const [Duration(seconds: 2), Duration(seconds: 6)],
      fallbackTotalDuration: const Duration(seconds: 8),
    );

    expect(cues, hasLength(4));
    expect(cues[0].wordIndex, 0);
    expect(cues[0].chunkIndex, 0);
    expect(cues[0].localStart, Duration.zero);
    expect(cues[1].localStart, const Duration(seconds: 1));
    expect(cues[2].wordIndex, 2);
    expect(cues[2].chunkIndex, 1);
    expect(cues[2].start, const Duration(seconds: 2));
    expect(cues[2].localStart, Duration.zero);
    expect(cues[3].localStart, const Duration(seconds: 3));

    expect(
      wordIndexForChunkPosition(
        chunkIndex: 1,
        position: const Duration(seconds: 4),
        cues: cues,
      ),
      3,
    );
  });

  test('chunk lookup handles boundaries, missing chunks and long timelines',
      () {
    final cues = buildChunkedWordCues(
      chunkWordCounts: List.filled(200, 50),
      chunkDurations: List.filled(200, const Duration(seconds: 5)),
      fallbackTotalDuration: const Duration(seconds: 1000),
    );
    for (final chunk in [0, 1, 71, 199]) {
      for (final millis in [-1, 0, 99, 100, 4999, 5000]) {
        final chunkCues = cues.where((cue) => cue.chunkIndex == chunk).toList();
        final position = Duration(milliseconds: millis);
        final matched = chunkCues.where(
            (cue) => position >= cue.localStart && position < cue.localEnd);
        final expected = matched.isNotEmpty
            ? matched.first.wordIndex
            : position < chunkCues.first.localStart
                ? chunkCues.first.wordIndex
                : chunkCues.last.wordIndex;
        expect(
            wordIndexForChunkPosition(
                chunkIndex: chunk, position: position, cues: cues),
            expected);
      }
    }
    expect(
        wordIndexForChunkPosition(
            chunkIndex: 999, position: Duration.zero, cues: cues),
        wordIndexForPosition(Duration.zero, cues));
  });

  test('aligned cues use unequal speech timings for highlight and seek', () {
    final estimates = buildChunkedWordCues(
      chunkWordCounts: [2, 2],
      chunkDurations: [const Duration(seconds: 4), const Duration(seconds: 3)],
      fallbackTotalDuration: const Duration(seconds: 7),
    );
    final cues = alignChunkWordCues(
      cues: estimates,
      chunks: ['  a enormous ', 'next word'],
      timings: const [
        [
          SpokenWordTiming(
              textStart: 2,
              textEnd: 3,
              start: Duration(milliseconds: 200),
              end: Duration(milliseconds: 400)),
          SpokenWordTiming(
              textStart: 4,
              textEnd: 12,
              start: Duration(milliseconds: 600),
              end: Duration(seconds: 3)),
        ],
        [
          SpokenWordTiming(
              textStart: 0,
              textEnd: 4,
              start: Duration(milliseconds: 100),
              end: Duration(milliseconds: 800)),
          SpokenWordTiming(
              textStart: 5,
              textEnd: 9,
              start: Duration(seconds: 2),
              end: Duration(milliseconds: 2500)),
        ],
      ],
    );
    expect(seekTargetForWord(1, cues)!.position,
        const Duration(milliseconds: 600));
    expect(fullySourceTimedChunks(cues), {0, 1});
    expect(seekTargetForWord(3, cues)!.chunkIndex, 1);
    expect(seekTargetForWord(3, cues)!.position, const Duration(seconds: 2));
    expect(
        wordIndexForChunkPosition(
            chunkIndex: 0,
            position: const Duration(milliseconds: 700),
            cues: cues),
        1);
    expect(
        wordIndexForChunkPosition(
            chunkIndex: 1, position: const Duration(seconds: 1), cues: cues),
        2);
  });

  test('incomplete speech timing leaves the chunk estimates intact', () {
    final estimates = buildWordCues(2, const Duration(seconds: 4));
    final cues = alignChunkWordCues(cues: estimates, chunks: [
      'one two'
    ], timings: const [
      [
        SpokenWordTiming(
            textStart: 0,
            textEnd: 3,
            start: Duration.zero,
            end: Duration(seconds: 1)),
      ]
    ]);
    expect(cues[1].localStart, const Duration(seconds: 2));
  });

  test('Android grouped date markers retain the original source range', () {
    const text = 'On 21 March 2025 today';
    const duration = Duration(seconds: 3);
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
    final chunk = SourceTimingChunk(
        textStart: 0,
        textLength: text.length,
        timings: validatedSourceTimings(
            text: text, duration: duration, timings: timings));
    expect(sourceRangeAtPosition(chunk, const Duration(milliseconds: 1100)),
        const TextRange(start: 3, end: 16));
    final words = computeWordBoundaries(text);
    for (final index in [1, 2, 3]) {
      expect(sourceTimingForWord(chunk, words[index])!.start,
          const Duration(milliseconds: 200));
    }
  });

  test('interpolates before and after anchors without changing other chunks',
      () {
    final estimates = buildChunkedWordCues(
      chunkWordCounts: [5, 2],
      chunkDurations: [const Duration(seconds: 5), const Duration(seconds: 2)],
      fallbackTotalDuration: const Duration(seconds: 7),
    );
    final cues = alignChunkWordCues(
      cues: estimates,
      chunks: ['a b c d e', 'x y'],
      timings: const [
        [
          SpokenWordTiming(
              textStart: 2,
              textEnd: 3,
              start: Duration(seconds: 1),
              end: Duration(seconds: 2)),
          SpokenWordTiming(
              textStart: 6,
              textEnd: 7,
              start: Duration(seconds: 3),
              end: Duration(seconds: 4)),
        ],
        [
          SpokenWordTiming(
              textStart: 0,
              textEnd: 1,
              start: Duration(milliseconds: 100),
              end: Duration(seconds: 1)),
          SpokenWordTiming(
              textStart: 2,
              textEnd: 3,
              start: Duration(seconds: 1),
              end: Duration(seconds: 2)),
        ],
      ],
      allowPartial: true,
    );
    expect(cues.take(5).map((cue) => cue.localStart.inMilliseconds),
        [0, 1000, 2000, 3000, 4000]);
    expect(cues.take(5).map((cue) => cue.hasSourceTiming),
        [false, true, false, true, false]);
    expect(cues[5].start, const Duration(milliseconds: 5100));
    expect(fullySourceTimedChunks(cues), {1});
  });

  test('invalid or impossible partial alignment retains estimates', () {
    final estimates = buildWordCues(3, const Duration(seconds: 3));
    for (final timings in <List<SpokenWordTiming>>[
      const [],
      const [
        SpokenWordTiming(
            textStart: 2,
            textEnd: 3,
            start: Duration.zero,
            end: Duration(seconds: 1))
      ],
      const [
        SpokenWordTiming(
            textStart: 0,
            textEnd: 3,
            start: Duration(milliseconds: 100),
            end: Duration(seconds: 1))
      ],
      const [
        SpokenWordTiming(
            textStart: 0,
            textEnd: 1,
            start: Duration(seconds: 2),
            end: Duration(seconds: 3)),
        SpokenWordTiming(
            textStart: 4,
            textEnd: 5,
            start: Duration(seconds: 1),
            end: Duration(seconds: 2)),
      ],
      const [
        SpokenWordTiming(
            textStart: -1,
            textEnd: 1,
            start: Duration(milliseconds: 100),
            end: Duration(seconds: 1))
      ],
    ]) {
      final cues = alignChunkWordCues(
          cues: estimates,
          chunks: ['a b c'],
          timings: [timings],
          allowPartial: true);
      expect(cues.map((cue) => cue.localStart),
          estimates.map((cue) => cue.localStart));
      expect(fullySourceTimedChunks(cues), isEmpty);
    }
  });

  test('source ranges preserve groups and leave timing gaps empty', () {
    const text = '😀 On 21 March 2025 today';
    const timings = [
      SpokenWordTiming(
          textStart: 3,
          textEnd: 5,
          start: Duration(milliseconds: 100),
          end: Duration(milliseconds: 200)),
      SpokenWordTiming(
          textStart: 6,
          textEnd: 19,
          start: Duration(milliseconds: 400),
          end: Duration(milliseconds: 900)),
      SpokenWordTiming(
          textStart: 20,
          textEnd: 25,
          start: Duration(seconds: 1),
          end: Duration(milliseconds: 1300)),
    ];
    final chunk = SourceTimingChunk(
      textStart: 10,
      textLength: text.length,
      timings: validatedSourceTimings(
          text: text, duration: const Duration(seconds: 2), timings: timings),
    );
    expect(sourceRangeAtPosition(chunk, Duration.zero), isNull);
    expect(sourceRangeAtPosition(chunk, const Duration(milliseconds: 100)),
        const TextRange(start: 13, end: 15));
    expect(sourceRangeAtPosition(chunk, const Duration(milliseconds: 200)),
        isNull);
    expect(sourceRangeAtPosition(chunk, const Duration(milliseconds: 400)),
        const TextRange(start: 16, end: 29));
    expect(sourceRangeAtPosition(chunk, const Duration(milliseconds: 900)),
        isNull);
    final words = computeWordBoundaries('          $text');
    const group = TextRange(start: 16, end: 29);
    expect(firstWordForSourceRange(group, words), 1);
    expect(sourceTimingForWord(chunk, words[1]), same(timings[1]));
    expect(sourceTimingForWord(chunk, words[2]), same(timings[1]));
    expect(sourceTimingForWord(chunk, words[3]), same(timings[1]));
  });

  test('start-based source lookup holds exact ranges across gaps and bounds',
      () {
    const text = 'first missing group of words after';
    const timings = [
      SpokenWordTiming(
          textStart: 0,
          textEnd: 5,
          start: Duration(milliseconds: 100),
          end: Duration(milliseconds: 200)),
      SpokenWordTiming(
          textStart: 14,
          textEnd: 28,
          start: Duration(milliseconds: 500),
          end: Duration(milliseconds: 800),
          hasReliableEnd: false),
      SpokenWordTiming(
          textStart: 29,
          textEnd: 34,
          start: Duration(seconds: 1),
          end: Duration(milliseconds: 1200)),
    ];
    final chunk = SourceTimingChunk(
      textStart: 11,
      textLength: text.length,
      timings: validatedSourceTimings(
          text: text, duration: const Duration(seconds: 2), timings: timings),
    );
    expect(chunk.timings, hasLength(3));
    for (final millis in [-1, 0, 99]) {
      expect(
          sourceRangeAtOrBeforePosition(chunk, Duration(milliseconds: millis)),
          isNull);
    }
    for (final millis in [100, 199, 200, 499]) {
      expect(
          sourceRangeAtOrBeforePosition(chunk, Duration(milliseconds: millis)),
          const TextRange(start: 11, end: 16),
          reason: 'No start is invented for the missing word');
    }
    for (final millis in [500, 799, 800, 999]) {
      expect(
          sourceRangeAtOrBeforePosition(chunk, Duration(milliseconds: millis)),
          const TextRange(start: 25, end: 39),
          reason: 'The grouped engine range remains intact');
    }
    for (final millis in [1000, 1200, 2000, 3000]) {
      expect(
          sourceRangeAtOrBeforePosition(chunk, Duration(milliseconds: millis)),
          const TextRange(start: 40, end: 45));
    }
    expect(sourceRangeAtPosition(chunk, const Duration(milliseconds: 200)),
        isNull);
    expect(
        sourceRangeAtPosition(chunk, const Duration(milliseconds: 600)), isNull,
        reason: 'The existing strict interval lookup remains unchanged');
  });

  test('start-based grouped ranges retain document-global UTF-16 offsets', () {
    const text = '😀 one two';
    final timings = validatedSourceTimings(
      text: text,
      duration: const Duration(seconds: 1),
      timings: const [
        SpokenWordTiming(
            textStart: 3,
            textEnd: 10,
            start: Duration(milliseconds: 100),
            end: Duration(milliseconds: 200),
            hasReliableEnd: false),
      ],
    );
    final chunk = SourceTimingChunk(
        textStart: 20, textLength: text.length, timings: timings);
    expect(timings, hasLength(1));
    expect(
        sourceRangeAtOrBeforePosition(chunk, const Duration(milliseconds: 100)),
        const TextRange(start: 23, end: 30));
    expect(
        sourceRangeAtOrBeforePosition(chunk, const Duration(milliseconds: 900)),
        const TextRange(start: 23, end: 30));
  });

  test('start-based source lookup handles empty and rejected timings', () {
    final empty = SourceTimingChunk(textStart: 0, textLength: 3);
    expect(sourceRangeAtOrBeforePosition(empty, Duration.zero), isNull);
    expect(
        sourceRangeAtOrBeforePosition(empty, const Duration(days: 1)), isNull);
    final rejected = validatedSourceTimings(
      text: 'one',
      duration: const Duration(seconds: 1),
      timings: const [
        SpokenWordTiming(
            textStart: 0,
            textEnd: 3,
            start: Duration(milliseconds: -1),
            end: Duration(milliseconds: 100)),
      ],
    );
    final chunk =
        SourceTimingChunk(textStart: 0, textLength: 3, timings: rejected);
    expect(sourceRangeAtOrBeforePosition(chunk, const Duration(seconds: 1)),
        isNull);
  });

  test('start-based lookup matches ordered starts over a long chunk', () {
    const count = 512;
    final text = List.filled(count, 'x ').join();
    final timings = [
      for (var i = 0; i < count; i++)
        SpokenWordTiming(
          textStart: i * 2,
          textEnd: i * 2 + 1,
          start: Duration(microseconds: i * 3000 + 1000),
          end: Duration(microseconds: i * 3000 + 2000),
        ),
    ];
    final chunk = SourceTimingChunk(
      textStart: 5,
      textLength: text.length,
      timings: validatedSourceTimings(
          text: text, duration: const Duration(seconds: 2), timings: timings),
    );
    expect(chunk.timings, hasLength(count));
    for (var micros = 0; micros < 1540000; micros += 997) {
      final index = ((micros - 1000) ~/ 3000).clamp(0, count - 1);
      final expected = micros < 1000
          ? null
          : TextRange(start: 5 + index * 2, end: 6 + index * 2);
      expect(
          sourceRangeAtOrBeforePosition(chunk, Duration(microseconds: micros)),
          expected,
          reason: 'position $micros µs');
    }
  });

  test('unknown ends keep exact onsets seekable without active highlights', () {
    const text = 'one two three four five';
    const timings = [
      SpokenWordTiming(
          textStart: 0,
          textEnd: 3,
          start: Duration(milliseconds: 100),
          end: Duration(milliseconds: 300)),
      SpokenWordTiming(
          textStart: 4,
          textEnd: 13,
          start: Duration(milliseconds: 400),
          end: Duration(seconds: 1),
          hasReliableEnd: false),
      SpokenWordTiming(
          textStart: 14,
          textEnd: 18,
          start: Duration(seconds: 1),
          end: Duration(milliseconds: 1300)),
      SpokenWordTiming(
          textStart: 19,
          textEnd: 23,
          start: Duration(milliseconds: 1500),
          end: Duration(seconds: 2),
          hasReliableEnd: false),
    ];
    final validated = validatedSourceTimings(
        text: text, duration: const Duration(seconds: 2), timings: timings);
    expect(validated, hasLength(4));
    expect(validated.map((timing) => timing.hasReliableEnd),
        [true, false, true, false]);
    final chunk = SourceTimingChunk(
        textStart: 0, textLength: text.length, timings: validated);
    expect(sourceRangeAtPosition(chunk, const Duration(milliseconds: 299)),
        const TextRange(start: 0, end: 3));
    for (final millis in [300, 400, 700, 999]) {
      expect(
          sourceRangeAtPosition(chunk, Duration(milliseconds: millis)), isNull,
          reason: 'No reliable end at $millis ms');
    }
    expect(sourceRangeAtPosition(chunk, const Duration(seconds: 1)),
        const TextRange(start: 14, end: 18));
    for (final millis in [1300, 1500, 1999, 2000]) {
      expect(
          sourceRangeAtPosition(chunk, Duration(milliseconds: millis)), isNull,
          reason: 'No reliable end at $millis ms');
    }
    final words = computeWordBoundaries(text);
    for (final index in [1, 2]) {
      final timing = sourceTimingForWord(chunk, words[index]);
      expect(timing, same(timings[1]));
      expect(timing!.start, const Duration(milliseconds: 400));
      expect(timing.hasReliableEnd, isFalse);
    }
    expect(sourceTimingForWord(chunk, words[4])!.start,
        const Duration(milliseconds: 1500));
  });

  test('unknown end bounds still require valid ordered source timings', () {
    const first = SpokenWordTiming(
        textStart: 0,
        textEnd: 3,
        start: Duration(milliseconds: 100),
        end: Duration(milliseconds: 600),
        hasReliableEnd: false);
    final invalidCases = <List<SpokenWordTiming>>[
      [
        first,
        const SpokenWordTiming(
            textStart: 4,
            textEnd: 7,
            start: Duration(milliseconds: 500),
            end: Duration(milliseconds: 900)),
      ],
      const [
        SpokenWordTiming(
            textStart: 0,
            textEnd: 3,
            start: Duration(milliseconds: 100),
            end: Duration(milliseconds: 100),
            hasReliableEnd: false),
      ],
      const [
        SpokenWordTiming(
            textStart: 0,
            textEnd: 3,
            start: Duration(milliseconds: 100),
            end: Duration(seconds: 3),
            hasReliableEnd: false),
      ],
      const [
        SpokenWordTiming(
            textStart: 0,
            textEnd: 3,
            start: Duration(milliseconds: -1),
            end: Duration(milliseconds: 500),
            hasReliableEnd: false),
      ],
    ];
    for (final timings in invalidCases) {
      expect(
          validatedSourceTimings(
              text: 'one two',
              duration: const Duration(seconds: 2),
              timings: timings),
          isEmpty);
    }
  });

  test('source timings reject invalid and overlapping intervals', () {
    const good = SpokenWordTiming(
        textStart: 0,
        textEnd: 3,
        start: Duration(milliseconds: 100),
        end: Duration(milliseconds: 500));
    final cases = <List<SpokenWordTiming>>[
      [good, good],
      [
        good,
        const SpokenWordTiming(
            textStart: 4,
            textEnd: 7,
            start: Duration(milliseconds: 400),
            end: Duration(seconds: 1))
      ],
      [
        good,
        const SpokenWordTiming(
            textStart: 4,
            textEnd: 7,
            start: Duration(seconds: 1),
            end: Duration(seconds: 4))
      ],
      [
        const SpokenWordTiming(
            textStart: 0,
            textEnd: 3,
            start: Duration(milliseconds: -1),
            end: Duration(seconds: 1))
      ],
      [
        const SpokenWordTiming(
            textStart: 0,
            textEnd: 3,
            start: Duration(seconds: 1),
            end: Duration(seconds: 1))
      ],
    ];
    for (final timings in cases) {
      expect(
          validatedSourceTimings(
              text: 'one two',
              duration: const Duration(seconds: 2),
              timings: timings),
          isEmpty);
    }
    expect(
        validatedSourceTimings(
            text: '😀 x',
            duration: const Duration(seconds: 1),
            timings: const [
              SpokenWordTiming(
                  textStart: 1,
                  textEnd: 2,
                  start: Duration.zero,
                  end: Duration(milliseconds: 100))
            ]),
        isEmpty);
  });

  test('uncovered and partially covered words have no source seek', () {
    final words = computeWordBoundaries('first middle last');
    final chunk =
        SourceTimingChunk(textStart: 0, textLength: 17, timings: const [
      SpokenWordTiming(
          textStart: 0,
          textEnd: 5,
          start: Duration(milliseconds: 100),
          end: Duration(milliseconds: 300)),
      SpokenWordTiming(
          textStart: 13,
          textEnd: 16,
          start: Duration(seconds: 1),
          end: Duration(seconds: 2)),
    ]);
    expect(sourceTimingForWord(chunk, words[0])!.start,
        const Duration(milliseconds: 100));
    expect(sourceTimingForWord(chunk, words[1]), isNull);
    expect(sourceTimingForWord(chunk, words[2]), isNull);
  });

  test('seekTargetForWord returns chunk-local seek target', () {
    final cues = buildChunkedWordCues(
      chunkWordCounts: const [2, 3],
      chunkDurations: const [Duration(seconds: 2), Duration(seconds: 9)],
      fallbackTotalDuration: const Duration(seconds: 11),
    );

    final target = seekTargetForWord(4, cues);

    expect(target, isNotNull);
    expect(target!.chunkIndex, 1);
    expect(target.position, const Duration(seconds: 6));
  });
}

List<({int index, int start, int end})> _boundarySpans(String text) => [
      for (final word in computeWordBoundaries(text))
        (index: word.index, start: word.start, end: word.end),
    ];

final _legacyTokenPattern = RegExp(r'\S+');

List<({int index, int start, int end})> _legacyBoundarySpans(String text) {
  final result = <({int index, int start, int end})>[];
  for (final token in _legacyTokenPattern.allMatches(text)) {
    var offset = token.start;
    int? start;
    int? end;
    for (final rune in text.substring(token.start, token.end).runes) {
      final width = rune > 0xffff ? 2 : 1;
      if ((rune >= 0x30 && rune <= 0x39) ||
          (rune >= 0x41 && rune <= 0x5a) ||
          (rune >= 0x61 && rune <= 0x7a) ||
          (rune >= 0xc0 && rune <= 0xd6) ||
          (rune >= 0xd8 && rune <= 0xf6) ||
          (rune >= 0xf8 && rune <= 0x2af)) {
        start ??= offset;
        end = offset + width;
      }
      offset += width;
    }
    if (start != null && end != null) {
      result.add((index: result.length, start: start, end: end));
    }
  }
  return result;
}
