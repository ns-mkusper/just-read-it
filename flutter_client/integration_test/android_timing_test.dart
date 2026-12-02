import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:just_read_it/services/audio_handler.dart';
import 'package:just_read_it/services/model_repository.dart';
import 'package:just_read_it/services/tts_service.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('Android voice markers feed playback and queued word seeks',
      (tester) async {
    const text = 'A remarkable transformation needs careful attention. '
        'Some short words and extraordinary words have different durations. '
        'The next sentence keeps the audio playing.';
    final container = ProviderContainer();
    addTearDown(container.dispose);
    await tester.runAsync(() async {
      container
          .read(ttsConfigProvider.notifier)
          .selectVoice(const VoiceSelection(
            id: 'android-system',
            displayName: 'Android Default Voice',
            backend: TtsEngineBackend.androidSystem,
          ));
      final speech = container.read(ttsServiceProvider);
      await speech.speak(text);
      final handler = await container.read(audioHandlerProvider);
      await handler.pause();
      final cues = container.read(wordCuesProvider);
      expect(cues.length, greaterThan(15));
      expect(container.read(wordTimingApproximateProvider), isFalse,
          reason: 'This emulator voice should supply complete file markers');
      final lengths = cues.map((c) => c.localEnd - c.localStart).toSet();
      expect(lengths.length, greaterThan(5),
          reason: 'Word markers must not be evenly spaced estimates');
      for (final word in [1, 5, 10, 3]) {
        await speech.seekToWord(word);
        expect(container.read(currentWordIndexProvider), word);
        expect((handler.position - cues[word].localStart).abs(),
            lessThan(const Duration(milliseconds: 100)));
      }
      await handler.hardStop();

      final longText = List.filled(
              12, 'A short phrase followed by a remarkably long expression.')
          .join(' ');
      await speech.speak(longText);
      await handler.pause();
      final last = container.read(wordBoundariesProvider).length - 2;
      await speech.seekToWord(last).timeout(const Duration(seconds: 60));
      final target = container.read(wordCuesProvider)[last];
      expect(target.chunkIndex, greaterThan(0));
      expect(handler.currentIndex, target.chunkIndex);
      expect((handler.position - target.localStart).abs(),
          lessThan(const Duration(milliseconds: 100)));
      await handler.hardStop();
    });
  });
}
