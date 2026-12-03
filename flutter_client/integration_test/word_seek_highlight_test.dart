import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:just_read_it/services/audio_handler.dart';
import 'package:just_read_it/api.dart' as bridge;
import 'package:just_read_it/services/text_analysis.dart';
import 'package:just_read_it/services/tts_service.dart';
import 'package:just_read_it/ui/player_screen.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('word taps seek and update current highlighted word on emulator',
      (tester) async {
    const text =
        'Alpha bravo charlie delta. echo foxtrot golf hotel india juliet.';
    final speech = _ControllableSpeechService();
    final audioHandler = TtsAudioHandler(player: _FakeAudioPlayerController());

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          ttsServiceProvider.overrideWith((ref) => speech.bind(ref)),
          audioHandlerProvider.overrideWithValue(Future.value(audioHandler)),
        ],
        child: const MaterialApp(home: PlayerScreen(text: text)),
      ),
    );

    await _pumpUntilFound(
      tester,
      find.byKey(const Key('player.highlight.rich_text')),
      timeout: const Duration(seconds: 10),
    );
    expect(speech.lastSpokenText, text);

    _expectCurrentWord(tester, 'Alpha');
    _expectHighlightedWord(tester, 'Alpha');
    _expectSentenceBackground(tester, 'Alpha bravo charlie delta.');

    await _tapWord(tester, text, 'echo');
    await tester.pumpAndSettle();
    expect(speech.seekRequests, contains(4));
    _expectCurrentWord(tester, 'echo');
    _expectHighlightedWord(tester, 'echo');
    _expectSentenceBackground(tester, 'echo foxtrot golf hotel india juliet.');

    await _tapWord(tester, text, 'juliet');
    await tester.pumpAndSettle();
    expect(speech.seekRequests, contains(9));
    _expectCurrentWord(tester, 'juliet');
    _expectHighlightedWord(tester, 'juliet');

    await _tapWord(tester, text, 'bravo');
    await tester.pumpAndSettle();
    expect(speech.seekRequests, contains(1));
    _expectCurrentWord(tester, 'bravo');
    _expectHighlightedWord(tester, 'bravo');
    _expectSentenceBackground(tester, 'Alpha bravo charlie delta.');

    debugPrint(
      'JRI_WORD_SEEK_HIGHLIGHT_VALIDATED seeks=${speech.seekRequests.join(',')}',
    );
  });

  testWidgets('managed source groups remain exact and null clears the word',
      (tester) async {
    const text = '😀 Alpha bravo charlie delta. echo foxtrot.';
    const group = 'bravo charlie delta';
    final speech = _ControllableSpeechService();
    final container = ProviderContainer(overrides: [
      ttsServiceProvider.overrideWith((ref) => speech.bind(ref)),
      audioHandlerProvider.overrideWithValue(Future.value(
        TtsAudioHandler(player: _FakeAudioPlayerController()),
      )),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: PlayerScreen(text: text)),
    ));
    await _pumpUntilFound(
        tester, find.byKey(const Key('player.highlight.rich_text')));
    final start = text.indexOf(group);
    container.read(sourceHighlightManagedProvider.notifier).state = true;
    container.read(currentWordIndexProvider.notifier).state = 1;
    container.read(currentSourceHighlightProvider.notifier).state =
        TextRange(start: start, end: start + group.length);
    await tester.pump();
    _expectHighlightedWord(tester, group);
    _expectSentenceBackground(tester, '😀 Alpha bravo charlie delta.');
    _expectCurrentWord(tester, group);

    await _tapWord(tester, text, 'echo');
    await tester.pump();
    expect(speech.seekRequests, contains(4));
    _expectHighlightedWord(tester, group);
    container.read(currentSourceHighlightProvider.notifier).state = null;
    await tester.pump();
    final paragraph = tester.renderObject<RenderParagraph>(
      find.byKey(const Key('player.highlight.rich_text')),
    );
    expect((paragraph.parent! as HighlightRenderBox).word, isNull);
    expect(find.byKey(const Key('player.current_word')), findsNothing);
  });

  testWidgets('scroll follows the reading position across the document',
      (tester) async {
    final text =
        '${List.generate(100, (i) => 'Line $i contains some words.').join(' ')} FinalDestination here.';
    final speech = _ControllableSpeechService();
    final handler = TtsAudioHandler(player: _FakeAudioPlayerController());
    final container = ProviderContainer(overrides: [
      ttsServiceProvider.overrideWith((ref) => speech.bind(ref)),
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp(home: PlayerScreen(text: text)),
    ));
    await _pumpUntilFound(
        tester, find.byKey(const Key('player.highlight.rich_text')));
    final boundaries = computeWordBoundaries(text);
    final target = boundaries.indexWhere((boundary) =>
        text.substring(boundary.start, boundary.end) == 'FinalDestination');
    expect(target, greaterThan(0));
    await speech.seekToWord(target);
    await tester.pumpAndSettle();
    final paragraph = tester.renderObject<RenderParagraph>(
      find.byKey(const Key('player.highlight.rich_text')),
    );
    final boundary = boundaries[target];
    final box = paragraph
        .getBoxesForSelection(
          TextSelection(baseOffset: boundary.start, extentOffset: boundary.end),
        )
        .first
        .toRect();
    expect(
      tester
          .getRect(find.byKey(const Key('player.highlight.text')))
          .contains(paragraph.localToGlobal(box.center)),
      isTrue,
    );
    await _tapWord(tester, text, 'FinalDestination');
    await tester.pumpAndSettle();
    expect(speech.seekRequests, contains(target));
  });

  testWidgets('real Flite timings drive audio seek', (tester) async {
    const text = 'A supercalifragilisticexpialidocious word is quite long.';
    final container = ProviderContainer();
    addTearDown(container.dispose);
    await tester.runAsync(() async {
      final speech = container.read(ttsServiceProvider);
      await speech.speak(text);
      final handler = await container.read(audioHandlerProvider);
      await handler.pause();
      final native = await bridge
          .streamAudio(
            text: text,
            request: const bridge.EngineRequest(
              backend: bridge.EngineBackend.flite(),
              gainDb: null,
            ),
          )
          .first;
      expect(container.read(sourceHighlightManagedProvider), isTrue);
      expect(container.read(wordCuesProvider), isEmpty,
          reason: 'Flite must not create estimated word cues.');
      final chunks = container.read(sourceTimingChunksProvider);
      expect(chunks, hasLength(1));
      final chunk = chunks.single;
      expect(chunk.textStart, 0);
      expect(chunk.textLength, text.length);
      expect(native.wordTimings.length, greaterThan(1));
      expect(chunk.timings, hasLength(native.wordTimings.length));
      for (var i = 0; i < native.wordTimings.length; i++) {
        final source = chunk.timings[i];
        final reported = native.wordTimings[i];
        expect(source.textStart, reported.textStart);
        expect(source.textEnd, reported.textEnd);
        expect(source.start.inMicroseconds, reported.startMicros.toInt());
        expect(source.end.inMicroseconds, reported.endMicros.toInt());
      }
      final words = container.read(wordBoundariesProvider);
      expect(words.length, greaterThan(1));
      final timing = sourceTimingForWord(chunk, words[1]);
      expect(timing, isNotNull,
          reason: 'The tapped word must have an exact source timing.');
      expect(timing!.start.inMicroseconds,
          native.wordTimings[1].startMicros.toInt());
      final nativeDurationMicros = native.pcm.length *
          Duration.microsecondsPerSecond ~/
          native.sampleRate;
      expect(timing.start.inMicroseconds,
          isNot(nativeDurationMicros ~/ native.wordTimings.length));
      expect(timing.hasReliableEnd, isTrue,
          reason: 'This Flite fixture needs a bounded source interval.');
      final expectedRange = TextRange(
        start: chunk.textStart + timing.textStart,
        end: chunk.textStart + timing.textEnd,
      );
      await speech.seekToWord(1);
      final highlightDeadline = Stopwatch()..start();
      while (container.read(currentSourceHighlightProvider) != expectedRange &&
          highlightDeadline.elapsed < const Duration(seconds: 3)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(container.read(currentSourceHighlightProvider), expectedRange,
          reason: 'A fresh native snapshot must update the source highlight.');
      expect(container.read(currentWordIndexProvider), 1);
      SourcePositionSnapshot? snapshot;
      final snapshotDeadline = Stopwatch()..start();
      while (snapshot == null &&
          snapshotDeadline.elapsed < const Duration(seconds: 3)) {
        snapshot = await handler.readSourcePositionSnapshot();
        if (snapshot == null) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      }
      expect(snapshot, isNotNull,
          reason: 'The seek must have a fresh native position snapshot.');
      expect(snapshot!.index, 0);
      expect(sourceRangeAtPosition(chunk, snapshot.position), expectedRange);
      expect((snapshot.position - timing.start).abs(),
          lessThan(const Duration(milliseconds: 250)));
      await handler.hardStop();
      debugPrint('JRI_REAL_FLITE_WORD_SEEK_VALIDATED');
    });
  });
}

