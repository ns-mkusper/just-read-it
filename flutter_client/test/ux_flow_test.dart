import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:just_read_it/main.dart';
import 'package:just_read_it/services/audio_handler.dart';
import 'package:just_read_it/services/document_picker.dart';
import 'package:just_read_it/services/document_repository.dart';
import 'package:just_read_it/services/model_repository.dart';
import 'package:just_read_it/services/tts_preferences_repository.dart';
import 'package:just_read_it/services/tts_service.dart';
import 'package:just_read_it/services/text_analysis.dart';
import 'package:just_read_it/ui/player_screen.dart';

void main() {
  late Directory tempDir;
  late _RecordingSpeechService speech;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('just_read_it_ux_');
    speech = _RecordingSpeechService();
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  testWidgets(
      'AI paste flow is responsive, readable, and survives restart on mobile',
      (tester) async {
    _setSurface(tester, const Size(390, 844));
    await _pumpApp(tester, tempDir, speech);

    const geminiOutput =
        'AI draft: summarize this chapter, then read it aloud with focus.';
    expect(find.byKey(const Key('markdown.reading_mode')), findsNothing);
    await tester.tap(find.byTooltip('Open navigation menu'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('markdown.reading_mode')), findsOneWidget);
    expect(find.text('Formatting'), findsOneWidget);
    Navigator.of(tester.element(find.byKey(const Key('editor.menu')))).pop();
    await tester.pumpAndSettle();

    final pasteTimer = Stopwatch()..start();
    expect(find.byKey(const Key('playback.speed')), findsNothing);
    expect(find.byKey(const Key('voice.pitch')), findsNothing);

    await tester.enterText(find.byKey(const Key('editor.text')), geminiOutput);
    await tester.pump();
    pasteTimer.stop();

    expect(pasteTimer.elapsedMilliseconds, lessThan(300));
    expect(
        tester
            .widget<ElevatedButton>(find.byKey(const Key('player.launch')))
            .enabled,
        isTrue);

    await tester.tap(find.text('Read Aloud'));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump();

    expect(speech.lastText, geminiOutput);
    expect(find.byKey(const Key('player.seekbar')), findsOneWidget);
    expect(find.byKey(const Key('playback.speed')), findsNothing);
    await _openPlaybackSettings(tester);
    expect(find.byKey(const Key('playback.speed')), findsOneWidget);
    expect(find.byKey(const Key('voice.pitch')), findsOneWidget);
    expect(find.byKey(const Key('player.highlight.rich_text')), findsOneWidget);

    await tester.pageBack();
    await tester.pump(const Duration(milliseconds: 100));
    await _pumpApp(tester, tempDir, speech);
    final restoredField = tester.widget<TextField>(
      find.byKey(const Key('editor.text')),
    );
    expect(restoredField.controller!.text, geminiOutput);
  });

  testWidgets('tapping a rendered word requests seek-by-word', (tester) async {
    _setSurface(tester, const Size(390, 844));
    await _pumpApp(tester, tempDir, speech);
    await tester.enterText(
      find.byKey(const Key('editor.text')),
      'Seek target word.',
    );
    await tester.pump();
    await tester.tap(find.text('Read Aloud'));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump();

    final richText = find.byKey(const Key('player.highlight.rich_text'));
    expect(richText, findsOneWidget);
    await tester.tapAt(tester.getTopLeft(richText) + const Offset(8, 10));
    await tester.pump();

    expect(speech.lastSeekWordIndex, 0);
  });

  testWidgets('tapping the right edge of a word seeks to that word',
      (tester) async {
    _setSurface(tester, const Size(390, 844));
    await _pumpApp(tester, tempDir, speech);
    await tester.enterText(
        find.byKey(const Key('editor.text')), 'One two three');
    await tester.pump();
    await tester.tap(find.text('Read Aloud'));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump();

    final paragraph = tester.renderObject<RenderParagraph>(
      find.byKey(const Key('player.highlight.rich_text')),
    );
    final box = paragraph
        .getBoxesForSelection(
          const TextSelection(baseOffset: 4, extentOffset: 7),
        )
        .single
        .toRect();
    await tester.tapAt(paragraph.localToGlobal(
      Offset(box.right - 0.5, box.center.dy),
    ));
    await tester.pump();
    expect(speech.lastSeekWordIndex, 1);
  });

  testWidgets('active word has a distinct readable highlight in both themes',
      (tester) async {
    _setSurface(tester, const Size(390, 844));
    for (final theme in [ThemeData.light(), ThemeData.dark()]) {
      final container = ProviderContainer(overrides: [
        ttsPreferencesRepositoryProvider.overrideWithValue(
          TtsPreferencesRepository(directory: tempDir),
        ),
        ttsServiceProvider.overrideWithValue(speech),
        audioHandlerProvider.overrideWithValue(Future.value(
          TtsAudioHandler(player: _FakeAudioPlayerController()),
        )),
      ]);
      addTearDown(container.dispose);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: theme,
          home: const RepaintBoundary(
            key: Key('test.player.capture'),
            child: PlayerScreen(text: 'Bright word. Next sentence.'),
          ),
        ),
      ));
      await tester.pump();
      final paragraph = tester.renderObject<RenderParagraph>(
        find.byKey(const Key('player.highlight.rich_text')),
      );
      final layer = paragraph.parent! as HighlightRenderBox;
      final wordBackground = layer.colors.primary;
      final sentenceBackground = layer.colors.primaryContainer;
      final textColor = layer.colors.onPrimary;
      expect(layer.word!.textInside('Bright word. Next sentence.'), 'Bright');
      expect(layer.sentence.textInside('Bright word. Next sentence.'),
          'Bright word.');
      _expectHighlightPaint(layer, paragraph);
      double contrast(Color first, Color second) {
        final a = first.computeLuminance();
        final b = second.computeLuminance();
        return a > b ? (a + .05) / (b + .05) : (b + .05) / (a + .05);
      }

      expect(contrast(wordBackground, sentenceBackground),
          greaterThanOrEqualTo(3));
      expect(contrast(textColor, wordBackground), greaterThanOrEqualTo(4.5));
      final capture = tester.renderObject<RenderRepaintBoundary>(
        find.byKey(const Key('test.player.capture')),
      );
      final image = await tester.runAsync(() => capture.toImage(pixelRatio: 1));
      final data = await tester.runAsync(
          () => image!.toByteData(format: ui.ImageByteFormat.rawRgba));
      expect(data, isNotNull);
      int countColor(TextSelection selection, Color color) {
        var count = 0;
        for (final box in paragraph.getBoxesForSelection(selection)) {
          final topLeft = capture.globalToLocal(paragraph.localToGlobal(
            box.toRect().topLeft,
          ));
          final bottomRight = capture.globalToLocal(paragraph.localToGlobal(
            box.toRect().bottomRight,
          ));
          for (var y = topLeft.dy.ceil(); y < bottomRight.dy.floor(); y++) {
            for (var x = topLeft.dx.ceil(); x < bottomRight.dx.floor(); x++) {
              final i = (y * image!.width + x) * 4;
              final argb = (data!.getUint8(i + 3) << 24) |
                  (data.getUint8(i) << 16) |
                  (data.getUint8(i + 1) << 8) |
                  data.getUint8(i + 2);
              if (argb == color.toARGB32()) count++;
            }
          }
        }
        return count;
      }

      const sentenceWord = TextSelection(baseOffset: 7, extentOffset: 11);
      const sentenceSpace = TextSelection(baseOffset: 6, extentOffset: 7);
      // The test Ahem font fills each glyph box, so the word's background is
      // verified by the paint recording above, rather than by glyph pixels.
      expect(countColor(layer.word!, textColor), greaterThan(0));
      expect(countColor(sentenceSpace, sentenceBackground), greaterThan(0));
      expect(countColor(sentenceWord, layer.colors.onPrimaryContainer),
          greaterThan(0));
      image!.dispose();
    }
  });

  testWidgets(
      'playback follows off-screen words without scrolling visible words',
      (tester) async {
    _setSurface(tester, const Size(390, 844));
    final text =
        List.generate(60, (i) => 'Sentence $i has several readable words.')
            .join(' ');
    final boundaries = computeWordBoundaries(text);
    final container = ProviderContainer(overrides: [
      ttsPreferencesRepositoryProvider.overrideWithValue(
        TtsPreferencesRepository(directory: tempDir),
      ),
      ttsServiceProvider.overrideWithValue(speech),
      audioHandlerProvider.overrideWithValue(Future.value(
        TtsAudioHandler(player: _FakeAudioPlayerController()),
      )),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        home: RepaintBoundary(
          key: const Key('test.follow.capture'),
          child: PlayerScreen(text: text),
        ),
      ),
    ));
    await tester.pump();
    final area = find.byKey(const Key('player.highlight.text'));
    final scrolling =
        find.descendant(of: area, matching: find.byType(SingleChildScrollView));
    final controller =
        tester.widget<SingleChildScrollView>(scrolling).controller!;
    expect(controller.offset, 0);
    container.read(currentWordIndexProvider.notifier).state = 1;
    await tester.pump();
    await tester.pump();
    expect(controller.offset, 0,
        reason: 'Already-visible words should not move the text.');

    Future<void> checkWordVisible(int index) async {
      container.read(currentWordIndexProvider.notifier).state = index;
      await tester.pump();
      await tester.pump();
      final paragraph = tester.renderObject<RenderParagraph>(
        find.byKey(const Key('player.highlight.rich_text')),
      );
      final word = boundaries[index];
      final box = paragraph
          .getBoxesForSelection(
            TextSelection(baseOffset: word.start, extentOffset: word.end),
          )
          .first
          .toRect();
      final center = paragraph.localToGlobal(box.center);
      expect(tester.getRect(area).contains(center), isTrue,
          reason: 'The current word should be visible after playback moves.');
    }

    await checkWordVisible(boundaries.length - 1);
    expect(controller.offset, greaterThan(0));
    final paragraph = tester.renderObject<RenderParagraph>(
      find.byKey(const Key('player.highlight.rich_text')),
    );
    final layer = paragraph.parent! as HighlightRenderBox;
    final box = paragraph.getBoxesForSelection(layer.word!).first.toRect();
    final capture = tester.renderObject<RenderRepaintBoundary>(
      find.byKey(const Key('test.follow.capture')),
    );
    final point = capture.globalToLocal(paragraph.localToGlobal(box.center));
    final image = await tester.runAsync(() => capture.toImage(pixelRatio: 1));
    final data = await tester
        .runAsync(() => image!.toByteData(format: ui.ImageByteFormat.rawRgba));
    final offset = (point.dy.floor() * image!.width + point.dx.floor()) * 4;
    final pixel = (data!.getUint8(offset + 3) << 24) |
        (data.getUint8(offset) << 16) |
        (data.getUint8(offset + 1) << 8) |
        data.getUint8(offset + 2);
    expect(pixel, layer.colors.onPrimary.toARGB32());
    image.dispose();
    await checkWordVisible(0);
    expect(controller.offset, lessThan(10));
  });

  testWidgets('onset-only sentence anchors follow without word highlights',
      (tester) async {
    _setSurface(tester, const Size(390, 844));
    final text =
        List.generate(80, (i) => 'Sentence $i has several words.').join(' ');
    final boundaries = computeWordBoundaries(text);
    final container = ProviderContainer(overrides: [
      ttsServiceProvider.overrideWithValue(speech),
      audioHandlerProvider.overrideWithValue(Future.value(
        TtsAudioHandler(player: _FakeAudioPlayerController()),
      )),
    ]);
    addTearDown(container.dispose);
    container.read(wordBoundariesProvider.notifier).state = boundaries;
    container.read(sourceHighlightManagedProvider.notifier).state = true;
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp(home: PlayerScreen(text: text)),
    ));
    await tester.pump();
    final area = find.byKey(const Key('player.highlight.text'));
    final scrolling =
        find.descendant(of: area, matching: find.byType(SingleChildScrollView));
    final controller =
        tester.widget<SingleChildScrollView>(scrolling).controller!;
    final paragraph = tester.renderObject<RenderParagraph>(
        find.byKey(const Key('player.highlight.rich_text')));
    final layer = paragraph.parent! as HighlightRenderBox;
    expect(controller.offset, 0);
    container.read(currentWordIndexProvider.notifier).state = 1;
    await tester.pump();
    await tester.pump();
    expect(controller.offset, 0, reason: 'A visible anchor does not scroll');

    Future<void> moveTo(int index) async {
      container.read(currentWordIndexProvider.notifier).state = index;
      await tester.pump();
      await tester.pump();
      final boundary = boundaries[index];
      final box = paragraph
          .getBoxesForSelection(TextSelection(
              baseOffset: boundary.start, extentOffset: boundary.end))
          .first
          .toRect();
      expect(tester.getRect(area).contains(paragraph.localToGlobal(box.center)),
          isTrue,
          reason: 'The onset-only sentence anchor should be visible');
      expect(layer.word, isNull);
      expect(layer.position, isNull);
      expect(container.read(currentSourceHighlightProvider), isNull);
      expect(find.byKey(const Key('player.current_word')), findsNothing);
    }

    await moveTo(boundaries.length - 1);
    expect(controller.offset, greaterThan(0));
    await moveTo(0);
    expect(controller.offset, lessThan(10));

    await tester.pumpWidget(const SizedBox.shrink());
    container.read(currentWordIndexProvider.notifier).state =
        boundaries.length - 1;
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp(home: PlayerScreen(text: text)),
    ));
    await tester.pump();
    final restored = tester.renderObject<RenderParagraph>(
        find.byKey(const Key('player.highlight.rich_text')));
    final last = boundaries.last;
    final box = restored
        .getBoxesForSelection(
            TextSelection(baseOffset: last.start, extentOffset: last.end))
        .first
        .toRect();
    expect(tester.getRect(area).contains(restored.localToGlobal(box.center)),
        isTrue,
        reason: 'An onset-only anchor is followed on first build');
    final restoredLayer = restored.parent! as HighlightRenderBox;
    expect(restoredLayer.word, isNull);
    expect(restoredLayer.position, isNull);
  });

  testWidgets('managed exact ranges support null, grouped UTF-16 and follow',
      (tester) async {
    _setSurface(tester, const Size(260, 844));
    final prefix = List.generate(45, (i) => 'Earlier sentence $i.').join(' ');
    const group = '😀 Alpha remarkable bright café beta delta';
    final text = '$prefix $group. End.';
    final boundaries = computeWordBoundaries(text);
    final groupStart = text.indexOf(group);
    final groupEnd = groupStart + group.length;
    final anchor = boundaries.indexWhere(
        (boundary) => text.substring(boundary.start, boundary.end) == 'Alpha');
    final container = ProviderContainer(overrides: [
      ttsServiceProvider.overrideWithValue(speech),
      audioHandlerProvider.overrideWithValue(Future.value(
        TtsAudioHandler(player: _FakeAudioPlayerController()),
      )),
    ]);
    addTearDown(container.dispose);
    container.read(currentWordIndexProvider.notifier).state = anchor;
    container.read(sourceHighlightManagedProvider.notifier).state = true;
    container.read(currentSourceHighlightProvider.notifier).state = null;
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp(home: PlayerScreen(text: text)),
    ));
    await tester.pump();
    final finder = find.byKey(const Key('player.highlight.rich_text'));
    final paragraph = tester.renderObject<RenderParagraph>(finder);
    final layer = paragraph.parent! as HighlightRenderBox;
    final originalSpan = tester.widget<RichText>(finder).text;
    expect(layer.word, isNull);
    expect(layer.sentence.textInside(text), '$group.');
    expect(find.byKey(const Key('player.current_word')), findsNothing);
    expect(
        layer,
        isNot(paints
          ..something((method, args) =>
              method == #drawPath &&
              (args[1] as Paint).color.toARGB32() ==
                  layer.colors.primary.toARGB32())));

    container.read(currentSourceHighlightProvider.notifier).state =
        TextRange(start: groupStart, end: groupEnd);
    await tester.pump();
    await tester.pump();
    expect(tester.widget<RichText>(finder).text, same(originalSpan));
    expect(layer.word!.textInside(text), group);
    expect(layer.sentence.textInside(text), '$group.');
    final boxes = paragraph.getBoxesForSelection(layer.word!);
    expect(boxes.map((box) => box.top).toSet().length, greaterThan(1));
    _expectHighlightPaint(layer, paragraph);
    final area = tester.getRect(find.byKey(const Key('player.highlight.text')));
    expect(area.contains(paragraph.localToGlobal(boxes.first.toRect().center)),
        isTrue,
        reason: 'Follow the start of a multi-line group.');

    container.read(currentSourceHighlightProvider.notifier).state = null;
    await tester.pump();
    expect(layer.word, isNull);
    expect(layer.sentence.textInside(text), '$group.');
    expect(find.byKey(const Key('player.current_word')), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    container.read(currentSourceHighlightProvider.notifier).state =
        TextRange(start: groupStart, end: groupEnd);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp(home: PlayerScreen(text: text)),
    ));
    await tester.pump();
    final restoredParagraph = tester.renderObject<RenderParagraph>(finder);
    final restoredLayer = restoredParagraph.parent! as HighlightRenderBox;
    final restoredBox = restoredParagraph
        .getBoxesForSelection(restoredLayer.word!)
        .first
        .toRect();
    expect(
      tester
          .getRect(find.byKey(const Key('player.highlight.text')))
          .contains(restoredParagraph.localToGlobal(restoredBox.center)),
      isTrue,
      reason: 'A range present at first build should also be revealed.',
    );
  });

  for (final textScale in [1.0, 1.5]) {
    testWidgets(
        'source transitions keep paragraph layout stable at $textScale×',
        (tester) async {
      _setSurface(tester, const Size(390, 844));
      const group = 'Alpha beta gamma delta epsilon zeta eta theta iota\n'
          'kappa lambda mu nu xi omicron pi rho sigma tau';
      final text = '$group. ${List.filled(1000, 'Further text.').join(' ')}';
      final boundaries = computeWordBoundaries(text);
      final lastRange = TextRange(
        start: boundaries.last.start,
        end: boundaries.last.end,
      );
      final container = ProviderContainer(overrides: [
        ttsServiceProvider.overrideWithValue(speech),
        ttsPreferencesRepositoryProvider.overrideWithValue(
          TtsPreferencesRepository(directory: tempDir),
        ),
        audioHandlerProvider.overrideWithValue(Future.value(
          TtsAudioHandler(player: _FakeAudioPlayerController()),
        )),
      ]);
      addTearDown(container.dispose);
      container.read(sourceHighlightManagedProvider.notifier).state = true;
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: TextScaler.linear(textScale),
            ),
            child: child!,
          ),
          home: PlayerScreen(text: text),
        ),
      ));
      await tester.pump();
      final paragraphFinder =
          find.byKey(const Key('player.highlight.rich_text'));
      final viewportFinder = find.byKey(const Key('player.highlight.text'));
      final detailFinder = find.byKey(const Key('player.detail.line'));
      final paragraph = tester.renderObject<RenderParagraph>(paragraphFinder);
      final span = tester.widget<RichText>(paragraphFinder).text;
      final viewportRect = tester.getRect(viewportFinder);
      final detailRect = tester.getRect(detailFinder);
      final constraints = paragraph.constraints;
      final paragraphSize = paragraph.size;
      final logs = <String>[];
      final oldDebugPrint = debugPrint;
      final oldPrintLayouts = debugPrintLayouts;
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message != null) logs.add(message);
      };
      debugPrintLayouts = true;
      try {
        for (final range in <TextRange?>[
          const TextRange(start: 0, end: 5),
          const TextRange(start: 0, end: group.length),
          lastRange,
          null,
        ]) {
          if (range == lastRange) {
            container.read(currentWordIndexProvider.notifier).state =
                boundaries.last.index;
          }
          container.read(currentSourceHighlightProvider.notifier).state = range;
          await tester.pump();
          await tester.pump();
          expect(tester.getRect(viewportFinder), viewportRect);
          expect(tester.getRect(detailFinder), detailRect);
          expect(tester.renderObject<RenderParagraph>(paragraphFinder),
              same(paragraph));
          expect(tester.widget<RichText>(paragraphFinder).text, same(span));
          expect(paragraph.constraints, constraints);
          expect(paragraph.size, paragraphSize);
          if (range == null) {
            expect(find.byKey(const Key('player.current_word')), findsNothing);
            expect(find.byKey(const Key('player.source_timing_unavailable')),
                findsOneWidget);
          } else {
            final reading = tester.widget<Text>(
              find.byKey(const Key('player.current_word')),
            );
            expect(reading.data,
                'Reading: ${text.substring(range.start, range.end)}');
            expect(reading.maxLines, 1);
            expect(reading.overflow, TextOverflow.ellipsis);
          }
        }
        final id = paragraph.toStringShort();
        expect(
            logs.where(
                (line) => line.contains('Laying out') && line.contains(id)),
            isEmpty,
            reason: 'Source transitions must not relayout the document.');
        tester.view.physicalSize = const Size(400, 844);
        await tester.pump();
        expect(
            logs.where(
                (line) => line.contains('Laying out') && line.contains(id)),
            isNotEmpty,
            reason: 'The layout instrumentation must detect a resize.');
      } finally {
        debugPrint = oldDebugPrint;
        debugPrintLayouts = oldPrintLayouts;
      }
    });
  }

  testWidgets('managed source range renders even without token boundaries',
      (tester) async {
    const text = '中文文字。';
    expect(computeWordBoundaries(text), isEmpty);
    final container = ProviderContainer(overrides: [
      ttsServiceProvider.overrideWithValue(speech),
      audioHandlerProvider.overrideWithValue(Future.value(
        TtsAudioHandler(player: _FakeAudioPlayerController()),
      )),
    ]);
    addTearDown(container.dispose);
    container.read(sourceHighlightManagedProvider.notifier).state = true;
    container.read(currentSourceHighlightProvider.notifier).state =
        const TextRange(start: 0, end: 2);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: PlayerScreen(text: text)),
    ));
    await tester.pump();
    final paragraph = tester.renderObject<RenderParagraph>(
      find.byKey(const Key('player.highlight.rich_text')),
    );
    final layer = paragraph.parent! as HighlightRenderBox;
    expect(layer.word!.textInside(text), '中文');
    expect(layer.sentence.textInside(text), text);
    _expectHighlightPaint(layer, paragraph);
  });

  testWidgets('playback follows a word within one very long sentence',
      (tester) async {
    _setSurface(tester, const Size(390, 844));
    final text = '${List.generate(300, (i) => 'word$i').join(' ')}.';
    final boundaries = computeWordBoundaries(text);
    final container = ProviderContainer(overrides: [
      ttsServiceProvider.overrideWithValue(speech),
      audioHandlerProvider.overrideWithValue(Future.value(
        TtsAudioHandler(player: _FakeAudioPlayerController()),
      )),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp(home: PlayerScreen(text: text)),
    ));
    await tester.pump();
    container.read(currentWordIndexProvider.notifier).state = 280;
    await tester.pump();
    await tester.pump();
    final paragraph = tester.renderObject<RenderParagraph>(
      find.byKey(const Key('player.highlight.rich_text')),
    );
    final word = boundaries[280];
    final box = paragraph
        .getBoxesForSelection(
          TextSelection(baseOffset: word.start, extentOffset: word.end),
        )
        .first
        .toRect();
    expect(
      tester
          .getRect(find.byKey(const Key('player.highlight.text')))
          .contains(paragraph.localToGlobal(box.center)),
      isTrue,
    );
  });

  testWidgets('word updates preserve paragraph layout and UTF-16 tap mapping',
      (tester) async {
    _setSurface(tester, const Size(390, 844));
    const text = '😀 Alpha café! Then zebra.';
    final boundaries = computeWordBoundaries(text);
    final container = ProviderContainer(overrides: [
      ttsServiceProvider.overrideWithValue(speech),
      audioHandlerProvider.overrideWithValue(Future.value(
        TtsAudioHandler(player: _FakeAudioPlayerController()),
      )),
    ]);
    addTearDown(container.dispose);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: PlayerScreen(text: text)),
    ));
    await tester.pump();

    final finder = find.byKey(const Key('player.highlight.rich_text'));
    final paragraph = tester.renderObject<RenderParagraph>(finder);
    final initialSpan = tester.widget<RichText>(finder).text;
    expect(initialSpan.toPlainText(), text);
    expect(tester.getSemantics(finder).label, text);
    final targetIndex = boundaries.indexWhere(
        (boundary) => text.substring(boundary.start, boundary.end) == 'café');
    final target = boundaries[targetIndex];
    final selection =
        TextSelection(baseOffset: target.start, extentOffset: target.end);
    final before = paragraph
        .getBoxesForSelection(selection)
        .map((box) => box.toRect())
        .toList();
    container.read(currentWordIndexProvider.notifier).state = targetIndex;
    await tester.pump();
    expect(tester.renderObject<RenderParagraph>(finder), same(paragraph));
    expect(tester.widget<RichText>(finder).text, same(initialSpan));
    expect(
        paragraph
            .getBoxesForSelection(selection)
            .map((box) => box.toRect())
            .toList(),
        before);
    final layer = paragraph.parent! as HighlightRenderBox;
    expect(layer.word!.textInside(text), 'café');
    _expectHighlightPaint(layer, paragraph);
    await tester.tapAt(paragraph.localToGlobal(
      Offset(before.last.right - 0.5, before.last.center.dy),
    ));
    await tester.pump();
    expect(speech.lastSeekWordIndex, targetIndex);
    expect(tester.getSemantics(finder).label, text);
    semantics.dispose();
  });

  testWidgets('sentence background follows active word across wrapped text',
      (tester) async {
    _setSurface(tester, const Size(260, 844));
    const text = '  First sentence!  "Second sentence, with several lengthy '
        'words that should wrap\nwith wrapped words?"  Last one.';
    final boundaries = computeWordBoundaries(text);
    final container = ProviderContainer(overrides: [
      ttsServiceProvider.overrideWithValue(speech),
      audioHandlerProvider.overrideWithValue(Future.value(
        TtsAudioHandler(player: _FakeAudioPlayerController()),
      )),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: PlayerScreen(text: text)),
    ));
    await tester.pump();

    void expectHighlight(String sentence, String word) {
      final richText = tester.widget<RichText>(
        find.byKey(const Key('player.highlight.rich_text')),
      );
      expect(richText.text.toPlainText(), text);
      final paragraph = tester.renderObject<RenderParagraph>(
        find.byKey(const Key('player.highlight.rich_text')),
      );
      final layer = paragraph.parent! as HighlightRenderBox;
      expect(layer.sentence.textInside(text), sentence);
      expect(layer.word!.textInside(text), word);
      _expectHighlightPaint(layer, paragraph);
    }

    expectHighlight('First sentence!', 'First');
    final wrappedIndex = boundaries.indexWhere(
      (boundary) => text.substring(boundary.start, boundary.end) == 'wrapped',
    );
    container.read(currentWordIndexProvider.notifier).state = wrappedIndex;
    await tester.pump();
    expectHighlight(
      '"Second sentence, with several lengthy words that should wrap\n'
          'with wrapped words?"',
      'wrapped',
    );

    final paragraph = tester.renderObject<RenderParagraph>(
      find.byKey(const Key('player.highlight.rich_text')),
    );
    final beforeNewline = paragraph.getBoxesForSelection(TextSelection(
      baseOffset: text.indexOf('Second'),
      extentOffset: text.indexOf('\n'),
    ));
    expect(beforeNewline.map((box) => box.top).toSet().length, greaterThan(1),
        reason: 'Text should wrap.');
    final wrapped = boundaries[wrappedIndex];
    final box = paragraph
        .getBoxesForSelection(TextSelection(
          baseOffset: wrapped.start,
          extentOffset: wrapped.end,
        ))
        .last
        .toRect();
    await tester.tapAt(paragraph.localToGlobal(
      Offset(box.right - 0.5, box.center.dy),
    ));
    await tester.pump();
    expect(speech.lastSeekWordIndex, wrappedIndex);

    container.read(currentWordIndexProvider.notifier).state =
        boundaries.length - 1;
    await tester.pump();
    expectHighlight('Last one.', 'one');
  });

  testWidgets('non-Flite voices show an approximate word timing note',
      (tester) async {
    _setSurface(tester, const Size(390, 844));
    await _pumpApp(tester, tempDir, speech);
    await tester.enterText(
        find.byKey(const Key('editor.text')), 'Hello world.');
    await tester.pump();
    await tester.tap(find.text('Read Aloud'));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump();

    final note = find.byKey(const Key('player.approximate_timing'));
    expect(note, findsNothing);
    final container =
        ProviderScope.containerOf(tester.element(find.byType(TtsApp)));
    for (final backend in [
      TtsEngineBackend.androidSystem,
      TtsEngineBackend.piper
    ]) {
      container.read(ttsConfigProvider.notifier).selectVoice(VoiceSelection(
            id: backend.name,
            displayName: backend.name,
            backend: backend,
          ));
      await tester.pump();
      expect(note, findsOneWidget);
      expect(find.text('Word timing is approximate.'), findsOneWidget);
    }
    container.read(ttsConfigProvider.notifier).selectVoice(const VoiceSelection(
          id: 'flite-classic',
          displayName: 'Motorola Male (Flite)',
          backend: TtsEngineBackend.fliteClassic,
        ));
    await tester.pump();
    expect(note, findsNothing);
    container.read(wordTimingApproximateProvider.notifier).state = true;
    await tester.pump();
    expect(note, findsOneWidget);

    final unavailable =
        find.byKey(const Key('player.source_timing_unavailable'));
    for (final backend in [
      TtsEngineBackend.fliteClassic,
      TtsEngineBackend.androidSystem,
    ]) {
      container.read(ttsConfigProvider.notifier).selectVoice(VoiceSelection(
            id: backend.name,
            displayName: backend.name,
            backend: backend,
          ));
      container.read(sourceHighlightManagedProvider.notifier).state = true;
      container.read(currentSourceHighlightProvider.notifier).state = null;
      await tester.pump();
      expect(note, findsNothing);
      expect(unavailable, findsOneWidget);
      expect(find.text('No timed word currently available.'), findsOneWidget);
      container.read(currentSourceHighlightProvider.notifier).state =
          const TextRange(start: 0, end: 5);
      await tester.pump();
      expect(note, findsNothing);
      expect(unavailable, findsNothing);
    }
    container.read(sourceHighlightManagedProvider.notifier).state = false;
    await tester.pump();
    expect(note, findsOneWidget,
        reason: 'Only unmanaged fallback timing retains the approximate note.');
    expect(unavailable, findsNothing);
  });

  testWidgets('uses Motorola Male (Flite) as the default voice label',
      (tester) async {
    await _pumpApp(tester, tempDir, speech);
    expect(find.text('Motorola Male (Flite)'), findsOneWidget);
    await tester.enterText(
        find.byKey(const Key('editor.text')), 'Voice check text.');
    await tester.pump();

    await tester.tap(find.text('Read Aloud'));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump();

    expect(speech.lastText, 'Voice check text.');
    expect(find.byKey(const Key('player.seekbar')), findsOneWidget);
  });

  testWidgets('pause button shows play after it is pressed', (tester) async {
    await _pumpApp(
      tester,
      tempDir,
      speech,
      audioHandler: TtsAudioHandler(player: _FakeAudioPlayerController()),
    );
    await tester.enterText(
      find.byKey(const Key('editor.text')),
      'Pause button label check.',
    );
    await tester.pump();
    await tester.tap(find.text('Read Aloud'));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump();

    expect(find.text('Pause'), findsOneWidget);

    await tester.tap(find.byKey(const Key('player.pause')));
    await tester.pump();

    expect(find.text('Play'), findsOneWidget);
    expect(find.text('Pause'), findsNothing);
  });

  testWidgets('stop button changes primary playback control back to play',
      (tester) async {
    await _pumpApp(
      tester,
      tempDir,
      speech,
      audioHandler: TtsAudioHandler(player: _FakeAudioPlayerController()),
    );
    await tester.enterText(
      find.byKey(const Key('editor.text')),
      'Stop button label check.',
    );
    await tester.pump();
    await tester.tap(find.text('Read Aloud'));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump();

    expect(find.text('Pause'), findsOneWidget);

    await tester.tap(find.byKey(const Key('player.stop')));
    await tester.pump();

    expect(find.text('Play'), findsOneWidget);
    expect(find.text('Pause'), findsNothing);
    expect(find.text('Stopped'), findsOneWidget);
  });

  testWidgets('stop button updates to play before native pause completes',
      (tester) async {
    final pauseCompleter = Completer<void>();
    await _pumpApp(
      tester,
      tempDir,
      speech,
      audioHandler: TtsAudioHandler(
        player: _FakeAudioPlayerController(pauseCompleter: pauseCompleter),
      ),
    );
    await tester.enterText(
      find.byKey(const Key('editor.text')),
      'Fast stop label check.',
    );
    await tester.pump();
    await tester.tap(find.text('Read Aloud'));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump();

    expect(find.text('Pause'), findsOneWidget);

    await tester.tap(find.byKey(const Key('player.stop')));
    await tester.pump();

    expect(find.text('Play'), findsOneWidget);
    expect(find.text('Stopped'), findsOneWidget);
    expect(pauseCompleter.isCompleted, isFalse);

    pauseCompleter.complete();
    await tester.pump();
  });

  testWidgets('consecutive Stops rewind the current block then the document',
      (tester) async {
    _setSurface(tester, const Size(390, 844));
    const text = 'First second third fourth.';
    final blocker = Completer<void>();
    final player = _FakeAudioPlayerController(pauseCompleter: blocker);
    final handler = TtsAudioHandler(player: player);
    final first = File('${tempDir.path}/first.wav')..writeAsBytesSync([0]);
    final second = File('${tempDir.path}/second.wav')..writeAsBytesSync([0]);
    await handler.playFileQueue(first,
        duration: const Duration(seconds: 4),
        totalDuration: const Duration(seconds: 8));
    await handler.appendFileToQueue(second);
    player.currentIndexValue = 1;
    player.positionValue = const Duration(seconds: 2);
    player.seekIndexes.clear();
    final container = ProviderContainer(overrides: [
      ttsServiceProvider.overrideWithValue(speech),
      ttsPreferencesRepositoryProvider.overrideWithValue(
        TtsPreferencesRepository(directory: tempDir),
      ),
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    addTearDown(container.dispose);
    container.read(wordBoundariesProvider.notifier).state =
        computeWordBoundaries(text);
    container.read(wordCuesProvider.notifier).state = const [];
    container.read(wordChunkOffsetsProvider.notifier).state = [0, 2];
    container.read(wordChunkWordCountsProvider.notifier).state = [2, 2];
    container.read(currentWordIndexProvider.notifier).state = 3;
    final stopBoundaries = computeWordBoundaries(text);
    TextRange wordRange(int index) => TextRange(
        start: stopBoundaries[index].start, end: stopBoundaries[index].end);
    container.read(sourceHighlightManagedProvider.notifier).state = true;
    container.read(currentSourceHighlightProvider.notifier).state =
        wordRange(3);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: PlayerScreen(text: text)),
    ));
    await tester.pump();
    final initialViewport =
        tester.getRect(find.byKey(const Key('player.highlight.text')));
    final initialDetail =
        tester.getRect(find.byKey(const Key('player.detail.line')));

    await tester.tap(find.byKey(const Key('player.stop')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('player.stop')));
    await tester.pump();
    expect(container.read(currentWordIndexProvider), 3,
        reason: 'Do not claim a rewind before the player has moved');
    expect(container.read(currentSourceHighlightProvider), wordRange(3));
    expect(find.text('Play'), findsOneWidget);
    container.read(currentSourceHighlightProvider.notifier).state = null;
    await tester.pump();
    blocker.complete();
    await tester.pump();
    await tester.pump();
    expect(player.seekIndexes, [1, 0]);
    expect(player.currentIndexValue, 0);
    expect(container.read(currentWordIndexProvider), 3);
    expect(container.read(currentSourceHighlightProvider), isNull);
    expect(_seekbarAt(word: 1, total: 4), findsOneWidget);
    expect(find.text('Position: First'), findsOneWidget);
    final paragraph = tester.renderObject<RenderParagraph>(
      find.byKey(const Key('player.highlight.rich_text')),
    );
    final layer = paragraph.parent! as HighlightRenderBox;
    _expectStoppedPositionPaint(layer, paragraph, text, 'First');

    // Late source updates must remain source data, not replace the Stop marker.
    container.read(currentSourceHighlightProvider.notifier).state =
        wordRange(2);
    container.read(currentWordIndexProvider.notifier).state = 2;
    await tester.pump();
    expect(container.read(currentSourceHighlightProvider), wordRange(2));
    _expectStoppedPositionPaint(layer, paragraph, text, 'First');
    container.read(currentSourceHighlightProvider.notifier).state = null;
    await tester.pump();
    expect(container.read(currentSourceHighlightProvider), isNull);
    _expectStoppedPositionPaint(layer, paragraph, text, 'First');
    expect(_seekbarAt(word: 1, total: 4), findsOneWidget);
    expect(tester.getRect(find.byKey(const Key('player.highlight.text'))),
        initialViewport);
    expect(tester.getRect(find.byKey(const Key('player.detail.line'))),
        initialDetail);
    container.read(currentSourceHighlightProvider.notifier).state =
        wordRange(3);
    container.read(currentWordIndexProvider.notifier).state = 3;
    await tester.pump();
    expect(container.read(currentSourceHighlightProvider), wordRange(3));
    _expectStoppedPositionPaint(layer, paragraph, text, 'First');

    await tester.tap(find.byKey(const Key('player.pause')));
    await tester.pump();
    expect(player.currentIndexValue, 0);
    expect(player.playingValue, isTrue);
    expect(layer.position, isNull);
    expect(layer.word!.textInside(text), 'fourth');
    expect(find.text('Position: First'), findsNothing);

    player.currentIndexValue = 1;
    await tester.tap(find.byKey(const Key('player.stop')));
    await tester.pump();
    await tester.pump();
    expect(player.seekIndexes.last, 1,
        reason: 'Play resets the consecutive-Stop sequence');
    expect(container.read(currentSourceHighlightProvider), wordRange(3));
    _expectStoppedPositionPaint(layer, paragraph, text, 'third');
    expect(find.text('Position: third'), findsOneWidget);
    container.read(currentSourceHighlightProvider.notifier).state = null;
    await tester.pump();
    _expectStoppedPositionPaint(layer, paragraph, text, 'third');
    final lastWord = computeWordBoundaries(text).last;
    final wordBox = paragraph
        .getBoxesForSelection(TextSelection(
          baseOffset: lastWord.start,
          extentOffset: lastWord.end,
        ))
        .first
        .toRect();
    await tester.tapAt(paragraph.localToGlobal(wordBox.center));
    await tester.pump();
    await tester.pump();
    expect(speech.lastSeekWordIndex, 3);
    expect(container.read(currentSourceHighlightProvider), isNull);
    expect(layer.word, isNull);
    expect(layer.position, isNull,
        reason: 'Seeking clears the Stop indicator.');
    await tester.tap(find.byKey(const Key('player.stop')));
    await tester.pump();
    await tester.pump();
    expect(player.seekIndexes.last, 1,
        reason: 'Tapping a word resets the consecutive-Stop sequence');

    player.currentIndexValue = 1;
    player.positionValue = const Duration(seconds: 2);
    player.ignoreSeek = true;
    container.read(currentWordIndexProvider.notifier).state = 3;
    container.read(currentSourceHighlightProvider.notifier).state =
        wordRange(3);
    await tester.pump();
    await tester.tap(find.byKey(const Key('player.stop')));
    await tester.pump();
    await tester.pump();
    expect(container.read(currentWordIndexProvider), 3,
        reason: 'An ignored native rewind must not show word 1');
    expect(container.read(currentSourceHighlightProvider), wordRange(3));
    expect(find.textContaining('Playback stop failed:'), findsOneWidget);
    expect(find.text('Paused'), findsOneWidget);

    player.ignoreSeek = false;
    container.read(wordChunkOffsetsProvider.notifier).state = const [];
    await tester.tap(find.byKey(const Key('player.stop')));
    await tester.pump();
    await tester.pump();
    expect(container.read(currentWordIndexProvider), 3,
        reason: 'An unknown block start must not invent an anchor.');
    expect(container.read(currentSourceHighlightProvider), wordRange(3));
    expect(layer.position, isNull);
    expect(layer.word!.textInside(text), 'fourth');
  });

  testWidgets(
      'missing source timing uses a distinct Stop outline in both themes',
      (tester) async {
    _setSurface(tester, const Size(390, 844));
    const text = 'First second third.';
    for (final theme in [ThemeData.light(), ThemeData.dark()]) {
      final container = ProviderContainer(overrides: [
        ttsServiceProvider.overrideWithValue(speech),
        ttsPreferencesRepositoryProvider.overrideWithValue(
          TtsPreferencesRepository(directory: tempDir),
        ),
        audioHandlerProvider.overrideWithValue(Future.value(
          TtsAudioHandler(player: _FakeAudioPlayerController()),
        )),
      ]);
      addTearDown(container.dispose);
      container.read(wordBoundariesProvider.notifier).state =
          computeWordBoundaries(text);
      container.read(wordChunkOffsetsProvider.notifier).state = [0];
      container.read(wordChunkWordCountsProvider.notifier).state = [3];
      container.read(sourceHighlightManagedProvider.notifier).state = true;
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: theme,
          home: const RepaintBoundary(
            key: Key('test.stop.capture'),
            child: PlayerScreen(text: text),
          ),
        ),
      ));
      await tester.pump();
      expect(container.read(currentSourceHighlightProvider), isNull);
      await tester.tap(find.byKey(const Key('player.stop')));
      await tester.pump();
      await tester.pump();
      final paragraph = tester.renderObject<RenderParagraph>(
        find.byKey(const Key('player.highlight.rich_text')),
      );
      final layer = paragraph.parent! as HighlightRenderBox;
      expect(container.read(currentSourceHighlightProvider), isNull);
      expect(find.text('Position: First'), findsOneWidget);
      _expectStoppedPositionPaint(layer, paragraph, text, 'First');
      final a = layer.colors.primary.computeLuminance();
      final b = layer.colors.primaryContainer.computeLuminance();
      final contrast = a > b ? (a + .05) / (b + .05) : (b + .05) / (a + .05);
      expect(contrast, greaterThanOrEqualTo(3));
      final capture = tester.renderObject<RenderRepaintBoundary>(
        find.byKey(const Key('test.stop.capture')),
      );
      final image = await tester.runAsync(() => capture.toImage(pixelRatio: 1));
      final data = await tester.runAsync(
          () => image!.toByteData(format: ui.ImageByteFormat.rawRgba));
      final box =
          paragraph.getBoxesForSelection(layer.position!).first.toRect();
      final topLeft =
          capture.globalToLocal(paragraph.localToGlobal(box.topLeft));
      final bottomRight =
          capture.globalToLocal(paragraph.localToGlobal(box.bottomRight));
      var outlinePixels = 0;
      var textPixels = 0;
      for (var y = topLeft.dy.floor() - 1; y <= bottomRight.dy.ceil(); y++) {
        for (var x = topLeft.dx.floor() - 1; x <= bottomRight.dx.ceil(); x++) {
          final offset = (y * image!.width + x) * 4;
          final color = (data!.getUint8(offset + 3) << 24) |
              (data.getUint8(offset) << 16) |
              (data.getUint8(offset + 1) << 8) |
              data.getUint8(offset + 2);
          if (color == layer.colors.primary.toARGB32()) outlinePixels++;
          if (color == layer.colors.onPrimaryContainer.toARGB32()) textPixels++;
        }
      }
      expect(outlinePixels, greaterThan(0),
          reason: 'The outline must be visible.');
      expect(textPixels, greaterThan(0),
          reason: 'Sentence text must remain readable.');
      image!.dispose();
    }
  });

  testWidgets('Stop outlines follow distant block starts in both directions',
      (tester) async {
    _setSurface(tester, const Size(390, 844));
    final text =
        '${List.generate(100, (i) => 'Sentence $i has several words.').join(' ')} Final.';
    final boundaries = computeWordBoundaries(text);
    final last = boundaries.length - 1;
    final player = _FakeAudioPlayerController();
    final handler = TtsAudioHandler(player: player);
    final firstFile = File('${tempDir.path}/first.wav')..writeAsBytesSync([0]);
    final secondFile = File('${tempDir.path}/second.wav')
      ..writeAsBytesSync([0]);
    await handler.playFileQueue(firstFile,
        duration: const Duration(seconds: 4),
        totalDuration: const Duration(seconds: 8));
    await handler.appendFileToQueue(secondFile);
    player.currentIndexValue = 1;
    player.positionValue = const Duration(seconds: 2);
    final container = ProviderContainer(overrides: [
      ttsServiceProvider.overrideWithValue(speech),
      ttsPreferencesRepositoryProvider.overrideWithValue(
        TtsPreferencesRepository(directory: tempDir),
      ),
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    addTearDown(container.dispose);
    container.read(wordBoundariesProvider.notifier).state = boundaries;
    container.read(wordChunkOffsetsProvider.notifier).state = [0, last];
    container.read(wordChunkWordCountsProvider.notifier).state = [last, 1];
    container.read(sourceHighlightManagedProvider.notifier).state = true;
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp(home: PlayerScreen(text: text)),
    ));
    await tester.pump();
    final paragraph = tester.renderObject<RenderParagraph>(
      find.byKey(const Key('player.highlight.rich_text')),
    );
    final layer = paragraph.parent! as HighlightRenderBox;
    Future<void> stopAndCheck(String expected) async {
      await tester.tap(find.byKey(const Key('player.stop')));
      await tester.pump();
      await tester.pump();
      expect(container.read(currentSourceHighlightProvider), isNull);
      _expectStoppedPositionPaint(layer, paragraph, text, expected);
      final box =
          paragraph.getBoxesForSelection(layer.position!).first.toRect();
      expect(
        tester
            .getRect(find.byKey(const Key('player.highlight.text')))
            .contains(paragraph.localToGlobal(box.center)),
        isTrue,
      );
    }

    await stopAndCheck('Final');
    expect(player.currentIndexValue, 1);
    await stopAndCheck('Sentence');
    expect(player.currentIndexValue, 0);
  });

  testWidgets('seek during pending Stop cannot restore its position marker',
      (tester) async {
    _setSurface(tester, const Size(390, 844));
    const text = 'First second third.';
    final pause = Completer<void>();
    final player = _FakeAudioPlayerController(pauseCompleter: pause);
    final container = ProviderContainer(overrides: [
      ttsServiceProvider.overrideWithValue(speech),
      ttsPreferencesRepositoryProvider.overrideWithValue(
        TtsPreferencesRepository(directory: tempDir),
      ),
      audioHandlerProvider.overrideWithValue(Future.value(
        TtsAudioHandler(player: player),
      )),
    ]);
    addTearDown(container.dispose);
    container.read(wordBoundariesProvider.notifier).state =
        computeWordBoundaries(text);
    container.read(wordChunkOffsetsProvider.notifier).state = [0];
    container.read(wordChunkWordCountsProvider.notifier).state = [3];
    container.read(sourceHighlightManagedProvider.notifier).state = true;
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: PlayerScreen(text: text)),
    ));
    await tester.pump();
    await tester.tap(find.byKey(const Key('player.stop')));
    await tester.pump();
    final paragraph = tester.renderObject<RenderParagraph>(
      find.byKey(const Key('player.highlight.rich_text')),
    );
    final boundary = computeWordBoundaries(text)[1];
    final box = paragraph
        .getBoxesForSelection(TextSelection(
          baseOffset: boundary.start,
          extentOffset: boundary.end,
        ))
        .first
        .toRect();
    await tester.tapAt(paragraph.localToGlobal(box.center));
    await tester.pump();
    pause.complete();
    await tester.pump();
    await tester.pump();
    expect(speech.lastSeekWordIndex, 1);
    expect(container.read(currentSourceHighlightProvider), isNull);
    expect((paragraph.parent! as HighlightRenderBox).word, isNull);
    expect((paragraph.parent! as HighlightRenderBox).position, isNull);
    expect(find.textContaining('Position:'), findsNothing);
  });

  testWidgets('Play during pending Stop cannot restore the Stop marker',
      (tester) async {
    _setSurface(tester, const Size(390, 844));
    const text = 'First second third.';
    final pause = Completer<void>();
    final player = _FakeAudioPlayerController(pauseCompleter: pause);
    final container = ProviderContainer(overrides: [
      ttsServiceProvider.overrideWithValue(speech),
      ttsPreferencesRepositoryProvider.overrideWithValue(
        TtsPreferencesRepository(directory: tempDir),
      ),
      audioHandlerProvider.overrideWithValue(Future.value(
        TtsAudioHandler(player: player),
      )),
    ]);
    addTearDown(container.dispose);
    container.read(wordBoundariesProvider.notifier).state =
        computeWordBoundaries(text);
    container.read(wordChunkOffsetsProvider.notifier).state = [0];
    container.read(wordChunkWordCountsProvider.notifier).state = [3];
    container.read(sourceHighlightManagedProvider.notifier).state = true;
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: PlayerScreen(text: text)),
    ));
    await tester.pump();
    await tester.tap(find.byKey(const Key('player.stop')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('player.pause')));
    await tester.pump();
    pause.complete();
    await tester.pump();
    await tester.pump();
    expect(player.playingValue, isTrue);
    expect(container.read(ttsStatusProvider), 'Playing');
    expect(container.read(currentSourceHighlightProvider), isNull);
    final paragraph = tester.renderObject<RenderParagraph>(
      find.byKey(const Key('player.highlight.rich_text')),
    );
    expect((paragraph.parent! as HighlightRenderBox).word, isNull);
    expect((paragraph.parent! as HighlightRenderBox).position, isNull);
    expect(find.textContaining('Position:'), findsNothing);
  });

  testWidgets('changing playback speed updates the active audio player',
      (tester) async {
    final player = _FakeAudioPlayerController();
    await _pumpApp(
      tester,
      tempDir,
      speech,
      audioHandler: TtsAudioHandler(player: player),
    );
    await tester.enterText(
      find.byKey(const Key('editor.text')),
      'Live speed change check.',
    );
    await tester.pump();
    await tester.tap(find.text('Read Aloud'));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump();

    await _openPlaybackSettings(tester);
    await _selectDropdownValue(tester, const Key('playback.speed'), '1.50×');

    expect(player.speedChanges, contains(1.5));
  });

  testWidgets('changing pitch restarts active playback with the same text',
      (tester) async {
    await _pumpApp(
      tester,
      tempDir,
      speech,
      audioHandler: TtsAudioHandler(player: _FakeAudioPlayerController()),
    );
    await tester.enterText(
      find.byKey(const Key('editor.text')),
      'Live pitch change check.',
    );
    await tester.pump();
    await tester.tap(find.text('Read Aloud'));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump();

    expect(speech.calls, 1);

    await _selectDropdownValue(tester, const Key('voice.pitch'), '1.20×');
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump();

    expect(speech.calls, 2);
    expect(speech.lastText, 'Live pitch change check.');
  });

  testWidgets('playback controls use dropdowns on the player screen',
      (tester) async {
    await _pumpApp(tester, tempDir, speech);
    expect(find.byKey(const Key('playback.speed')), findsNothing);
    expect(find.byKey(const Key('voice.pitch')), findsNothing);

    await tester.enterText(
      find.byKey(const Key('editor.text')),
      'Preference dropdown check.',
    );
    await tester.pump();
    await tester.tap(find.text('Read Aloud'));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump();

    expect(find.byKey(const Key('player.seekbar')), findsOneWidget);
    await _openPlaybackSettings(tester);
    expect(find.byKey(const Key('playback.speed')), findsOneWidget);
    expect(find.byKey(const Key('voice.pitch')), findsOneWidget);
    // The seek bar is the only slider; speed and pitch are dropdowns.
    expect(find.byType(Slider), findsOneWidget);

    await _selectDropdownValue(tester, const Key('playback.speed'), '1.50×');
    await _selectDropdownValue(tester, const Key('voice.pitch'), '1.20×');

    final container =
        ProviderScope.containerOf(tester.element(find.byType(TtsApp)));
    expect(container.read(ttsConfigProvider).rate, 1.5);
    expect(container.read(ttsConfigProvider).pitch, 1.2);
  });

  testWidgets('imports picked markdown bytes from file browser without a path',
      (tester) async {
    final picker = _FakeDocumentPicker(
      PickedDocumentFile(
        name: 'drive_note.md',
        bytes: Uint8List.fromList(
          utf8.encode('# Drive note\nFile browser import fixture.'),
        ),
      ),
    );
    final repository = _ImmediateDocumentRepository(directory: tempDir);
    await _pumpApp(
      tester,
      tempDir,
      speech,
      picker: picker,
      repository: repository,
    );
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump();

    await tester.ensureVisible(find.byKey(const Key('document.import')));
    await tester.tap(find.byKey(const Key('document.import')));
    expect(picker.calls, 1);
    await tester.pump();
    await tester.pumpAndSettle(const Duration(milliseconds: 100));

    final editor =
        tester.widget<TextField>(find.byKey(const Key('editor.text')));
    expect(editor.controller!.text, contains('File browser import fixture.'));
    expect(find.textContaining('Imported drive_note'), findsOneWidget);

    expect(repository.importedDocument?.sourcePath, isNull);
  });
}

