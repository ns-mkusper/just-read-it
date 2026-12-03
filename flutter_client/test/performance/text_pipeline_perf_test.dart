import 'package:flutter_test/flutter_test.dart';
import 'package:just_read_it/services/text_analysis.dart';

void main() {
  const iterations = 200;
  final sampleText = _buildSampleText(wordCount: 4000);

  group('text analysis performance', () {
    test('computeWordBoundaries averages under 1500µs for 4k words', () {
      final sw = Stopwatch()..start();
      for (var i = 0; i < iterations; i++) {
        final result = computeWordBoundaries(sampleText);
        expect(result.length, greaterThan(2000));
      }
      sw.stop();
      final perIterationUs = sw.elapsedMicroseconds / iterations;
      expect(
        perIterationUs,
        lessThan(1500),
        reason:
            'Word boundary detection should remain near-linear; saw ${perIterationUs.toStringAsFixed(2)}µs.',
      );
    });

    test('buildWordCues stays under 1200µs for 4k words', () {
      final boundaries = computeWordBoundaries(sampleText);
      final sw = Stopwatch()..start();
      for (var i = 0; i < iterations; i++) {
        final cues =
            buildWordCues(boundaries.length, const Duration(seconds: 240));
        expect(cues, isNotEmpty);
      }
      sw.stop();
      final perIterationUs = sw.elapsedMicroseconds / iterations;
      expect(
        perIterationUs,
        lessThan(1200),
        reason:
            'Cue building should remain linear in the word count; saw ${perIterationUs.toStringAsFixed(2)}µs.',
      );
    });

    test('aligns 4000 words across 100 chunks within 30ms on average', () {
      final chunks = List.filled(100, List.filled(40, 'word').join(' '));
      final timings = chunks.map((chunk) {
        final boundaries = computeWordBoundaries(chunk);
        return [
          for (final boundary in boundaries)
            SpokenWordTiming(
              textStart: boundary.start,
              textEnd: boundary.end,
              start: Duration(milliseconds: boundary.index * 100),
              end: Duration(milliseconds: (boundary.index + 1) * 100),
            ),
        ];
      }).toList();
      final cues = buildChunkedWordCues(
        chunkWordCounts: List.filled(100, 40),
        chunkDurations: List.filled(100, const Duration(seconds: 4)),
        fallbackTotalDuration: const Duration(seconds: 400),
      );
      const runs = 20;
      final watch = Stopwatch()..start();
      for (var i = 0; i < runs; i++) {
        expect(
            alignChunkWordCues(cues: cues, chunks: chunks, timings: timings)
                .length,
            4000);
      }
      final averageMs = watch.elapsedMicroseconds / runs / 1000;
      expect(averageMs, lessThan(30),
          reason: 'Alignment averaged $averageMs ms');
    });

    test('chunk lookup averages under 100µs with 100k words', () {
      final cues = buildChunkedWordCues(
        chunkWordCounts: List.filled(2000, 50),
        chunkDurations: List.filled(2000, const Duration(seconds: 5)),
        fallbackTotalDuration: const Duration(seconds: 10000),
      );
      final watch = Stopwatch()..start();
      for (var i = 0; i < iterations; i++) {
        final chunk = (i * 31) % 2000;
        expect(
          wordIndexForChunkPosition(
            chunkIndex: chunk,
            position: const Duration(seconds: 1),
            cues: cues,
          ),
          chunk * 50 + 10,
        );
      }
      final averageUs = watch.elapsedMicroseconds / iterations;
      expect(averageUs, lessThan(100),
          reason: 'Chunk lookup averaged $averageUs µs');
    });

    test('wordIndexForPosition resolves under 800µs', () {
      final cues = buildWordCues(4000, const Duration(minutes: 5));
      final sw = Stopwatch()..start();
      for (var i = 0; i < iterations; i++) {
        final idx = wordIndexForPosition(
          Duration(milliseconds: i % 300 * 100),
          cues,
        );
        expect(idx, inInclusiveRange(0, 3999));
      }
      sw.stop();
      final perIterationUs = sw.elapsedMicroseconds / iterations;
      expect(
        perIterationUs,
        lessThan(800),
        reason:
            'Index lookup should stay near-constant; saw ${perIterationUs.toStringAsFixed(2)}µs.',
      );
    });
  });
}

String _buildSampleText({required int wordCount}) {
  const seed = 'time travelers whisper through neon-lit alleyways';
  final buffer = StringBuffer();
  while (buffer.length < wordCount * 6) {
    buffer.write(seed);
    buffer.write(' ');
  }
  return buffer.toString();
}
