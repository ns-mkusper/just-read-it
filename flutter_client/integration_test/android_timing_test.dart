import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:just_read_it/services/audio_handler.dart';
import 'package:just_read_it/services/model_repository.dart';
import 'package:just_read_it/services/text_analysis.dart';
import 'package:just_read_it/services/tts_service.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  test('internal source-clock window uses signed speed-adjusted offsets', () {
    expect(_sourceClockWallOffsetMs(const Duration(microseconds: -45000), 1.5),
        -30);
    expect(
        _sourceClockWallOffsetMs(const Duration(microseconds: 75000), 1.5), 50);
    expect(_withinInternalClockWindow(-30), isTrue);
    expect(_withinInternalClockWindow(50), isTrue);
    expect(_withinInternalClockWindow(-30.001), isFalse);
    expect(_withinInternalClockWindow(50.001), isFalse);
  });

  test('onset-only timings and gaps do not imply highlights', () {
    const text = 'one two three four';
    final chunk = SourceTimingChunk(
        textStart: 0,
        textLength: text.length,
        timings: const [
          SpokenWordTiming(
              textStart: 0,
              textEnd: 3,
              start: Duration(milliseconds: 100),
              end: Duration(milliseconds: 300)),
          SpokenWordTiming(
              textStart: 8,
              textEnd: 13,
              start: Duration(milliseconds: 500),
              end: Duration(milliseconds: 900),
              hasReliableEnd: false),
          SpokenWordTiming(
              textStart: 14,
              textEnd: 18,
              start: Duration(seconds: 1),
              end: Duration(milliseconds: 1200)),
        ]);
    final words = computeWordBoundaries(text);
    expect(_seekableWords(chunk, words), [0, 2, 3]);
    expect(sourceTimingForWord(chunk, words[1]), isNull);
    expect(sourceTimingForWord(chunk, words[2])!.hasReliableEnd, isFalse);
    expect(sourceRangeAtPosition(chunk, const Duration(milliseconds: 100)),
        const TextRange(start: 0, end: 3));
    for (final ms in [300, 499, 500, 899, 900, 999]) {
      expect(sourceRangeAtPosition(chunk, Duration(milliseconds: ms)), isNull);
    }
    expect(sourceRangeAtPosition(chunk, const Duration(seconds: 1)),
        const TextRange(start: 14, end: 18));
  });

  test('onset-only range remains highlighted until the next onset', () {
    final chunk =
        SourceTimingChunk(textStart: 0, textLength: 7, timings: const [
      SpokenWordTiming(
          textStart: 0,
          textEnd: 3,
          start: Duration(milliseconds: 100),
          end: Duration(milliseconds: 200),
          hasReliableEnd: false),
      SpokenWordTiming(
          textStart: 4,
          textEnd: 7,
          start: Duration(milliseconds: 300),
          end: Duration(milliseconds: 400)),
    ]);
    expect(
        sourceRangeAtOrBeforePosition(chunk, const Duration(milliseconds: 99)),
        isNull);
    expect(
        sourceRangeAtOrBeforePosition(chunk, const Duration(milliseconds: 100)),
        const TextRange(start: 0, end: 3));
    expect(
        sourceRangeAtOrBeforePosition(chunk, const Duration(milliseconds: 250)),
        const TextRange(start: 0, end: 3));
    expect(
        sourceRangeAtOrBeforePosition(chunk, const Duration(milliseconds: 300)),
        const TextRange(start: 4, end: 7));
  });

  testWidgets('internal source-clock: Android markers feed queued word seeks',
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
      _expectSourceOnly(container);
      final words = container.read(wordBoundariesProvider);
      final chunks = container.read(sourceTimingChunksProvider);
      expect(words.length, greaterThan(15));
      expect(chunks, hasLength(1));
      final firstChunk = chunks.single;
      final seekable = _seekableWords(firstChunk, words);
      expect(seekable, isNotEmpty,
          reason: 'This emulator voice should report a source group');
      for (final speed in [1.0, 1.5]) {
        await handler.setPlaybackSpeed(speed);
        expect(handler.playbackState.value.speed, speed);
        final seekOffsets = <double>[];
        for (final word in [
          seekable.first,
          seekable[seekable.length ~/ 2],
          seekable.last,
          seekable.first
        ]) {
          await speech.seekToWord(word);
          seekOffsets.add(await _expectSeekResult(
              container, handler, firstChunk, words, word, 0));
        }
        _expectInternalClockMedian(seekOffsets, 'seek at ${speed}x');
      }
      final onsetOnlyWords = seekable.where((word) =>
          !sourceTimingForWord(firstChunk, words[word])!.hasReliableEnd);
      if (onsetOnlyWords.isNotEmpty) {
        final word = onsetOnlyWords.first;
        await speech.seekToWord(word);
        await _expectSeekResult(container, handler, firstChunk, words, word, 0);
      }
      await _expectOnsetOnlySeek(
          container, handler, firstChunk, words, seekable.first);
      final groupedWord = _nonInitialGroupedWord(firstChunk, words);
      if (groupedWord != null) {
        await speech.seekToWord(groupedWord);
        await _expectSeekResult(
            container, handler, firstChunk, words, groupedWord, 0);
      }
      await _expectMissingTimingRejected(
          container, handler, firstChunk, words, seekable[0]);
      await handler.hardStop();

      final longText = List.filled(
              12, 'A short phrase followed by a remarkably long expression.')
          .join(' ');
      await speech.speak(longText);
      await handler.pause();
      _expectSourceOnly(container);
      final longWords = container.read(wordBoundariesProvider);
      final longChunks = container.read(sourceTimingChunksProvider);
      expect(longChunks.length, greaterThan(1));
      final lastChunkIndex = longChunks.length - 1;
      final deadline = DateTime.now().add(const Duration(seconds: 60));
      while (!handler.isWordChunkAvailable(lastChunkIndex) &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(handler.isWordChunkAvailable(lastChunkIndex), isTrue,
          reason: 'The later chunk must finish synthesizing');
      final lastChunk =
          container.read(sourceTimingChunksProvider)[lastChunkIndex];
      final laterWords = _seekableWords(lastChunk, longWords);
      expect(laterWords, isNotEmpty,
          reason: 'The later chunk must report a seekable source group');
      final last = laterWords.last;
      await speech.seekToWord(last).timeout(const Duration(seconds: 60));
      await _expectSeekResult(
          container, handler, lastChunk, longWords, last, lastChunkIndex);
      _expectSourceOnly(container);
      await handler.hardStop();
    });
  });
}

