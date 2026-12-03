import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:just_read_it/services/audio_handler.dart';
import 'package:just_read_it/services/text_analysis.dart';
import 'package:just_read_it/services/tts_service.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('real Flite playback follows its word cues and seeks',
      (tester) async {
    const text = 'A remarkable transformation needs careful attention. '
        'Some short words and extraordinary words have different durations. '
        'The next sentence is here to keep the recording playing.';
    final container = ProviderContainer();
    addTearDown(container.dispose);
    await tester.runAsync(() async {
      final speech = container.read(ttsServiceProvider);
      await speech.speak(text);
      final handler = await container.read(audioHandlerProvider);
      await handler.pause();
      final cues = container.read(wordCuesProvider);
      expect(container.read(wordTimingApproximateProvider), isFalse);
      expect(cues.length, greaterThan(15));
      expect(cues.map((cue) => cue.chunkIndex).toSet(), {0});

      for (final word in [1, 5, 10, 3]) {
        await speech.seekToWord(word);
        expect(container.read(currentWordIndexProvider), word);
        expect((handler.position - cues[word].localStart).abs(),
            lessThan(const Duration(milliseconds: 100)));
      }

      for (final speed in [1.0, 1.5, 2.0]) {
        await handler.setPlaybackSpeed(speed);
        await speech.seekToWord(0);
        final observed = <int>[];
        final errors = <String>[];
        final subscription = container.listen<int>(currentWordIndexProvider,
            (previous, current) {
          final pos = handler.position;
          final before = wordIndexForChunkPosition(
            chunkIndex: handler.currentIndex ?? 0,
            position: pos - const Duration(milliseconds: 120),
            cues: cues,
          );
          final after = wordIndexForChunkPosition(
            chunkIndex: handler.currentIndex ?? 0,
            position: pos + const Duration(milliseconds: 120),
            cues: cues,
          );
          if (current < before || current > after) {
            errors.add(
                'speed=$speed position=$pos word=$current expected=$before..$after');
          }
          observed.add(current);
        });
        unawaited(handler.play());
        await Future<void>.delayed(const Duration(milliseconds: 2600));
        await handler.pause();
        subscription.close();
        expect(errors, isEmpty, reason: errors.join('\n'));
        expect(observed.toSet().length, greaterThanOrEqualTo(4),
            reason: 'Expected several word transitions at ${speed}x');
        debugPrint(
            'JRI_FLITE_TRACKING_SPEED_${speed}X_WORDS=${observed.toSet().length}');
      }
      await handler.hardStop();
      debugPrint('JRI_FLITE_FIDELITY_VALIDATED');

      final longText = List.filled(
        22,
        'A short phrase followed by a remarkably long expression.',
      ).join(' ');
      await speech.speak(longText);
      await handler.pause();
      final index = container.read(wordBoundariesProvider).length - 2;
      final expectedChunk = container.read(wordCuesProvider)[index].chunkIndex;
      expect(expectedChunk, greaterThan(0));
      await speech.seekToWord(index).timeout(const Duration(seconds: 60));
      final target = container.read(wordCuesProvider)[index];
      expect(handler.currentIndex, expectedChunk);
      expect(container.read(currentWordIndexProvider), index);
      expect((handler.position - target.localStart).abs(),
          lessThan(const Duration(milliseconds: 100)));
      expect(container.read(wordTimingApproximateProvider), isFalse);

      final firstChunkCues = container
          .read(wordCuesProvider)
          .where((cue) => cue.chunkIndex == 0)
          .toList();
      await handler.setPlaybackSpeed(2.0);
      await speech
          .seekToWord(firstChunkCues[firstChunkCues.length - 2].wordIndex);
      unawaited(handler.play());
      final deadline = DateTime.now().add(const Duration(seconds: 8));
      while (handler.currentIndex != 1 && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(handler.currentIndex, 1,
          reason: 'Playback should enter the next chunk');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final position = handler.position;
      final active = container.read(currentWordIndexProvider);
      final updatedCues = container.read(wordCuesProvider);
      final before = wordIndexForChunkPosition(
          chunkIndex: 1,
          position: position - const Duration(milliseconds: 120),
          cues: updatedCues);
      final after = wordIndexForChunkPosition(
          chunkIndex: 1,
          position: position + const Duration(milliseconds: 120),
          cues: updatedCues);
      expect(active, inInclusiveRange(before, after));
      await handler.hardStop();
      debugPrint('JRI_FLITE_LATER_CHUNK_SEEK_VALIDATED');
      debugPrint('JRI_FLITE_CHUNK_TRANSITION_VALIDATED');
    });
  });
}