Future<void> _tapWord(WidgetTester tester, String text, String word) async {
  final boundaries = computeWordBoundaries(text);
  final boundary = boundaries.singleWhere(
    (boundary) => text.substring(boundary.start, boundary.end) == word,
  );
  final paragraph = tester.renderObject<RenderParagraph>(
    find.byKey(const Key('player.highlight.rich_text')),
  );
  final boxes = paragraph.getBoxesForSelection(
    TextSelection(baseOffset: boundary.start, extentOffset: boundary.end),
  );
  expect(boxes, isNotEmpty, reason: 'Expected word "$word" to be laid out.');
  final localCenter = boxes.first.toRect().center;
  await tester.tapAt(paragraph.localToGlobal(localCenter));
}

void _expectCurrentWord(WidgetTester tester, String word) {
  expect(
    tester.widget<Text>(find.byKey(const Key('player.current_word'))).data,
    'Reading: $word',
  );
}

void _expectSentenceBackground(WidgetTester tester, String sentence) {
  final paragraph = tester.renderObject<RenderParagraph>(
    find.byKey(const Key('player.highlight.rich_text')),
  );
  final text = tester
      .widget<RichText>(
        find.byKey(const Key('player.highlight.rich_text')),
      )
      .text
      .toPlainText();
  final layer = paragraph.parent! as HighlightRenderBox;
  expect(layer.sentence.textInside(text), sentence);
  final boxes = paragraph.getBoxesForSelection(layer.sentence);
  expect(boxes, isNotEmpty);
  for (final box in boxes) {
    expect(
        layer,
        paints
          ..something((method, args) =>
              method == #drawPath &&
              (args[0] as Path).contains(box.toRect().center) &&
              (args[1] as Paint).color.toARGB32() ==
                  layer.colors.primaryContainer.toARGB32()));
  }
  expect(
      layer,
      paints
        ..something((method, args) =>
            method == #saveLayer &&
            (args[1] as Paint).colorFilter ==
                ColorFilter.mode(
                    layer.colors.onPrimaryContainer, BlendMode.srcIn)));
}