void _expectStoppedPositionPaint(
  HighlightRenderBox layer,
  RenderParagraph paragraph,
  String text,
  String expected,
) {
  expect(layer.word, isNull,
      reason: 'A stopped position is not spoken timing.');
  expect(layer.position, isNotNull);
  expect(layer.position!.textInside(text), expected);
  final boxes = paragraph.getBoxesForSelection(layer.position!);
  expect(boxes, isNotEmpty);
  for (final box in boxes) {
    expect(
      layer,
      paints
        ..something((method, args) =>
            method == #drawPath &&
            (args[0] as Path).contains(box.toRect().center) &&
            (args[1] as Paint).style == PaintingStyle.stroke &&
            (args[1] as Paint).strokeWidth == 2 &&
            (args[1] as Paint).color.toARGB32() ==
                layer.colors.primary.toARGB32()),
    );
  }
  expect(
    layer,
    isNot(paints
      ..something((method, args) =>
          method == #drawPath &&
          (args[1] as Paint).style == PaintingStyle.fill &&
          (args[1] as Paint).color.toARGB32() ==
              layer.colors.primary.toARGB32())),
    reason: 'A missing source range must not paint the spoken-word fill.',
  );
  expect(
    layer,
    isNot(paints
      ..something((method, args) =>
          method == #saveLayer &&
          (args[1] as Paint).colorFilter ==
              ColorFilter.mode(layer.colors.onPrimary, BlendMode.srcIn))),
    reason: 'The position outline must not use spoken-word foreground paint.',
  );
}

