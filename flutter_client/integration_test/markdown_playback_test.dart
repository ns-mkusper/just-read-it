import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:just_read_it/services/audio_handler.dart';
import 'package:just_read_it/services/markdown_reading_preference.dart';
import 'package:just_read_it/services/model_repository.dart';
import 'package:just_read_it/services/text_analysis.dart';
import 'package:just_read_it/services/tts_service.dart';
import 'package:path_provider/path_provider.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('Android and Flite play formatted source-timed queued WAVs',
      (tester) async {
    await tester.runAsync(() async {
      final temp = await getTemporaryDirectory();
      final preferences = await Directory.systemTemp.createTemp('jri_md_pref_');
      final container = ProviderContainer(overrides: [
        markdownReadingPreferenceRepositoryProvider.overrideWithValue(
            MarkdownReadingPreferenceRepository(
                directory: Future.value(preferences))),
      ]);
      try {
        for (final voice in [
          const VoiceSelection(
              id: 'flite-classic',
              displayName: 'Flite',
              backend: TtsEngineBackend.fliteClassic),
          const VoiceSelection(
              id: 'android-system',
              displayName: 'Android',
              backend: TtsEngineBackend.androidSystem),
        ]) {
          final existing =
              temp.listSync().whereType<File>().map((f) => f.path).toSet();
          container.read(ttsConfigProvider.notifier).selectVoice(voice);
          container.read(playbackDesiredProvider.notifier).state = false;
          const raw =
              '# Hello world\n\n- one item\n- another item\n\n---\n\nFinal sentence';
          final speech = container.read(ttsServiceProvider);
          await speech.speak(raw);
          final handler = await container.read(audioHandlerProvider);
          final doc = container.read(markdownSessionProvider)!;
          expect(doc.speech, isNot(contains('#')));
          expect(container.read(wordCuesProvider), isEmpty);
          final chunks = container.read(sourceTimingChunksProvider);
          expect(chunks.length, greaterThan(1));
          final deadline = DateTime.now().add(const Duration(seconds: 90));
          while (!handler.isWordChunkAvailable(chunks.length - 1) &&
              DateTime.now().isBefore(deadline)) {
            await Future<void>.delayed(const Duration(milliseconds: 50));
          }
          expect(handler.isWordChunkAvailable(chunks.length - 1), isTrue);
          final refreshed = container.read(sourceTimingChunksProvider);
          expect(refreshed.first.timings, isNotEmpty,
              reason: voice.displayName);
          expect(refreshed.first.timings.first.start,
              greaterThanOrEqualTo(const Duration(milliseconds: 900)));
          final word = container.read(wordBoundariesProvider).first;
          final timing = sourceTimingForWord(refreshed.first, word);
          expect(timing, isNotNull);
          await speech.seekToWord(0);
          expect(handler.currentIndex, 0);
          final actual = handler.position;
          expect((actual - timing!.start).abs(),
              lessThan(const Duration(milliseconds: 10)));
          final files = temp
              .listSync()
              .whereType<File>()
              .where((f) =>
                  !existing.contains(f.path) &&
                  f.uri.pathSegments.last
                      .startsWith('just_read_it_markdown_') &&
                  f.uri.pathSegments.last.endsWith('_0.wav'))
              .toList();
          expect(files, hasLength(1));
          final bytes = await files.single.readAsBytes();
          final view = ByteData.sublistView(bytes);
          int? dataStart;
          int? format;
          int? bits;
          for (var offset = 12; offset + 8 <= bytes.length;) {
            final id = String.fromCharCodes(bytes.sublist(offset, offset + 4));
            final size = view.getUint32(offset + 4, Endian.little);
            if (id == 'fmt ') {
              format = view.getUint16(offset + 8, Endian.little);
              bits = view.getUint16(offset + 22, Endian.little);
            }
            if (id == 'data') dataStart = offset + 8;
            offset += 8 + size + (size & 1);
          }
          expect(dataStart, isNotNull);
          expect(format, isNotNull);
          final silentValue = format == 1 && bits == 8 ? 128 : 0;
          expect(bytes.sublist(dataStart!, dataStart + 1000),
              everyElement(silentValue));
          await handler.hardStop();
        }
      } finally {
        container.dispose();
        await preferences.delete(recursive: true);
      }
    });
  });
}