void _expectHighlightedWord(WidgetTester tester, String word) {
  final paragraph = tester.renderObject<RenderParagraph>(
    find.byKey(const Key('player.highlight.rich_text')),
  );
  final text = tester
      .widget<RichText>(
        find.byKey(const Key('player.highlight.rich_text')),
      )
      .text
      .toPlainText();
  final layer = paragraph.parent! as HighlightRenderBox;
  expect(layer.word!.textInside(text), word);
  final boxes = paragraph.getBoxesForSelection(layer.word!);
  expect(boxes, isNotEmpty);
  for (final box in boxes) {
    expect(
        layer,
        paints
          ..something((method, args) =>
              method == #drawPath &&
              (args[0] as Path).contains(box.toRect().center) &&
              (args[1] as Paint).color.toARGB32() ==
                  layer.colors.primary.toARGB32()));
  }
  expect(
      layer,
      paints
        ..something((method, args) =>
            method == #saveLayer &&
            (args[1] as Paint).colorFilter ==
                ColorFilter.mode(layer.colors.onPrimary, BlendMode.srcIn)));
}

Future<void> _pumpUntilFound(
  WidgetTester tester,
  Finder finder, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    await tester.pump(const Duration(milliseconds: 100));
    if (finder.evaluate().isNotEmpty) return;
  }
  fail('Timed out waiting for $finder');
}