void _expectHighlightPaint(
    HighlightRenderBox layer, RenderParagraph paragraph) {
  for (final box in paragraph.getBoxesForSelection(layer.sentence)) {
    expect(
        layer,
        paints
          ..something((method, args) =>
              method == #drawPath &&
              (args[0] as Path).contains(box.toRect().center) &&
              (args[1] as Paint).color.toARGB32() ==
                  layer.colors.primaryContainer.toARGB32()));
  }
  for (final box in paragraph.getBoxesForSelection(layer.word!)) {
    expect(
        layer,
        paints
          ..something((method, args) =>
              method == #drawPath &&
              (args[0] as Path).contains(box.toRect().center) &&
              (args[1] as Paint).color.toARGB32() ==
                  layer.colors.primary.toARGB32()));
  }
  for (final color in [
    layer.colors.onPrimaryContainer,
    layer.colors.onPrimary
  ]) {
    expect(
        layer,
        paints
          ..something((method, args) =>
              method == #saveLayer &&
              (args[1] as Paint).colorFilter ==
                  ColorFilter.mode(color, BlendMode.srcIn)));
  }
}

Future<void> _selectDropdownValue(
  WidgetTester tester,
  Key dropdownKey,
  String label,
) async {
  if (find.byKey(dropdownKey).evaluate().isEmpty) {
    await _openPlaybackSettings(tester);
  }
  await tester.tap(find.byKey(dropdownKey));
  await tester.pumpAndSettle();
  await tester.tap(find.text(label).last);
  await tester.pumpAndSettle();
}

