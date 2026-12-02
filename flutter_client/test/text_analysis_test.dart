import 'package:flutter_test/flutter_test.dart';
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