class _ControllableSpeechService implements SpeechService {
  _ControllableSpeechService();

  Ref? _ref;
  String? lastSpokenText;
  final seekRequests = <int>[];

  @override
  Future<void> speak(String rawText) async {
    lastSpokenText = rawText;
    final ref = _ref;
    if (ref == null) return;
    final boundaries = computeWordBoundaries(rawText);
    ref.read(wordBoundariesProvider.notifier).state = boundaries;
    ref.read(wordChunkOffsetsProvider.notifier).state = const [0];
    ref.read(wordChunkWordCountsProvider.notifier).state = [boundaries.length];
    ref.read(wordTimelineFallbackDurationProvider.notifier).state =
        const Duration(seconds: 10);
    ref.read(wordChunkDurationsProvider.notifier).state = const [
      Duration(seconds: 10),
    ];
    ref.read(wordCuesProvider.notifier).state = buildWordCues(
      boundaries.length,
      const Duration(seconds: 10),
    );
    ref.read(currentWordIndexProvider.notifier).state = 0;
    ref.read(ttsStatusProvider.notifier).state = 'Playing';
  }

  @override
  Future<void> seekToWord(int wordIndex) async {
    seekRequests.add(wordIndex);
    final ref = _ref;
    if (ref == null) return;
    final boundaries = ref.read(wordBoundariesProvider);
    if (boundaries.isEmpty) return;
    ref.read(currentWordIndexProvider.notifier).state =
        wordIndex.clamp(0, boundaries.length - 1).toInt();
  }
}

class _FakeAudioPlayerController implements AudioPlayerController {
  final _playbackEvents = StreamController<PlaybackEvent>.broadcast();
  final _positions = StreamController<Duration>.broadcast();
  final _currentIndexes = StreamController<int?>.broadcast();
  final _playing = StreamController<bool>.broadcast();

  @override
  Stream<PlaybackEvent> get playbackEventStream => _playbackEvents.stream;

  @override
  Stream<Duration> get positionStream => _positions.stream;

  @override
  Stream<int?> get currentIndexStream => _currentIndexes.stream;

  @override
  Stream<bool> get playingStream => _playing.stream;

  @override
  Duration get position => Duration.zero;

  @override
  Duration get bufferedPosition => Duration.zero;

  @override
  int? get currentIndex => 0;

  @override
  bool get playing => true;

  @override
  double get speed => 1.0;

  @override
  ProcessingState get processingState => ProcessingState.ready;

  @override
  Future<void> play() async {
    _playing.add(true);
  }

  @override
  Future<void> pause() async {
    _playing.add(false);
  }

  @override
  Future<void> stop() async {
    _playing.add(false);
  }

  @override
  Future<void> setSpeed(double speed) async {}

  @override
  Future<void> setAudioSource(AudioSource source) async {}

  @override
  Future<void> seek(Duration position, {int? index}) async {
    _positions.add(position);
    _currentIndexes.add(index ?? 0);
  }
}

extension on _ControllableSpeechService {
  SpeechService bind(Ref ref) {
    _ref = ref;
    return this;
  }
}