// Invoked directly: on the default test view the toggle lies outside the
// 800-pixel hit-test root.
Future<void> _openPlaybackSettings(WidgetTester tester) async {
  tester
      .widget<IconButton>(find.byKey(const Key('player.settings_toggle')))
      .onPressed!();
  await tester.pump();
}

void _setSurface(WidgetTester tester, Size logicalSize) {
  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = logicalSize;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Future<void> _pumpApp(
  WidgetTester tester,
  Directory tempDir,
  _RecordingSpeechService speech, {
  DocumentPicker? picker,
  DocumentRepository? repository,
  TtsAudioHandler? audioHandler,
}) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        documentDirectoryProvider.overrideWith((ref) async => tempDir),
        documentRepositoryProvider.overrideWithValue(
          repository ?? DocumentRepository(directory: tempDir),
        ),
        ttsPreferencesRepositoryProvider.overrideWithValue(
          TtsPreferencesRepository(directory: tempDir),
        ),
        ttsServiceProvider.overrideWithValue(speech),
        audioHandlerProvider.overrideWithValue(
          Future.value(
            audioHandler ??
                TtsAudioHandler(player: _FakeAudioPlayerController()),
          ),
        ),
        documentPickerProvider.overrideWithValue(
          picker ?? _FakeDocumentPicker(null),
        ),
      ],
      child: const TtsApp(),
    ),
  );
  await tester.pump(const Duration(milliseconds: 100));
}