void _expectSourceOnly(ProviderContainer container) {
  expect(container.read(sourceHighlightManagedProvider), isTrue);
  expect(container.read(wordCuesProvider), isEmpty,
      reason: 'Source-managed playback must not create estimated cues');
  expect(container.read(wordTimelineFallbackDurationProvider), Duration.zero);
}

TextRange _sourceRange(SourceTimingChunk chunk, SpokenWordTiming timing) =>
    TextRange(
        start: chunk.textStart + timing.textStart,
        end: chunk.textStart + timing.textEnd);

List<int> _seekableWords(
    SourceTimingChunk chunk, List<TextWordBoundary> words) {
  final seen = <TextRange>{};
  final result = <int>[];
  for (var i = 0; i < words.length; i++) {
    final timing = sourceTimingForWord(chunk, words[i]);
    if (timing != null && seen.add(_sourceRange(chunk, timing))) result.add(i);
  }
  return result;
}

int? _nonInitialGroupedWord(
    SourceTimingChunk chunk, List<TextWordBoundary> words) {
  for (var i = 0; i < words.length; i++) {
    final timing = sourceTimingForWord(chunk, words[i]);
    if (timing != null &&
        firstWordForSourceRange(_sourceRange(chunk, timing), words) != i) {
      return i;
    }
  }
  return null;
}

// Internal source-clock samples only, not acoustic or display measurements.
// Every observed sample must pass; this is not a statistical 99% claim.
double _sourceClockWallOffsetMs(Duration sourceOffset, double speed) =>
    sourceOffset.inMicroseconds / speed / 1000;

bool _withinInternalClockWindow(double offsetMs) =>
    offsetMs >= -30 && offsetMs <= 50;

void _expectInternalClockMedian(List<double> offsets, String label) {
  expect(offsets, isNotEmpty, reason: 'No internal clock samples for $label');
  final absolute = offsets.map((offset) => offset.abs()).toList()..sort();
  final median =
      (absolute[(absolute.length - 1) ~/ 2] + absolute[absolute.length ~/ 2]) /
          2;
  expect(median, lessThan(20),
      reason: 'Internal $label median absolute clock offset=${median}ms');
}

