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

  test('partial Android date markers bound estimates and remain approximate',
      () {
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
    final cues = alignChunkWordCues(
      cues: buildWordCues(5, duration),
      chunks: [text],
      timings: [timings],
      allowPartial: true,
    );
    expect(cues.map((cue) => cue.localStart.inMilliseconds),
        [100, 575, 1050, 1525, 2000]);
    expect(cues.map((cue) => cue.hasSourceTiming),
        [true, false, false, false, true]);
    expect(fullySourceTimedChunks(cues), isEmpty);
    expect(seekTargetForWord(4, cues)!.position, const Duration(seconds: 2));
    expect(
        wordIndexForChunkPosition(
            chunkIndex: 0,
            position: const Duration(milliseconds: 1100),
            cues: cues),
        2);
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