class _FakeAudioPlayerController implements AudioPlayerController {
  _FakeAudioPlayerController({this.pauseCompleter});

  final Completer<void>? pauseCompleter;
  final speedChanges = <double>[];
  final seekIndexes = <int?>[];
  var currentIndexValue = 0;
  var positionValue = Duration.zero;
  var ignoreSeek = false;
  var playingValue = true;
  @override
  Stream<PlaybackEvent> get playbackEventStream =>
      const Stream<PlaybackEvent>.empty();

  @override
  Stream<Duration> get positionStream => const Stream<Duration>.empty();

  @override
  Stream<int?> get currentIndexStream => const Stream<int?>.empty();

  @override
  Stream<bool> get playingStream => const Stream<bool>.empty();

  @override
  Duration get position => positionValue;

  @override
  Duration get bufferedPosition => Duration.zero;

  @override
  int? get currentIndex => currentIndexValue;

  @override
  bool get playing => playingValue;

  @override
  double get speed => speedChanges.isEmpty ? 1.0 : speedChanges.last;

  @override
  ProcessingState get processingState => ProcessingState.ready;

  @override
  Future<void> play() async {
    playingValue = true;
    positionValue = const Duration(seconds: 1);
  }

  @override
  Future<void> pause() async {
    playingValue = false;
    await pauseCompleter?.future;
  }

