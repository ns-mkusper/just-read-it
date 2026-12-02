import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:just_read_it/services/audio_handler.dart';
import 'package:just_read_it/services/model_repository.dart';
import 'package:just_read_it/services/text_analysis.dart';
import 'package:just_read_it/services/tts_service.dart';
import 'package:path_provider/path_provider.dart';

// The companion tool instruments a temporary project copy to write each exact
// native synthesis input beside its WAV. It never changes the production bridge.
// Offline forced alignment is a candidate, not adjudicated ground truth.
const _corpus =
    '''Before sunrise the library keeper opened the heavy wooden door and listened to the rain. Across the street a baker carried warm bread toward the waiting market stall. Several neighbors stopped to ask whether the bridge would reopen before the weekend. Nobody knew the answer, but everyone agreed that the river looked unusually high.

Inside the quiet building, a student arranged notebooks beside a small green lamp. She planned to compare old maps with recent photographs of the valley. The first map showed a narrow path following the edge of the forest. A later drawing placed the same path closer to a cluster of houses. These differences suggested that the landscape had changed over many generations.

At noon the clouds began to clear and the water reflected a pale blue sky. A delivery driver brought boxes filled with paper, pencils, and replacement batteries. The keeper checked every label before placing the supplies on a shelf. One box contained a letter from a former visitor who now lived abroad. He remembered the room as a place where difficult questions could be explored patiently.

After lunch a group of children gathered around a table for a reading lesson. Their teacher chose a story about an inventor who built an unusual clock. Each child took a turn describing what might happen when the clock stopped. Some imagined a sudden silence while others pictured a city moving backwards. The teacher encouraged different answers and asked everyone to explain their reasoning.

Meanwhile a mechanic examined the old bridge with a flashlight and a measuring tape. She found several loose bolts but saw no evidence of damage to the main beams. Her report recommended careful repairs followed by another inspection in the morning. The town council promised to publish the findings once the work was complete. For now pedestrians needed to follow a longer route through the park.

By evening the market had closed and the baker returned with an empty basket. The student finished her notes and thanked the keeper for help with the maps. Outside, the river still moved quickly beneath the shadow of the bridge. A cool breeze lifted leaves from the pavement and scattered them across the square. Tomorrow would bring fresh questions, new visitors, and another chance to learn something useful.
''';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('export Android source audio for candidate acoustic alignment',
      (tester) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    await tester.runAsync(() async {
      const package = String.fromEnvironment('JRI_ACOUSTIC_PACKAGE');
      expect(
          package,
          matches(RegExp(
              r'^com\.example\.just_read_it\.acousticdiag[0-9a-f]{12}$')),
          reason: 'Run only via the isolated diagnostic tool.');
      final cache = await getTemporaryDirectory();
      expect(cache.path, contains('/$package/'),
          reason: 'Run only in the isolated diagnostic package via the tool.');
      container
          .read(ttsConfigProvider.notifier)
          .selectVoice(const VoiceSelection(
            id: 'android-system',
            displayName: 'Android Default Voice',
            backend: TtsEngineBackend.androidSystem,
          ));
      final speech = container.read(ttsServiceProvider);
      final boundaries = computeWordBoundaries(_corpus);
      expect(boundaries.length, 380);
      await speech.speak(_corpus);
      final handler = await container.read(audioHandlerProvider);
      await handler.pause();
      final counts = container.read(wordChunkWordCountsProvider);
      expect(counts.length, greaterThan(1));
      final deadline = DateTime.now().add(const Duration(minutes: 3));
      while ((!handler.isWordChunkAvailable(counts.length - 1) ||
              container.read(wordChunkDurationsProvider).length !=
                  counts.length) &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(handler.isWordChunkAvailable(counts.length - 1), isTrue,
          reason: 'All source WAV chunks must be queued.');
      expect(container.read(wordChunkDurationsProvider).length, counts.length);
      final files = <int, File>{};
      for (final entry in cache.listSync().whereType<File>()) {
        final match = RegExp(r'just_read_it_android_\d+_(\d+)\.wav$')
            .firstMatch(entry.path);
        if (match == null) continue;
        final index = int.parse(match.group(1)!);
        expect(files.containsKey(index), isFalse,
            reason: 'Ambiguous source WAV for chunk $index');
        files[index] = entry;
      }
      expect(files.length, counts.length);
      final chunks = <Map<String, Object?>>[];
      for (var i = 0; i < counts.length; i++) {
        final file = files[i];
        expect(file, isNotNull);
        final textFile = File('${file!.path}.txt');
        expect(await textFile.exists(), isTrue,
            reason: 'Temporary bridge must record exact synthesis text.');
        final text = await textFile.readAsString();
        expect(computeWordBoundaries(text).length, counts[i]);
        chunks
            .add({'index': i, 'text': text, 'wav': file.uri.pathSegments.last});
      }
      expect(chunks.map((c) => c['text'] as String).join(), _corpus);
      final cues = container.read(wordCuesProvider);
      final metadata = {
        'notice':
            'Forced alignment is a candidate, not adjudicated ground truth.',
        'corpus': _corpus,
        'chunks': chunks,
        'boundaries': [
          for (final b in boundaries)
            {
              'index': b.index,
              'start': b.start,
              'end': b.end,
              'word': _corpus.substring(b.start, b.end)
            }
        ],
        'cues': [
          for (final c in cues)
            {
              'wordIndex': c.wordIndex,
              'chunkIndex': c.chunkIndex,
              'localStartUs': c.localStart.inMicroseconds,
              'localEndUs': c.localEnd.inMicroseconds,
              'startUs': c.start.inMicroseconds,
              'endUs': c.end.inMicroseconds
            }
        ],
      };
      await File('${cache.path}/acoustic-metadata.json')
          .writeAsString(jsonEncode(metadata), flush: true);
      await handler.hardStop();
      debugPrint('JRI_ACOUSTIC_SOURCE_EXPORT_READY');
    });
  }, timeout: const Timeout(Duration(minutes: 5)));
}