Future<SourcePositionSnapshot> _waitForFreshSnapshot(
    TtsAudioHandler handler) async {
  final elapsed = Stopwatch()..start();
  while (elapsed.elapsed < const Duration(seconds: 3)) {
    final snapshot = await handler.readSourcePositionSnapshot();
    if (snapshot != null) return snapshot;
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  throw StateError('No fresh native source position snapshot after seek');
}

Future<double> _expectSeekResult(
    ProviderContainer container,
    TtsAudioHandler handler,
    SourceTimingChunk chunk,
    List<TextWordBoundary> words,
    int word,
    int chunkIndex) async {
  final timing = sourceTimingForWord(chunk, words[word]);
  expect(timing, isNotNull, reason: 'The selected word needs source timing');
  final range = _sourceRange(chunk, timing!);
  final expectedHighlight = range;
  final elapsed = Stopwatch()..start();
  while (container.read(currentSourceHighlightProvider) != expectedHighlight &&
      elapsed.elapsed < const Duration(seconds: 3)) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  expect(container.read(currentSourceHighlightProvider), expectedHighlight,
      reason: 'The highlight must reflect the source onset');
  final snapshot = await _waitForFreshSnapshot(handler);
  expect(snapshot.index, chunkIndex);
  if (!timing.hasReliableEnd) {
    final expectedNativePosition =
        Duration(milliseconds: (timing.start.inMicroseconds + 999) ~/ 1000);
    expect(expectedNativePosition, lessThan(timing.end));
    expect(snapshot.position, expectedNativePosition,
        reason: 'An onset-only seek must land at the exact native seek target');
  }
  expect(sourceRangeAtOrBeforePosition(chunk, snapshot.position),
      expectedHighlight,
      reason: 'The fresh snapshot must not create an unreported highlight');
  final speed = handler.playbackState.value.speed;
  expect(speed, greaterThan(0));
  final offset =
      _sourceClockWallOffsetMs(snapshot.position - timing.start, speed);
  expect(_withinInternalClockWindow(offset), isTrue,
      reason: 'Internal seek clock offset=${offset}ms at ${speed}x');
  expect(container.read(currentSourceHighlightProvider), expectedHighlight);
  expect(container.read(currentWordIndexProvider),
      firstWordForSourceRange(range, words));
  return offset;
}

Future<void> _expectOnsetOnlySeek(
    ProviderContainer container,
    TtsAudioHandler handler,
    SourceTimingChunk chunk,
    List<TextWordBoundary> words,
    int word) async {
  final timing = sourceTimingForWord(chunk, words[word])!;
  final original = container.read(sourceTimingChunksProvider);
  final onsetOnly = SpokenWordTiming(
      textStart: timing.textStart,
      textEnd: timing.textEnd,
      start: timing.start,
      end: timing.end,
      hasReliableEnd: false);
  final testChunk = SourceTimingChunk(
      textStart: chunk.textStart,
      textLength: chunk.textLength,
      timings: [
        for (final item in chunk.timings)
          identical(item, timing) ? onsetOnly : item
      ]);
  container.read(sourceTimingChunksProvider.notifier).state = [testChunk];
  try {
    await container.read(ttsServiceProvider).seekToWord(word);
    await _expectSeekResult(container, handler, testChunk, words, word, 0);
  } finally {
    container.read(sourceTimingChunksProvider.notifier).state = original;
  }
}

Future<void> _expectMissingTimingRejected(
    ProviderContainer container,
    TtsAudioHandler handler,
    SourceTimingChunk chunk,
    List<TextWordBoundary> words,
    int word) async {
  final original = container.read(sourceTimingChunksProvider);
  final position = await _waitForFreshSnapshot(handler);
  final highlight = container.read(currentSourceHighlightProvider);
  final missing = sourceTimingForWord(chunk, words[word]);
  expect(missing, isNotNull);
  final remaining =
      chunk.timings.where((timing) => !identical(timing, missing)).toList();
  container.read(sourceTimingChunksProvider.notifier).state = [
    SourceTimingChunk(
        textStart: chunk.textStart,
        textLength: chunk.textLength,
        timings: remaining),
  ];
  try {
    expect(
        sourceTimingForWord(
            container.read(sourceTimingChunksProvider).first, words[word]),
        isNull);
    await expectLater(
        container.read(ttsServiceProvider).seekToWord(word),
        throwsA(isA<StateError>().having((error) => error.message, 'message',
            contains('Precise timing unavailable'))));
    expect(await _waitForFreshSnapshot(handler), position);
    expect(container.read(currentSourceHighlightProvider),
        anyOf(isNull, equals(highlight)),
        reason: 'Missing timing must not create a new estimated highlight');
    _expectSourceOnly(container);
  } finally {
    container.read(sourceTimingChunksProvider.notifier).state = original;
  }
}