  @override
  Future<void> stop() async {
    playingValue = false;
  }

  @override
  Future<void> setSpeed(double speed) async {
    speedChanges.add(speed);
  }

  @override
  Future<void> setAudioSource(AudioSource source) async {}

  @override
  Future<void> seek(Duration position, {int? index}) async {
    if (ignoreSeek) return;
    positionValue = position;
    if (index != null) currentIndexValue = index;
    seekIndexes.add(index);
  }
}

class _RecordingSpeechService implements SpeechService {
  String? lastText;
  var calls = 0;
  int? lastSeekWordIndex;

  @override
  Future<void> speak(String rawText) async {
    calls += 1;
    lastText = rawText;
  }

  @override
  Future<void> seekToWord(int wordIndex) async {
    lastSeekWordIndex = wordIndex;
  }
}

class _ImmediateDocumentRepository extends DocumentRepository {
  _ImmediateDocumentRepository({required super.directory});

  ReaderDocument? importedDocument;

  @override
  Future<ReaderDocument> importBytes({
    required String name,
    required Uint8List bytes,
    String? sourcePath,
  }) async {
    importedDocument = ReaderDocument(
      title: name.replaceFirst(RegExp(r'\.[^.]*$'), ''),
      text: utf8.decode(bytes, allowMalformed: true),
      sourcePath: sourcePath,
    );
    return importedDocument!;
  }
}

class _FakeDocumentPicker implements DocumentPicker {
  _FakeDocumentPicker(this.file);

  final PickedDocumentFile? file;
  var calls = 0;

  @override
  Future<PickedDocumentFile?> pickReadableDocument() async {
    calls += 1;
    return file;
  }
}

Finder _seekbarAt({required int word, int? total}) => find.byWidgetPredicate(
      (widget) =>
          widget is Slider &&
          widget.key == const Key('player.seekbar') &&
          widget.value == word - 1 &&
          (total == null || widget.max == total - 1),
    );
