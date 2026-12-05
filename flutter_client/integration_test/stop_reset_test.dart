import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:just_read_it/services/audio_handler.dart';
import 'package:just_read_it/services/markdown_reading_preference.dart';
import 'package:just_read_it/services/text_analysis.dart';
import 'package:just_read_it/services/tts_service.dart';
import 'package:just_read_it/ui/player_screen.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  const literalMode = bool.fromEnvironment('JRI_STOP_LITERAL_MODE');
  const modeName = literalMode ? 'literal' : 'default formatted';
  testWidgets(
      'Stop twice rewinds real audio, display and subsequent Play ($modeName)',
      (tester) async {
    await tester.runAsync(() async {
      final elapsed = Stopwatch()..start();
      while ((tester.view.physicalSize.width <= 0 ||
              tester.view.physicalSize.height <= 0) &&
          elapsed.elapsed < const Duration(seconds: 10)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    });
    expect(tester.view.physicalSize.width, greaterThan(0),
        reason: 'The emulator must provide actual viewport metrics');
    expect(tester.view.physicalSize.height, greaterThan(0),
        reason: 'The emulator must provide actual viewport metrics');
    final text = List.filled(
      22,
      'A short phrase followed by a remarkably long expression.',
    ).join(' ');
    final preferenceDirectory = await tester
        .runAsync(() => Directory.systemTemp.createTemp('jri_stop_mode_'));
    expect(preferenceDirectory, isNotNull);
    final container = ProviderContainer(overrides: [
      markdownReadingPreferenceRepositoryProvider.overrideWithValue(
          MarkdownReadingPreferenceRepository(
              directory: Future.value(preferenceDirectory!))),
    ]);
    addTearDown(() async {
      container.dispose();
      if (await preferenceDirectory.exists()) {
        await preferenceDirectory.delete(recursive: true);
      }
    });
    await tester.runAsync(() async {
      final mode = container.read(markdownReadingModeProvider.notifier);
      await mode.ready;
      expect(container.read(markdownReadingModeProvider),
          MarkdownReadingMode.formatted,
          reason: 'A fresh preference must default to formatted Markdown');
      if (literalMode) await mode.setMode(MarkdownReadingMode.literal);
      expect(
          container.read(markdownReadingModeProvider),
          literalMode
              ? MarkdownReadingMode.literal
              : MarkdownReadingMode.formatted);
    });
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp(home: PlayerScreen(text: text)),
    ));
    await tester.pump(const Duration(milliseconds: 50));
    expect(tester.view.physicalSize.width, greaterThan(0));
    expect(tester.view.physicalSize.height, greaterThan(0));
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
      final document = container.read(markdownSessionProvider);
      if (literalMode) {
        expect(document, isNull);
      } else {
        expect(document, isNotNull);
        expect(document!.speech, text);
        expect(document.displayText, text);
      }
      await handler.pause();
      final offsets = container.read(wordChunkOffsetsProvider);
      final counts = container.read(wordChunkWordCountsProvider);
      final words = container.read(wordBoundariesProvider);
      final chunks = container.read(sourceTimingChunksProvider);
      expect(offsets.length, greaterThan(1));
      expect(counts[1], greaterThan(2));
      expect(chunks.length, greaterThan(1));
      final first = offsets[1];
      final end = first + counts[1];
      final seekable = [
        for (var index = first + 2; index < end; index++)
          if (sourceTimingForWord(chunks[1], words[index]) != null) index,
      ];
      expect(seekable, isNotEmpty,
          reason: 'The selected word needs an exact source timing.');
      await container.read(ttsServiceProvider).seekToWord(seekable.first);
      expect(handler.currentIndex, 1);
    });
    await tester.pump();

    await tester.tap(find.byKey(const Key('player.stop')));
    await tester.pump();
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 400)));
    await tester.pump();
    final offsets = container.read(wordChunkOffsetsProvider);
    final counts = container.read(wordChunkWordCountsProvider);
    expect(offsets.length, greaterThan(1));
    expect(counts[1], greaterThan(0));
    final firstWordOfBlock = offsets[1];
    expect(handler.currentIndex, 1,
        reason: 'First Stop should retain the current block');
    expect(handler.position, lessThan(const Duration(milliseconds: 120)));
    expect(_seekbarWord(tester), firstWordOfBlock + 1);
    await tester.pump();
    final boundary = container.read(wordBoundariesProvider)[firstWordOfBlock];
    final paragraph = tester.renderObject<RenderParagraph>(
      find.byKey(const Key('player.highlight.rich_text')),
    );
    final layer = paragraph.parent! as HighlightRenderBox;
    _expectPositionOutline(
      layer,
      TextSelection(baseOffset: boundary.start, extentOffset: boundary.end),
    );
    final box = paragraph
        .getBoxesForSelection(TextSelection(
          baseOffset: boundary.start,
          extentOffset: boundary.end,
        ))
        .first
        .toRect();
    final wordCenter = paragraph.localToGlobal(box.center);
    const viewKey = literalMode
        ? Key('player.highlight.text')
        : Key('player.markdown.text');
    expect(find.byKey(viewKey), findsOneWidget);
    expect(tester.getRect(find.byKey(viewKey)).contains(wordCenter), isTrue,
        reason: 'The stopped reading position should be visible');

    await tester.tap(find.byKey(const Key('player.pause')));
    await tester.pump();
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 200)));
    await tester.pump();
    expect(handler.currentIndex, 1,
        reason: 'Play after the first Stop should resume the current block');
    expect(layer.position, isNull, reason: 'Play clears the position outline.');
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
    final firstBoundary = container.read(wordBoundariesProvider)[offsets[0]];
    final stoppedLayer = tester
        .renderObject<RenderParagraph>(
          find.byKey(const Key('player.highlight.rich_text')),
        )
        .parent! as HighlightRenderBox;
    _expectPositionOutline(
      stoppedLayer,
      TextSelection(
          baseOffset: firstBoundary.start, extentOffset: firstBoundary.end),
    );
    expect(_seekbarWord(tester), offsets[0] + 1);

    await tester.tap(find.byKey(const Key('player.pause')));
    await tester.pump();
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 300)));
    await tester.pump();
    expect(handler.currentIndex, 0);
    expect(stoppedLayer.position, isNull,
        reason: 'Play clears the position outline.');
    expect(handler.position, greaterThan(Duration.zero));
    expect(handler.position, lessThan(const Duration(seconds: 2)));
    await tester.runAsync(() => handler.hardStop());
    debugPrint('JRI_DOUBLE_STOP_RESUME_VALIDATED mode=$modeName');
  });
}

void _expectPositionOutline(HighlightRenderBox layer, TextSelection position) {
  expect(layer.word, isNull,
      reason: 'The stopped position is not a timed spoken word.');
  expect(layer.position, position);
  expect(
    layer,
    paints
      ..something((method, args) =>
          method == #drawPath &&
          (args[1] as Paint).style == PaintingStyle.stroke &&
          (args[1] as Paint).color.toARGB32() ==
              layer.colors.primary.toARGB32()),
  );
  expect(
    layer,
    isNot(paints
      ..something((method, args) =>
          method == #drawPath &&
          (args[1] as Paint).style == PaintingStyle.fill &&
          (args[1] as Paint).color.toARGB32() ==
              layer.colors.primary.toARGB32())),
  );
}

int _seekbarWord(WidgetTester tester) =>
    tester
        .widget<Slider>(find.byKey(const Key('player.seekbar')))
        .value
        .round() +
    1;
