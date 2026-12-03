import 'dart:async';

import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:just_read_it/services/audio_handler.dart';
import 'package:just_read_it/services/markdown_document.dart';
import 'package:just_read_it/services/text_analysis.dart';
import 'package:just_read_it/services/tts_preferences_repository.dart';
import 'package:just_read_it/services/tts_service.dart';
import 'package:just_read_it/ui/player_screen.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  const source =
      '# 😀Heading\n\nA [linked word](https://example.com) and *emphasis* with **strong** and ~~gone~~.\n\n```dart\nprint(1);\n```\n\nAfter code.';

  for (final brightness in Brightness.values) {
    testWidgets('Markdown styles, highlights and tap mapping in $brightness',
        (tester) async {
      tester.view.physicalSize = const Size(900, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final doc = MarkdownDocument.parse(source);
      final speech = _Speech();
      final container = _container(speech);
      addTearDown(container.dispose);
      container.read(markdownSessionProvider.notifier).state = doc;
      final linked = doc.displayText.indexOf('linked');
      final word = doc.displayText.indexOf('word');
      container.read(currentMarkdownHighlightsProvider.notifier).state = [
        TextRange(start: linked, end: linked + 6),
        TextRange(start: word, end: word + 4),
      ];
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
            theme: ThemeData(brightness: brightness),
            home: const PlayerScreen(text: source)),
      ));
      await tester.pump();
      final paragraph = tester.renderObject<RenderParagraph>(
          find.byKey(const Key('player.highlight.rich_text')));
      final span = paragraph.text as TextSpan;
      expect(span.toPlainText(), doc.displayText);
      expect(span.toPlainText(), isNot(contains('https://example.com')));
      final spans = span.children!.cast<TextSpan>();
      TextSpan styleAt(String value) =>
          spans.firstWhere((s) => (s.text ?? '').contains(value));
      expect(styleAt('Heading').style!.fontWeight, FontWeight.bold);
      expect(styleAt('Heading').style!.fontSize!,
          greaterThan(span.style!.fontSize!));
      expect(styleAt('linked').style!.decoration, TextDecoration.underline);
      expect(styleAt('emphasis').style!.fontStyle, FontStyle.italic);
      expect(styleAt('strong').style!.fontWeight, FontWeight.bold);
      expect(styleAt('gone').style!.decoration, TextDecoration.lineThrough);
      expect(styleAt('print').style!.fontFamily, 'monospace');
      final layer = paragraph.parent! as HighlightRenderBox;
      expect(layer.words, [
        TextSelection(baseOffset: linked, extentOffset: linked + 6),
        TextSelection(baseOffset: word, extentOffset: word + 4)
      ]);
      expect(layer.sentence.start, lessThanOrEqualTo(linked));
      expect(layer.sentence.end, greaterThan(word));
      final semantics = tester.ensureSemantics();
      expect(find.bySemanticsLabel(doc.displayText), findsOneWidget);
      semantics.dispose();

      for (final token in ['Heading', 'linked', 'print']) {
        final displayOffset = doc.displayText.indexOf(token);
        final mapped = doc.speechOffsetForDisplay(displayOffset)!;
        if (token == 'print') {
          expect(mapped, doc.speech.indexOf('After'));
        }
        final expected = computeWordBoundaries(doc.speech)
            .firstWhere((b) => mapped < b.end)
            .index;
        final boxes = paragraph.getBoxesForSelection(TextSelection(
            baseOffset: displayOffset, extentOffset: displayOffset + 1));
        expect(boxes, isNotEmpty);
        await tester
            .tapAt(paragraph.localToGlobal(boxes.first.toRect().center));
        await tester.pump();
        expect(speech.seeks.last, expected, reason: token);
      }
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('null session is literal and unmapped text does not seek',
      (tester) async {
    final speech = _Speech();
    final container = _container(speech);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: PlayerScreen(text: source)),
    ));
    await tester.pump();
    var paragraph = tester.renderObject<RenderParagraph>(
        find.byKey(const Key('player.highlight.rich_text')));
    expect(paragraph.text.toPlainText(), source);
    const codeSource = '```\nonly code\n```';
    final doc = MarkdownDocument.parse(codeSource);
    container.read(markdownSessionProvider.notifier).state = doc;
    container.read(currentMarkdownHighlightsProvider.notifier).state = const [
      TextRange(start: -1, end: 2),
      TextRange(start: 0, end: 999)
    ];
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(
          home: PlayerScreen(key: Key('code-player'), text: codeSource)),
    ));
    await tester.pump();
    paragraph = tester.renderObject<RenderParagraph>(
        find.byKey(const Key('player.highlight.rich_text')));
    expect(paragraph.text.toPlainText(), doc.displayText);
    final layer = paragraph.parent! as HighlightRenderBox;
    expect(layer.words, isEmpty);
    final index = doc.displayText.indexOf('only');
    final box = paragraph
        .getBoxesForSelection(
            TextSelection(baseOffset: index, extentOffset: index + 1))
        .first;
    await tester.tapAt(paragraph.localToGlobal(box.toRect().center));
    await tester.pump();
    expect(speech.seeks, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('one spoken word paints all mapped display ranges',
      (tester) async {
    const source = 'hel**lo** world.';
    final doc = MarkdownDocument.parse(source);
    final boundary = computeWordBoundaries(doc.speech).first;
    final mapped =
        doc.displayRangesForSpeech(MarkdownRange(boundary.start, boundary.end));
    expect(mapped.length, greaterThan(1));
    final container = _container(_Speech());
    addTearDown(container.dispose);
    container.read(markdownSessionProvider.notifier).state = doc;
    container.read(currentMarkdownHighlightsProvider.notifier).state = mapped
        .map((range) => TextRange(start: range.start, end: range.end))
        .toList();
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: PlayerScreen(text: source)),
    ));
    await tester.pump();
    final paragraph = tester.renderObject<RenderParagraph>(
        find.byKey(const Key('player.highlight.rich_text')));
    final layer = paragraph.parent! as HighlightRenderBox;
    expect(
        layer.words,
        mapped
            .map((range) =>
                TextSelection(baseOffset: range.start, extentOffset: range.end))
            .toList());
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
      'sentence highlights stay inside heading, list and paragraph blocks',
      (tester) async {
    const text =
        '# Heading\n\n- one\n- two\n\nFirst sentence. Second sentence.';
    final doc = MarkdownDocument.parse(text);
    final container = _container(_Speech());
    addTearDown(container.dispose);
    container.read(markdownSessionProvider.notifier).state = doc;
    await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: PlayerScreen(text: text))));
    await tester.pump();
    final paragraph = tester.renderObject<RenderParagraph>(
        find.byKey(const Key('player.highlight.rich_text')));
    final layer = paragraph.parent! as HighlightRenderBox;
    for (final entry in {
      'Heading': 'Heading',
      'one': 'one',
      'two': 'two',
      'First': 'First sentence.',
      'Second': 'Second sentence.',
    }.entries) {
      final offset = doc.displayText.indexOf(entry.key);
      container.read(currentMarkdownHighlightsProvider.notifier).state = [
        TextRange(start: offset, end: offset + entry.key.length)
      ];
      await tester.pump();
      expect(
          doc.displayText.substring(layer.sentence.start, layer.sentence.end),
          entry.value);
    }
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
      'repeated table header follows the active row without changing highlights',
      (tester) async {
    tester.view.physicalSize = const Size(600, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final text =
        '| Name | Value |\n| --- | --- |\n${List.generate(80, (i) => '| Item$i | Number$i |').join('\n')}';
    final doc = MarkdownDocument.parse(text);
    final container = _container(_Speech());
    addTearDown(container.dispose);
    container.read(markdownSessionProvider.notifier).state = doc;
    await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp(home: PlayerScreen(text: text))));
    await tester.pump();
    final row =
        doc.blocks.lastWhere((b) => b.kind == MarkdownBlockKind.tableRow);
    final headerOffset = doc.speech.indexOf('Name', row.speechRange.start);
    expect(headerOffset, lessThan(row.speechRange.end));
    final cellOffset = doc.speech.indexOf('Item79', row.speechRange.start);
    final boundaries = computeWordBoundaries(doc.speech);
    final paragraph = tester.renderObject<RenderParagraph>(
        find.byKey(const Key('player.highlight.rich_text')));
    final layer = paragraph.parent! as HighlightRenderBox;
    final scroll = tester
        .widget<SingleChildScrollView>(find
            .descendant(
                of: find.byKey(const Key('player.markdown.text')),
                matching: find.byType(SingleChildScrollView))
            .first)
        .controller!;
    Future<void> highlight(int offset, int length) async {
      final range = TextRange(start: offset, end: offset + length);
      final mapped =
          doc.displayRangesForSpeech(MarkdownRange(range.start, range.end));
      container.read(currentWordIndexProvider.notifier).state =
          boundaries.firstWhere((b) => offset < b.end).index;
      container.read(currentSourceHighlightProvider.notifier).state = range;
      container.read(currentMarkdownHighlightsProvider.notifier).state =
          mapped.map((r) => TextRange(start: r.start, end: r.end)).toList();
      await tester.pump();
      await tester.pump();
    }

    await highlight(headerOffset, 4);
    expect(layer.words.single.start, doc.displayText.indexOf('Name'));
    final rowScroll = scroll.offset;
    expect(rowScroll, greaterThan(500));
    await highlight(cellOffset, 6);
    expect(layer.words.single.start, doc.displayText.indexOf('Item79'));
    expect((scroll.offset - rowScroll).abs(), lessThan(50));
    await highlight(headerOffset, 4);
    expect(layer.words.single.start, doc.displayText.indexOf('Name'));
    expect((scroll.offset - rowScroll).abs(), lessThan(50));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('stale Markdown session is not displayed or seekable',
      (tester) async {
    const oldText = '# Previous session';
    const text = '# Current session';
    final oldDoc = MarkdownDocument.parse(oldText);
    final currentDoc = MarkdownDocument.parse(text);
    final speech = _Speech();
    final container = _container(speech);
    addTearDown(container.dispose);
    container.read(markdownSessionProvider.notifier).state = oldDoc;
    container.read(wordBoundariesProvider.notifier).state =
        computeWordBoundaries(oldDoc.speech);
    await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: PlayerScreen(text: text))));
    await tester.pump();
    var paragraph = tester.renderObject<RenderParagraph>(
        find.byKey(const Key('player.highlight.rich_text')));
    expect(paragraph.text.toPlainText(), text);
    final currentOffset = text.indexOf('Current');
    var box = paragraph
        .getBoxesForSelection(TextSelection(
            baseOffset: currentOffset, extentOffset: currentOffset + 1))
        .first;
    await tester.tapAt(paragraph.localToGlobal(box.toRect().center));
    await tester.pump();
    expect(speech.seeks, isEmpty);
    container.read(markdownSessionProvider.notifier).state = currentDoc;
    await tester.pump();
    paragraph = tester.renderObject<RenderParagraph>(
        find.byKey(const Key('player.highlight.rich_text')));
    expect(paragraph.text.toPlainText(), currentDoc.displayText);
    final offset = currentDoc.displayText.indexOf('Current');
    box = paragraph
        .getBoxesForSelection(
            TextSelection(baseOffset: offset, extentOffset: offset + 1))
        .first;
    await tester.tapAt(paragraph.localToGlobal(box.toRect().center));
    await tester.pump();
    expect(speech.seeks, [0]);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
      'stale session clearing does not enable taps while startup is pending',
      (tester) async {
    const text = '# Current session';
    final startup = Completer<void>();
    final speech = _Speech(startup: startup.future);
    final container = _container(speech);
    addTearDown(container.dispose);
    container.read(markdownSessionProvider.notifier).state =
        MarkdownDocument.parse('# Previous');
    await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: PlayerScreen(text: text))));
    await tester.pump();
    container.read(markdownSessionProvider.notifier).state = null;
    await tester.pump();
    final paragraph = tester.renderObject<RenderParagraph>(
        find.byKey(const Key('player.highlight.rich_text')));
    final offset = text.indexOf('Current');
    final box = paragraph
        .getBoxesForSelection(
            TextSelection(baseOffset: offset, extentOffset: offset + 1))
        .first;
    await tester.tapAt(paragraph.localToGlobal(box.toRect().center));
    await tester.pump();
    container.read(markdownSessionProvider.notifier).state =
        MarkdownDocument.parse(text);
    startup.complete();
    await tester.pump();
    await tester.pump();
    expect(speech.seeks, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
      'queued literal tap is discarded if Markdown starts before seeking',
      (tester) async {
    const text = '# Current session';
    final startup = Completer<void>();
    final speech = _Speech(startup: startup.future);
    final container = _container(speech);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: PlayerScreen(text: text))));
    await tester.pump();
    final paragraph = tester.renderObject<RenderParagraph>(
        find.byKey(const Key('player.highlight.rich_text')));
    final offset = text.indexOf('Current');
    final box = paragraph
        .getBoxesForSelection(
            TextSelection(baseOffset: offset, extentOffset: offset + 1))
        .first;
    await tester.tapAt(paragraph.localToGlobal(box.toRect().center));
    await tester.pump();
    container.read(markdownSessionProvider.notifier).state =
        MarkdownDocument.parse(text);
    startup.complete();
    await tester.pump();
    await tester.pump();
    expect(speech.seeks, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('long document selects and seeks a late sentence',
      (tester) async {
    final text = List.generate(1200, (i) => 'Paragraph$i first. Last$i end.')
        .join('\n\n');
    final doc = MarkdownDocument.parse(text);
    final speech = _Speech();
    final container = _container(speech);
    addTearDown(container.dispose);
    container.read(markdownSessionProvider.notifier).state = doc;
    await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp(home: PlayerScreen(text: text))));
    await tester.pump();
    final offset = doc.displayText.indexOf('Last1199');
    container.read(currentMarkdownHighlightsProvider.notifier).state = [
      TextRange(start: offset, end: offset + 8)
    ];
    await tester.pump();
    await tester.pump();
    final paragraph = tester.renderObject<RenderParagraph>(
        find.byKey(const Key('player.highlight.rich_text')));
    final layer = paragraph.parent! as HighlightRenderBox;
    expect(doc.displayText.substring(layer.sentence.start, layer.sentence.end),
        'Last1199 end.');
    final box = paragraph
        .getBoxesForSelection(
            TextSelection(baseOffset: offset, extentOffset: offset + 1))
        .first;
    await tester.tapAt(paragraph.localToGlobal(box.toRect().center));
    await tester.pump();
    final speechOffset = doc.speechOffsetForDisplay(offset)!;
    final expected = computeWordBoundaries(doc.speech)
        .firstWhere((b) => speechOffset < b.end)
        .index;
    expect(speech.seeks, [expected]);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('mapped word follows into view', (tester) async {
    tester.view.physicalSize = const Size(600, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final source =
        '${List.generate(80, (i) => 'Paragraph $i.').join('\n\n')}\n\nLastword.';
    final doc = MarkdownDocument.parse(source);
    final container = _container(_Speech());
    addTearDown(container.dispose);
    container.read(markdownSessionProvider.notifier).state = doc;
    await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp(home: PlayerScreen(text: source))));
    await tester.pump();
    final index = doc.displayText.indexOf('Lastword');
    container.read(currentMarkdownHighlightsProvider.notifier).state = [
      TextRange(start: index, end: index + 8)
    ];
    await tester.pump();
    await tester.pump();
    final scrollable = tester.widget<SingleChildScrollView>(find
        .descendant(
            of: find.byKey(const Key('player.markdown.text')),
            matching: find.byType(SingleChildScrollView))
        .first);
    expect(scrollable.controller!.offset, greaterThan(0));
    await tester.pumpWidget(const SizedBox.shrink());
  });
}

ProviderContainer _container(_Speech speech) => ProviderContainer(overrides: [
      ttsServiceProvider.overrideWithValue(speech),
      ttsPreferencesRepositoryProvider.overrideWithValue(_Preferences()),
      audioHandlerProvider
          .overrideWithValue(Future.value(TtsAudioHandler(player: _Player()))),
    ]);

class _Speech implements SpeechService {
  _Speech({this.startup});
  final Future<void>? startup;
  final seeks = <int>[];
  @override
  Future<void> speak(String rawText) async {
    await startup;
  }

  @override
  Future<void> seekToWord(int wordIndex) async => seeks.add(wordIndex);
}

class _Preferences extends TtsPreferencesRepository {
  @override
  Future<Map<String, VoicePlaybackPreference>> loadPreferences() async => {};
}

class _Player implements AudioPlayerController {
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
