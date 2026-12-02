import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:just_read_it/services/audio_handler.dart';
import 'package:just_read_it/services/tts_service.dart';
import 'package:just_read_it/ui/player_screen.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('Stop twice rewinds real audio, display and subsequent Play',
      (tester) async {
    final text = List.filled(
      22,
      'A short phrase followed by a remarkably long expression.',
    ).join(' ');
    final container = ProviderContainer();
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp(home: PlayerScreen(text: text)),
    ));
    await tester.pump(const Duration(milliseconds: 50));
    expect(tester.view.physicalSize.width, greaterThan(0));
    WidgetController.hitTestWarningShouldBeFatal = true;
    addTearDown(() => WidgetController.hitTestWarningShouldBeFatal = false);

    // Stop while startup is still in flight. Loading the source must not
    // start playback after the user has requested Stop.
    await tester.tap(find.byKey(const Key('player.stop')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('player.stop')));
    await tester.pump();
    late TtsAudioHandler handler;
    await tester.runAsync(() async {
      handler = await container.read(audioHandlerProvider);
      final deadline = DateTime.now().add(const Duration(seconds: 30));
      while (container.read(wordChunkDurationsProvider).isEmpty &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(container.read(wordChunkDurationsProvider), isNotEmpty);
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(handler.isPlaying, isFalse,
          reason: 'Stop during startup must prevent autoplay');
    });
    await tester.pump();
    expect(find.text('Play'), findsOneWidget);
    await tester.tap(find.byKey(const Key('player.pause')));
    await tester.pump();

    await tester.runAsync(() async {
      final deadline = DateTime.now().add(const Duration(seconds: 30));
      while (container.read(wordChunkDurationsProvider).length < 2 &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(container.read(wordChunkDurationsProvider).length, greaterThan(1));
      await handler.pause();
      final cues = container.read(wordCuesProvider);
      final target = cues.firstWhere((cue) => cue.chunkIndex == 1);
      await container.read(ttsServiceProvider).seekToWord(target.wordIndex + 2);
      expect(handler.currentIndex, 1);
    });
    await tester.pump();

    await tester.tap(find.byKey(const Key('player.stop')));
    await tester.pump();
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 400)));
    await tester.pump();
    final firstWordOfBlock = container
        .read(wordCuesProvider)
        .firstWhere((cue) => cue.chunkIndex == 1)
        .wordIndex;
    expect(handler.currentIndex, 1,
        reason: 'First Stop should retain the current block');
    expect(handler.position, lessThan(const Duration(milliseconds: 120)));
    expect(container.read(currentWordIndexProvider), firstWordOfBlock);
    expect(
        find.textContaining('Word ${firstWordOfBlock + 1} of'), findsOneWidget);
    await tester.pump();
    final boundary = container.read(wordBoundariesProvider)[firstWordOfBlock];
    final paragraph = tester.renderObject<RenderParagraph>(
      find.byKey(const Key('player.highlight.rich_text')),
    );
    final box = paragraph
        .getBoxesForSelection(TextSelection(
          baseOffset: boundary.start,
          extentOffset: boundary.end,
        ))
        .first
        .toRect();
    final wordCenter = paragraph.localToGlobal(box.center);
    expect(
        tester
            .getRect(find.byKey(const Key('player.highlight.text')))
            .contains(wordCenter),
        isTrue,
        reason: 'The stopped reading position should be visible');

    await tester.tap(find.byKey(const Key('player.pause')));
    await tester.pump();
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 200)));
    await tester.pump();
    expect(handler.currentIndex, 1,
        reason: 'Play after the first Stop should resume the current block');
    await tester.tap(find.byKey(const Key('player.stop')));
    await tester.pump();
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 300)));
    await tester.pump();
    expect(handler.currentIndex, 1,
        reason: 'Play resets the consecutive-Stop sequence');

    await tester.tap(find.byKey(const Key('player.stop')));
    await tester.pump();
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 400)));
    await tester.pump();
    expect(handler.currentIndex, 0);
    expect(handler.position, lessThan(const Duration(milliseconds: 120)));
    expect(container.read(currentWordIndexProvider), 0);
    expect(find.textContaining('Word 1 of'), findsOneWidget);

    await tester.tap(find.byKey(const Key('player.pause')));
    await tester.pump();
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 300)));
    await tester.pump();
    expect(handler.currentIndex, 0);
    expect(handler.position, greaterThan(Duration.zero));
    expect(handler.position, lessThan(const Duration(seconds: 2)));
    await tester.runAsync(() => handler.hardStop());
    debugPrint('JRI_DOUBLE_STOP_RESUME_VALIDATED');
  });
}
