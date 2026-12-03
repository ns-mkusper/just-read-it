// Match the app's Material widget tree.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:just_read_it/services/audio_handler.dart';
import 'package:just_read_it/services/text_analysis.dart';
import 'package:just_read_it/services/tts_preferences_repository.dart';
import 'package:just_read_it/services/tts_service.dart';
import 'package:just_read_it/ui/player_screen.dart';

// Run with: timeout 8m flutter test --dart-define=HIGHLIGHT_BENCHMARK=true test/performance/highlight_render_perf_test.dart -r expanded
// This measures debug-mode widget-test wall time, not device frame timings or
// audible synchronization. The pump includes build, layout, paint and callbacks.
void main() {
  const enabled = bool.fromEnvironment('HIGHLIGHT_BENCHMARK');
  const warmupTransitions = 1;
  // Assume 200 words/minute at 1x: at 1.5x, a word takes 200 ms.
  const wordInterval = Duration(milliseconds: 200);

  for (final wordCount in [4000, 20000, 60000]) {
    // Keep the expensive long-document case bounded. Its three samples are
    // descriptive only; high percentiles are not statistically meaningful.
    final measuredTransitions = wordCount == 4000 ? 6 : 3;
    testWidgets('highlight render benchmark $wordCount words', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final text = _fixture(wordCount);
      final boundaries = computeWordBoundaries(text);
      expect(boundaries.length, wordCount);
      final speech = _FakeSpeechService();
      final container = ProviderContainer(overrides: [
        ttsServiceProvider.overrideWithValue(speech),
        ttsPreferencesRepositoryProvider.overrideWithValue(_FakePreferences()),
        audioHandlerProvider.overrideWithValue(
          Future.value(TtsAudioHandler(player: _FakeAudioPlayerController())),
        ),
      ]);
      addTearDown(container.dispose);
      container.read(wordBoundariesProvider.notifier).state = boundaries;

      final initialWatch = Stopwatch()..start();
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp(home: PlayerScreen(text: text)),
      ));
      initialWatch.stop();
      await tester.pump();
      expect(speech.calls, 1);
      expect(
          find.byKey(const Key('player.highlight.rich_text')), findsOneWidget);

      // ignore: avoid_print
      print('HIGHLIGHT_PERF words=$wordCount chars=${text.length} '
          'initial_pump_ms=${_ms(initialWatch.elapsedMicroseconds)} '
          'interval_ms=${wordInterval.inMilliseconds} '
          'warmup_per_region=$warmupTransitions samples_per_region=$measuredTransitions');
      final all = <int>[];
      final starts = <String, int>{
        'beginning': 1,
        if (wordCount < 60000) ...{
          'middle': wordCount ~/ 2,
          'end': wordCount - warmupTransitions - measuredTransitions - 1,
        },
      };
      final regionResults = <String, List<int>>{};
      for (final entry in starts.entries) {
        // Position the viewport before timing consecutive transitions.
        if (entry.value != 1) {
          container.read(currentWordIndexProvider.notifier).state =
              entry.value - 1;
          await tester.pump();
          await tester.pump();
        }
        final samples = <int>[];
        for (var i = 0; i < warmupTransitions + measuredTransitions; i++) {
          final watch = Stopwatch()..start();
          container.read(currentWordIndexProvider.notifier).state =
              entry.value + i;
          await tester.pump(wordInterval);
          watch.stop();
          if (i >= warmupTransitions) {
            samples.add(watch.elapsedMicroseconds);
            // ignore: avoid_print
            print('HIGHLIGHT_SAMPLE words=$wordCount region=${entry.key} '
                'index=${entry.value + i} pump_ms=${_ms(watch.elapsedMicroseconds)}');
          }
        }
        expect(container.read(currentWordIndexProvider),
            entry.value + warmupTransitions + measuredTransitions - 1);
        regionResults[entry.key] = samples;
        all.addAll(samples);
      }

      for (final entry in regionResults.entries) {
        _report(entry.key, entry.value);
      }
      _report('all', all);
      await tester.pumpWidget(const SizedBox.shrink());
    }, skip: !enabled);
  }
}

String _fixture(int wordCount) {
  const words = [
    'The',
    'reader',
    'follows',
    'a',
    'clear',
    'sentence',
    'with',
    'several',
    'different',
    'words.'
  ];
  return List.generate(wordCount, (index) => words[index % words.length])
      .join(' ');
}

void _report(String region, List<int> samples) {
  final sorted = [...samples]..sort();
  int percentile(double fraction) =>
      sorted[(sorted.length * fraction).ceil() - 1];
  final over16 = samples.where((us) => us > 16700).length;
  final over25 = samples.where((us) => us > 25000).length;
  // ignore: avoid_print
  print('HIGHLIGHT_PERF region=$region n=${samples.length} '
      'p50_ms=${_ms(percentile(.50))} p95_ms=${_ms(percentile(.95))} '
      'p99_ms=${_ms(percentile(.99))} max_ms=${_ms(sorted.last)} '
      'over_16_7ms=$over16 over_25ms=$over25');
}

String _ms(int microseconds) => (microseconds / 1000).toStringAsFixed(2);

class _FakeSpeechService implements SpeechService {
  var calls = 0;

  @override
  Future<void> speak(String rawText) async => calls++;

  @override
  Future<void> seekToWord(int wordIndex) async {}
}

class _FakePreferences extends TtsPreferencesRepository {
  @override
  Future<Map<String, VoicePlaybackPreference>> loadPreferences() async => {};
}

class _FakeAudioPlayerController implements AudioPlayerController {
  @override
  Stream<PlaybackEvent> get playbackEventStream => const Stream.empty();
  @override
  Stream<Duration> get positionStream => const Stream.empty();
  @override
  Stream<int?> get currentIndexStream => const Stream.empty();
  @override
  Stream<bool> get playingStream => const Stream.empty();
  @override
  Duration get position => Duration.zero;
  @override
  Duration get bufferedPosition => Duration.zero;
  @override
  int? get currentIndex => 0;
  @override
  bool get playing => true;
  @override
  double get speed => 1.5;
  @override
  ProcessingState get processingState => ProcessingState.ready;
  @override
  Future<void> play() async {}
  @override
  Future<void> pause() async {}
  @override
  Future<void> stop() async {}
  @override
  Future<void> setSpeed(double speed) async {}
  @override
  Future<void> setAudioSource(AudioSource source) async {}
  @override
  Future<void> seek(Duration position, {int? index}) async {}
}
