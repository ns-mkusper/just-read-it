import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:just_read_it/services/audio_handler.dart';
import 'package:just_read_it/services/text_analysis.dart';
import 'package:just_read_it/services/tts_service.dart';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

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

  test('onset lookup holds a reported range until the next onset', () {
    final chunk =
        SourceTimingChunk(textStart: 0, textLength: 9, timings: const [
      SpokenWordTiming(
          textStart: 0,
          textEnd: 3,
          start: Duration(milliseconds: 100),
          end: Duration(milliseconds: 200)),
      SpokenWordTiming(
          textStart: 4,
          textEnd: 9,
          start: Duration(milliseconds: 400),
          end: Duration(milliseconds: 500),
          hasReliableEnd: false),
    ]);
    expect(
        sourceRangeAtOrBeforePosition(chunk, const Duration(milliseconds: 99)),
        isNull);
    expect(
        sourceRangeAtOrBeforePosition(chunk, const Duration(milliseconds: 200)),
        const TextRange(start: 0, end: 3));
    expect(
        sourceRangeAtOrBeforePosition(chunk, const Duration(milliseconds: 399)),
        const TextRange(start: 0, end: 3));
    expect(
        sourceRangeAtOrBeforePosition(chunk, const Duration(milliseconds: 400)),
        const TextRange(start: 4, end: 9));
    expect(
        sourceRangeAtOrBeforePosition(chunk, const Duration(milliseconds: 600)),
        const TextRange(start: 4, end: 9));
  });

  test('trace uses triggering snapshots and counts blackout reappearances', () {
    final chunk =
        SourceTimingChunk(textStart: 0, textLength: 3, timings: const [
      SpokenWordTiming(
          textStart: 0,
          textEnd: 3,
          start: Duration(milliseconds: 100),
          end: Duration(milliseconds: 500)),
    ]);
    final result = _analyzeSourceTrace(
        _fixtureTrace(blackoutAndReappearance: true), [chunk], 1.0);
    expect(result.samples.map((sample) => sample.offsetMs), [5.0, 200.0]);
    expect(result.reappearances, 1);
    expect(result.blackouts, 1);
    expect(
        result.errors, contains(contains('Highlight cleared during playback')));
    expect(result.errors, contains(contains('offset=200.0ms')));
  });

  test('unavailable sample with a held highlight and no crossed onset passes',
      () {
    final chunk =
        SourceTimingChunk(textStart: 0, textLength: 3, timings: const [
      SpokenWordTiming(
          textStart: 0,
          textEnd: 3,
          start: Duration(milliseconds: 100),
          end: Duration(milliseconds: 500)),
    ]);
    final result = _analyzeSourceTrace(
        _fixtureTrace(unavailableWhileHeld: true, heldPositionMs: 150),
        [chunk],
        1.0);
    expect(result.blackouts, 0);
    expect(result.reappearances, 0);
    expect(result.sourceUnavailable, 1);
    expect(result.errors, isEmpty);
    expect(result.samples.single.offsetMs, 5.0);
  });

  test('held highlight cannot hide traversed onsets', () {
    final chunk =
        SourceTimingChunk(textStart: 0, textLength: 13, timings: const [
      SpokenWordTiming(
          textStart: 0,
          textEnd: 3,
          start: Duration(milliseconds: 100),
          end: Duration(milliseconds: 200)),
      SpokenWordTiming(
          textStart: 4,
          textEnd: 7,
          start: Duration(milliseconds: 200),
          end: Duration(milliseconds: 300)),
      SpokenWordTiming(
          textStart: 8,
          textEnd: 13,
          start: Duration(milliseconds: 300),
          end: Duration(milliseconds: 400)),
    ]);
    final one = _analyzeSourceTrace(
        _fixtureTrace(unavailableWhileHeld: true, heldPositionMs: 250),
        [chunk],
        1.0);
    expect(one.sourceUnavailable, 1);
    expect(one.blackouts, 0);
    expect(one.errors,
        contains(contains('Missing transition for traversed onset')));
    expect(
        one.errors.where((error) =>
            error.contains('Missing transition for traversed onset')),
        hasLength(1));
    final two = _analyzeSourceTrace(
        _fixtureTrace(unavailableWhileHeld: true, heldPositionMs: 350),
        [chunk],
        1.0);
    expect(
        two.errors.where((error) =>
            error.contains('Missing transition for traversed onset')),
        hasLength(2));
    final endpoint = _analyzeSourceTrace(_fixtureTrace(), [chunk], 1.0,
        terminalSnapshot: (
          position: const Duration(milliseconds: 250),
          index: 0
        ));
    expect(endpoint.errors, contains(contains('through paused endpoint')));
    expect(endpoint.samples.map((sample) => sample.offsetMs), [5.0]);
    final recovered = _analyzeSourceTrace(
        _fixtureTrace(unavailableWhileHeld: true, nextRangePositionMs: 205),
        [chunk],
        1.0);
    expect(recovered.errors, isEmpty);
    final late = _analyzeSourceTrace(
        _fixtureTrace(unavailableWhileHeld: true, nextRangePositionMs: 260),
        [chunk],
        1.0);
    expect(late.errors, contains(contains('offset=60.0ms')));
  });

  test('onset coverage detects skipped words across chunk boundaries', () {
    final chunks = [
      SourceTimingChunk(textStart: 0, textLength: 7, timings: const [
        SpokenWordTiming(
            textStart: 0,
            textEnd: 3,
            start: Duration(milliseconds: 100),
            end: Duration(milliseconds: 200)),
        SpokenWordTiming(
            textStart: 4,
            textEnd: 7,
            start: Duration(milliseconds: 200),
            end: Duration(milliseconds: 300)),
      ]),
      SourceTimingChunk(textStart: 7, textLength: 5, timings: const [
        SpokenWordTiming(
            textStart: 0,
            textEnd: 5,
            start: Duration.zero,
            end: Duration(milliseconds: 200)),
      ]),
    ];
    final result = _analyzeSourceTrace(
        _fixtureTrace(heldPositionMs: 50, heldIndex: 1), chunks, 1.0);
    expect(
        result.errors.where((error) =>
            error.contains('Missing transition for traversed onset')),
        hasLength(2));
  });

  test('a provider clear during active playback fails', () {
    final chunk =
        SourceTimingChunk(textStart: 0, textLength: 3, timings: const [
      SpokenWordTiming(
          textStart: 0,
          textEnd: 3,
          start: Duration(milliseconds: 100),
          end: Duration(milliseconds: 500)),
    ]);
    final result = _analyzeSourceTrace(
        _fixtureTrace(blackoutAndReappearance: true), [chunk], 1.0);
    expect(result.blackouts, 1);
    expect(
        result.errors, contains(contains('Highlight cleared during playback')));
  });

  test('trace loss and ambiguous or missing joins are rejected', () {
    final chunk =
        SourceTimingChunk(textStart: 0, textLength: 3, timings: const [
      SpokenWordTiming(
          textStart: 0,
          textEnd: 3,
          start: Duration(milliseconds: 100),
          end: Duration(milliseconds: 500)),
    ]);
    final valid = _analyzeSourceTrace(_fixtureTrace(), [chunk], 1.0);
    expect(valid.errors, isEmpty);
    expect(valid.samples.single.offsetMs, 5.0);
    final dropped =
        _analyzeSourceTrace(_fixtureTrace(dropped: 1), [chunk], 1.0);
    expect(dropped.errors, contains(contains('dropped 1 entries')));
    final ambiguous =
        _analyzeSourceTrace(_fixtureTrace(ambiguous: true), [chunk], 1.0);
    expect(ambiguous.errors, contains(contains('ambiguous trace join')));
    final missing =
        _analyzeSourceTrace(_fixtureTrace(missingSource: true), [chunk], 1.0);
    expect(missing.errors, contains(contains('trace join')));
  });

  test('tracking failures emit the captured trace without suppressing failure',
      () {
    final trace = _fixtureTrace(unavailableWhileHeld: true);
    final valid = _TraceResult()
      ..observed.addAll(const [
        TextRange(start: 0, end: 1),
        TextRange(start: 2, end: 3),
        TextRange(start: 4, end: 5),
        TextRange(start: 6, end: 7),
      ])
      ..samples.add(const _TraceSample(TextRange(start: 0, end: 1), 0, 5));
    final lines = <String>[];
    _expectTrackingResult(trace, valid, 1.0, log: lines.add);
    expect(lines, isEmpty);

    final invalid = _TraceResult()..errors.add('late highlight');
    expect(() => _expectTrackingResult(trace, invalid, 1.0, log: lines.add),
        throwsA(isA<TestFailure>()));
    expect(lines.first, contains('JRI_FLITE_TRACKING_FAILURE speed=1.0'));
    expect(lines, contains(contains('stage=source_unavailable')));
    expect(lines, contains(contains('reason=timeout')));

    lines.clear();
    final tooFew = _TraceResult();
    expect(() => _expectTrackingResult(trace, tooFew, 1.0, log: lines.add),
        throwsA(isA<TestFailure>()));
    expect(lines.first, contains('JRI_FLITE_TRACKING_FAILURE speed=1.0'));

    lines.clear();
    final lateMedian = _TraceResult()
      ..observed.addAll(valid.observed)
      ..samples.add(const _TraceSample(TextRange(start: 0, end: 1), 0, 25));
    expect(() => _expectTrackingResult(trace, lateMedian, 1.0, log: lines.add),
        throwsA(isA<TestFailure>()));
    expect(lines.first, contains('JRI_FLITE_TRACKING_FAILURE speed=1.0'));
    expect(lines, contains(contains('JRI_FLITE_TRACKING_SAMPLE')));
    expect(lines, contains(contains('offsetMs=25.0')));
  });

  testWidgets(
      'internal source-clock: real Flite playback follows source ranges and seeks',
      (tester) async {
    const text = 'A remarkable transformation needs careful attention. '
        'Some short words and extraordinary words have different durations. '
        'The next sentence is here to keep the recording playing.';
    final container = ProviderContainer();
    addTearDown(container.dispose);
    await tester.runAsync(() async {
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
      expect(seekable.length, greaterThanOrEqualTo(4),
          reason: 'This fixture should have several reported source groups');

      for (final word in [
        seekable[1],
        seekable[3],
        seekable.last,
        seekable[0]
      ]) {
        await _expectSourceSeek(container, handler, firstChunk, words, word, 0);
      }
      final onsetOnlyWords = seekable.where((word) =>
          !sourceTimingForWord(firstChunk, words[word])!.hasReliableEnd);
      if (onsetOnlyWords.isNotEmpty) {
        await _expectSourceSeek(
            container, handler, firstChunk, words, onsetOnlyWords.first, 0);
      }
      await _expectOnsetOnlySeek(
          container, handler, firstChunk, words, seekable.first);
      final groupedWord = _nonInitialGroupedWord(firstChunk, words);
      if (groupedWord != null) {
        await _expectSourceSeek(
            container, handler, firstChunk, words, groupedWord, 0);
      }
      await _expectMissingTimingRejected(
          container, handler, firstChunk, words, seekable[0]);

      for (final speed in [1.0, 1.5, 2.0]) {
        await handler.setPlaybackSpeed(speed);
        expect(handler.playbackState.value.speed, speed);
        final seekOffsets = <double>[];
        for (final word in [
          seekable[1],
          seekable[3],
          seekable.last,
          seekable[0]
        ]) {
          seekOffsets.add(await _expectSourceSeek(
              container, handler, firstChunk, words, word, 0));
        }
        _expectInternalClockMedian(seekOffsets, 'seek at ${speed}x');
        await _expectSourceSeek(
            container, handler, firstChunk, words, seekable.first, 0);
        final initialRange = container.read(currentSourceHighlightProvider);
        handler.enableHighlightTrace(capacity: 4096);
        late final HighlightTraceSnapshot trace;
        late final SourcePositionSnapshot endpoint;
        try {
          // Pause mid-word, never at a fixed delay. A fixed 2.6 s lands on
          // the 3.9 s onset at 1.5x, where marker delivery and the pause
          // race and the endpoint check fails by chance.
          await _playThenPauseMidWord(
              container, handler, firstChunk, initialRange, speed);
          // Audio plays until the pause takes effect, so the trace is read
          // after the paused endpoint, which bounds onset coverage.
          endpoint = await _waitForFreshSnapshot(handler);
          trace = handler.highlightTrace;
        } finally {
          handler.disableHighlightTrace();
          await handler.pause();
        }
        final result = _analyzeSourceTrace(trace, [firstChunk], speed,
            initialRange: initialRange, terminalSnapshot: endpoint);
        debugPrint(
            'JRI_FLITE_TRACKING_SPEED_${speed}X_WORDS=${result.observed.length} '
            'reappearances=${result.reappearances} blackouts=${result.blackouts} '
            'source_unavailable=${result.sourceUnavailable} source_gaps=${result.sourceGaps} startup_unavailable=${result.startupUnavailable} '
            'native_onsets=${trace.entries.where((entry) => entry.stage == 'native_onset').length} '
            'offsets_ms=${result.samples.map((sample) => sample.offsetMs.toStringAsFixed(1)).join(',')}');
        _expectTrackingResult(trace, result, speed);
      }
      await handler.hardStop();
      debugPrint('JRI_FLITE_FIDELITY_VALIDATED');

      final longText = List.filled(
        22,
        'A short phrase followed by a remarkably long expression.',
      ).join(' ');
      await speech.speak(longText);
      await handler.pause();
      _expectSourceOnly(container);
      final longWords = container.read(wordBoundariesProvider);
      final longChunks = container.read(sourceTimingChunksProvider);
      expect(longChunks.length, greaterThan(1));
      final expectedChunk = longChunks.length - 1;
      final deadline = DateTime.now().add(const Duration(seconds: 60));
      while (!handler.isWordChunkAvailable(expectedChunk) &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(handler.isWordChunkAvailable(expectedChunk), isTrue,
          reason: 'The later chunk must finish synthesizing');
      final targetChunk =
          container.read(sourceTimingChunksProvider)[expectedChunk];
      final laterWords = _seekableWords(targetChunk, longWords);
      expect(laterWords, isNotEmpty,
          reason: 'The later chunk must report a seekable source group');
      final lastWord = laterWords.last;
      await speech.seekToWord(lastWord).timeout(const Duration(seconds: 60));
      await _expectSeekResult(
          container, handler, targetChunk, longWords, lastWord, expectedChunk);
      _expectSourceOnly(container);

      final updatedFirstChunk =
          container.read(sourceTimingChunksProvider).first;
      final firstChunkWords = _seekableWords(updatedFirstChunk, longWords);
      expect(firstChunkWords.length, greaterThanOrEqualTo(2));
      await handler.setPlaybackSpeed(2.0);
      expect(handler.playbackState.value.speed, 2.0);
      await _expectSourceSeek(container, handler, updatedFirstChunk, longWords,
          firstChunkWords[firstChunkWords.length - 2], 0);
      final transitionChunk = container.read(sourceTimingChunksProvider)[1];
      final initialRange = container.read(currentSourceHighlightProvider);
      handler.enableHighlightTrace(capacity: 4096);
      late final HighlightTraceSnapshot transitionTrace;
      try {
        unawaited(handler.play());
        final transitionDeadline = Stopwatch()..start();
        while (!_hasChunkDelivery(handler.highlightTrace, transitionChunk) &&
            transitionDeadline.elapsed < const Duration(seconds: 8)) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        transitionTrace = handler.highlightTrace;
      } finally {
        handler.disableHighlightTrace();
        await handler.pause();
      }
      final endpoint = await _waitForFreshSnapshot(handler);
      final transition = _analyzeSourceTrace(
          transitionTrace, [updatedFirstChunk, transitionChunk], 2.0,
          initialRange: initialRange, terminalSnapshot: endpoint);
      debugPrint(
          'JRI_FLITE_TRANSITION_TRACE reappearances=${transition.reappearances} '
          'blackouts=${transition.blackouts} source_unavailable=${transition.sourceUnavailable} source_gaps=${transition.sourceGaps} '
          'startup_unavailable=${transition.startupUnavailable}');
      if (transition.errors.isNotEmpty) {
        _dumpTrace('JRI_FLITE_TRANSITION', transitionTrace, transition.errors);
      }
      expect(transition.errors, isEmpty, reason: transition.errors.join('\n'));
      expect(transition.samples.any((sample) => sample.chunkIndex == 1), isTrue,
          reason: 'The next chunk must display a reported source group');
      await handler.hardStop();
      debugPrint('JRI_FLITE_LATER_CHUNK_SEEK_VALIDATED');
      debugPrint('JRI_FLITE_CHUNK_TRANSITION_VALIDATED');
    });
  });
}

void _expectSourceOnly(ProviderContainer container) {
  expect(container.read(sourceHighlightManagedProvider), isTrue);
  expect(container.read(wordCuesProvider), isEmpty,
      reason: 'Source-managed playback must not create estimated cues');
  expect(container.read(wordTimelineFallbackDurationProvider), Duration.zero);
}

/// Starts playback and pauses halfway between two onsets.
///
/// The pause waits until the highlight reaches a word at least four onsets
/// after [startRange], so the tracking check still sees four transitions.
/// Among the next few words it picks the widest gap, which gives the
/// pause's own latency the most room before the next onset.
Future<void> _playThenPauseMidWord(
    ProviderContainer container,
    TtsAudioHandler handler,
    SourceTimingChunk chunk,
    TextRange? startRange,
    double speed) async {
  final onsets = <({TextRange range, Duration start})>[];
  for (final timing in chunk.timings) {
    final range = _sourceRange(chunk, timing);
    if (onsets.isNotEmpty && onsets.last.range == range) continue;
    onsets.add((range: range, start: timing.start));
  }
  final first = onsets.indexWhere((onset) => onset.range == startRange);
  expect(first, isNot(-1), reason: 'Playback must start on a timed word');
  Duration gap(int i) => onsets[i + 1].start - onsets[i].start;
  int? target;
  for (var i = first + 4; i < onsets.length - 1 && i < first + 8; i++) {
    if (target == null || gap(i) > gap(target)) target = i;
  }
  expect(target, isNotNull,
      reason: 'The first chunk needs at least six timed words after the start');
  final targetRange = onsets[target!].range;
  unawaited(handler.play());
  final waited = Stopwatch()..start();
  while (container.read(currentSourceHighlightProvider) != targetRange) {
    if (waited.elapsed > const Duration(seconds: 15)) {
      fail('Highlight never reached $targetRange at ${speed}x');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  await Future<void>.delayed(
      Duration(microseconds: (gap(target).inMicroseconds / 2 / speed).round()));
  await handler.pause();
}

void _dumpTrace(String tag, HighlightTraceSnapshot trace, List<String> errors) {
  for (final message in errors) {
    debugPrintSynchronously('${tag}_ERROR $message');
  }
  for (final entry in trace.entries) {
    debugPrintSynchronously('${tag}_TRACE '
        'seq=${entry.sequence} tUs=${entry.time.inMicroseconds} '
        'stage=${entry.stage} event=${entry.eventId} '
        'reason=${entry.reason} index=${entry.index} '
        'positionUs=${entry.position?.inMicroseconds} '
        'nativePlaying=${entry.nativePlaying} '
        'range=${entry.rangeStart}:${entry.rangeEnd}');
  }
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

HighlightTraceSnapshot _fixtureTrace({
  bool blackoutAndReappearance = false,
  bool unavailableWhileHeld = false,
  int? heldPositionMs,
  int heldIndex = 0,
  int? nextRangePositionMs,
  bool ambiguous = false,
  bool missingSource = false,
  int dropped = 0,
}) {
  final entries = <HighlightTraceEntry>[];
  var sequence = 0;
  void add(
    String stage, {
    int? eventId,
    String? reason,
    Duration? position,
    int index = 0,
    TextRange? previous,
    TextRange? range,
    bool? changed,
  }) {
    sequence++;
    entries.add(HighlightTraceEntry(
        sequence: sequence,
        stage: stage,
        time: Duration(microseconds: sequence),
        eventId: eventId,
        reason: reason,
        position: position,
        index: position == null ? null : index,
        nativePlaying: position == null ? null : true,
        previousStart: previous?.start,
        previousEnd: previous?.end,
        rangeStart: range?.start,
        rangeEnd: range?.end,
        changed: changed));
  }

  void addChange(
    int id, {
    required String sourceReason,
    Duration? position,
    TextRange? previous,
    TextRange? range,
    String completion = 'confirmed',
    bool omitSource = false,
  }) {
    if (!omitSource) {
      add('source_emission',
          eventId: id, reason: sourceReason, position: position);
    }
    add('highlight_update',
        eventId: id, previous: previous, range: range, changed: true);
    add('provider_delivery',
        eventId: id, reason: 'candidate', previous: previous, range: range);
    add('highlight_set_complete', eventId: id, reason: completion);
  }

  const range = TextRange(start: 0, end: 3);
  add('observer_attached');
  addChange(1,
      sourceReason: 'accepted',
      position: const Duration(milliseconds: 105),
      range: range,
      completion: ambiguous ? 'ambiguous' : 'confirmed',
      omitSource: missingSource);
  if (unavailableWhileHeld) {
    add('source_unavailable', eventId: 2, reason: 'timeout');
  }
  if (heldPositionMs != null) {
    add('source_emission',
        eventId: 4,
        reason: 'accepted',
        position: Duration(milliseconds: heldPositionMs),
        index: heldIndex);
    add('highlight_update',
        eventId: 4, previous: range, range: range, changed: false);
  }
  if (nextRangePositionMs != null) {
    addChange(5,
        sourceReason: 'accepted',
        previous: range,
        position: Duration(milliseconds: nextRangePositionMs),
        range: const TextRange(start: 4, end: 7));
  }
  if (blackoutAndReappearance) {
    addChange(2, sourceReason: 'timeout', previous: range);
    addChange(3,
        sourceReason: 'accepted',
        position: const Duration(milliseconds: 300),
        range: range);
  }
  return HighlightTraceSnapshot(entries, dropped, true);
}

class _TraceSample {
  const _TraceSample(this.range, this.chunkIndex, this.offsetMs);

  final TextRange range;
  final int chunkIndex;
  final double offsetMs;
}

class _TraceResult {
  final errors = <String>[];
  final observed = <TextRange>{};
  final samples = <_TraceSample>[];
  var reappearances = 0;
  var blackouts = 0;
  var sourceUnavailable = 0;
  var sourceGaps = 0;
  var startupUnavailable = 0;
}

void _expectTrackingResult(
    HighlightTraceSnapshot trace, _TraceResult result, double speed,
    {void Function(String)? log}) {
  try {
    expect(result.errors, isEmpty, reason: result.errors.join('\n'));
    expect(result.observed.length, greaterThanOrEqualTo(4),
        reason: 'Expected several source transitions at ${speed}x');
    _expectInternalClockMedian(
        result.samples.map((sample) => sample.offsetMs).toList(),
        'highlight at ${speed}x');
  } catch (error, stack) {
    final write = log ?? debugPrintSynchronously;
    write('JRI_FLITE_TRACKING_FAILURE speed=$speed dropped=${trace.dropped}');
    for (final line in '$error'.split('\n')) {
      write('JRI_FLITE_TRACKING_ERROR $line');
    }
    for (final message in result.errors) {
      write('JRI_FLITE_TRACKING_ANALYSIS_ERROR $message');
    }
    for (final sample in result.samples) {
      write('JRI_FLITE_TRACKING_SAMPLE chunk=${sample.chunkIndex} '
          'range=${sample.range.start}:${sample.range.end} '
          'offsetMs=${sample.offsetMs}');
    }
    for (final entry in trace.entries) {
      write('JRI_FLITE_TRACKING_TRACE '
          'seq=${entry.sequence} tUs=${entry.time.inMicroseconds} '
          'stage=${entry.stage} event=${entry.eventId} request=${entry.requestId} '
          'generation=${entry.generation} revision=${entry.revision} '
          'reason=${entry.reason} elapsedUs=${entry.elapsed?.inMicroseconds} '
          'index=${entry.index} positionUs=${entry.position?.inMicroseconds} '
          'nativePlaying=${entry.nativePlaying} '
          'range=${entry.rangeStart}:${entry.rangeEnd} '
          'previous=${entry.previousStart}:${entry.previousEnd} '
          'changed=${entry.changed} incomplete=${entry.incomplete}');
    }
    Error.throwWithStackTrace(error, stack);
  }
}

bool _hasChunkDelivery(HighlightTraceSnapshot trace, SourceTimingChunk chunk) {
  return trace.entries.any((entry) =>
      entry.stage == 'provider_delivery' &&
      entry.rangeStart != null &&
      entry.rangeEnd != null &&
      entry.rangeStart! >= chunk.textStart &&
      entry.rangeEnd! <= chunk.textStart + chunk.textLength);
}

_TraceResult _analyzeSourceTrace(
    HighlightTraceSnapshot trace, List<SourceTimingChunk> chunks, double speed,
    {TextRange? initialRange, SourcePositionSnapshot? terminalSnapshot}) {
  final result = _TraceResult();
  if (!trace.enabled) result.errors.add('Highlight trace was not enabled');
  if (trace.dropped != 0) {
    result.errors.add('Highlight trace dropped ${trace.dropped} entries');
  }
  if (!trace.entries.any((entry) => entry.stage == 'observer_attached')) {
    result.errors.add('Highlight trace observer did not attach');
  }

  final byStage = <String, Map<int, List<HighlightTraceEntry>>>{};
  var activePlayback = false;
  var previousSequence = -1;
  Duration? previousTime;
  for (final entry in trace.entries) {
    if (entry.sequence <= previousSequence ||
        (previousTime != null && entry.time < previousTime)) {
      result.errors.add('Highlight trace entries are out of order');
    }
    previousSequence = entry.sequence;
    previousTime = entry.time;
    if (entry.eventId != null) {
      byStage
          .putIfAbsent(entry.stage, () => {})
          .putIfAbsent(entry.eventId!, () => [])
          .add(entry);
    }
    if (entry.stage == 'source_unavailable') {
      if (entry.eventId == null ||
          entry.incomplete == true ||
          entry.reason == 'trace_started_mid_request') {
        result.errors
            .add('Incomplete source trace at sequence ${entry.sequence}');
      }
      if (activePlayback) {
        result.sourceUnavailable++;
      } else {
        result.startupUnavailable++;
      }
      continue;
    }
    if (entry.stage == 'provider_delivery' &&
        activePlayback &&
        entry.rangeStart == null &&
        entry.rangeEnd == null) {
      result.blackouts++;
      result.errors
          .add('Highlight cleared during playback: event=${entry.eventId}');
    }
    if (entry.stage != 'source_emission') continue;
    if (entry.eventId == null ||
        entry.incomplete == true ||
        entry.reason == 'trace_started_mid_request') {
      result.errors
          .add('Incomplete source trace at sequence ${entry.sequence}');
    }
    if (entry.position != null && entry.nativePlaying == true) {
      activePlayback = true;
    } else if (entry.position == null) {
      if (activePlayback) {
        result.sourceUnavailable++;
      } else {
        result.startupUnavailable++;
      }
    }
  }

  List<HighlightTraceEntry> entries(String stage, int id) =>
      byStage[stage]?[id] ?? const [];
  for (final entry in trace.entries.where(
      (entry) => entry.stage == 'highlight_update' && entry.changed == true)) {
    final id = entry.eventId;
    if (id == null ||
        entries('provider_delivery', id).length != 1 ||
        entries('highlight_set_complete', id).length != 1) {
      result.errors.add(
          'Unattributed or missing provider delivery at sequence ${entry.sequence}');
    }
  }

  final seen = <TextRange>{if (initialRange != null) initialRange};
  final confirmed = <({int chunk, TextRange range, int sourceSequence})>[];
  for (final delivery
      in trace.entries.where((entry) => entry.stage == 'provider_delivery')) {
    final id = delivery.eventId;
    if (id == null || delivery.reason != 'candidate') {
      result.errors.add(
          'Unattributed provider delivery at sequence ${delivery.sequence}');
      continue;
    }
    final sources = entries('source_emission', id);
    final updates = entries('highlight_update', id);
    final completions = entries('highlight_set_complete', id);
    if (sources.length != 1 ||
        updates.length != 1 ||
        completions.length != 1 ||
        completions.single.reason != 'confirmed') {
      result.errors
          .add('Missing, duplicate, or ambiguous trace join for event $id');
      continue;
    }
    final source = sources.single;
    final update = updates.single;
    final completion = completions.single;
    if (!(source.sequence < update.sequence &&
            update.sequence < delivery.sequence &&
            delivery.sequence < completion.sequence) ||
        update.changed != true ||
        update.rangeStart != delivery.rangeStart ||
        update.rangeEnd != delivery.rangeEnd ||
        update.previousStart != delivery.previousStart ||
        update.previousEnd != delivery.previousEnd) {
      result.errors.add('Inconsistent trace join for event $id');
      continue;
    }
    if ((delivery.rangeStart == null) != (delivery.rangeEnd == null) ||
        (source.position == null) != (source.index == null)) {
      result.errors.add('Malformed range or snapshot for event $id');
      continue;
    }
    final position = source.position;
    final index = source.index;
    if (position == null || index == null) {
      if (source.reason == 'accepted') {
        result.errors.add('Accepted source has no snapshot for event $id');
      }
      if (delivery.rangeStart != null) {
        result.errors
            .add('Highlight without a native source snapshot for event $id');
      }
      continue;
    }
    if (source.reason != 'accepted' || index < 0 || index >= chunks.length) {
      result.errors.add('Invalid source snapshot for event $id');
      continue;
    }
    final chunk = chunks[index];
    final expected = sourceRangeAtOrBeforePosition(chunk, position);
    if (delivery.rangeStart == null) {
      if (expected != null) {
        result.errors.add('Unexpected clear for event $id');
      } else {
        result.sourceGaps++;
      }
      continue;
    }
    final range =
        TextRange(start: delivery.rangeStart!, end: delivery.rangeEnd!);
    final timing = _timingForRange(chunk, range);
    if (expected != range || timing == null) {
      result.errors.add('Unreported source range $range for event $id');
      continue;
    }
    if (delivery.previousStart == null && seen.contains(range)) {
      result.reappearances++;
    }
    seen.add(range);
    result.observed.add(range);
    confirmed
        .add((chunk: index, range: range, sourceSequence: source.sequence));
    // A native onset reports the player position when ExoPlayer handled it;
    // its measured delivery to Dart is part of the highlight delay.
    final onsetDelivery = entries('native_onset', id);
    final deliveryMs = onsetDelivery.length == 1
        ? (onsetDelivery.single.elapsed?.inMicroseconds ?? 0) / 1000
        : 0.0;
    final offset =
        _sourceClockWallOffsetMs(position - timing.start, speed) + deliveryMs;
    result.samples.add(_TraceSample(range, index, offset));
    if (!_withinInternalClockWindow(offset)) {
      result.errors.add(
          'speed=$speed event=$id range=$range internal clock offset=${offset}ms');
    }
  }
  ({int chunk, Duration position, int sequence})? previous;
  if (initialRange != null) {
    final anchors = <({int chunk, SpokenWordTiming timing})>[
      for (var i = 0; i < chunks.length; i++)
        for (final timing in chunks[i].timings)
          if (_sourceRange(chunks[i], timing) == initialRange)
            (chunk: i, timing: timing),
    ];
    if (anchors.length != 1) {
      result.errors
          .add('Initial highlight has missing or ambiguous source timing');
    } else {
      previous = (
        chunk: anchors.single.chunk,
        position: anchors.single.timing.start,
        sequence: -1
      );
    }
  }
  void coverThrough(int index, Duration position, int sequence, String label) {
    final before = previous;
    if (index < 0 || index >= chunks.length || position.isNegative) {
      result.errors.add('Invalid player position for onset coverage at $label');
      return;
    }
    if (before != null) {
      if (index < before.chunk ||
          (index == before.chunk && position < before.position)) {
        result.errors.add(
            'Player clock discontinuity prevents onset coverage at $label');
      } else {
        for (var i = before.chunk; i <= index; i++) {
          for (final timing in chunks[i].timings) {
            final afterPrevious =
                i > before.chunk || timing.start > before.position;
            final atOrBeforeCurrent = i < index || timing.start <= position;
            if (!afterPrevious || !atOrBeforeCurrent) continue;
            final range = _sourceRange(chunks[i], timing);
            if (!confirmed.any((delivery) =>
                delivery.chunk == i &&
                delivery.range == range &&
                delivery.sourceSequence > before.sequence)) {
              result.errors.add('Missing transition for traversed onset: '
                  'chunk=$i range=$range onset=${timing.start.inMicroseconds}us '
                  'through $label');
            }
          }
        }
      }
    }
    previous = (chunk: index, position: position, sequence: sequence);
  }

  for (final source in trace.entries.where((entry) =>
      entry.stage == 'source_emission' &&
      entry.reason == 'accepted' &&
      entry.nativePlaying == true)) {
    final index = source.index;
    final position = source.position;
    if (source.eventId == null || index == null || position == null) {
      result.errors.add(
          'Invalid active source observation at sequence ${source.sequence}');
      continue;
    }
    coverThrough(index, position, source.sequence, 'event=${source.eventId}');
  }
  if (terminalSnapshot != null) {
    if (previous == null) {
      result.errors.add('No starting position for endpoint onset coverage');
    } else {
      // This paused follow-up bounds coverage; it never supplies transition timing.
      coverThrough(terminalSnapshot.index, terminalSnapshot.position,
          previousSequence + 1, 'paused endpoint');
    }
  }
  return result;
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

SpokenWordTiming? _timingForRange(SourceTimingChunk chunk, TextRange range) {
  for (final timing in chunk.timings) {
    if (_sourceRange(chunk, timing) == range) {
      return timing;
    }
  }
  return null;
}

Future<double> _expectSourceSeek(
    ProviderContainer container,
    TtsAudioHandler handler,
    SourceTimingChunk chunk,
    List<TextWordBoundary> words,
    int word,
    int chunkIndex) async {
  final timing = sourceTimingForWord(chunk, words[word])!;
  return _traceSourceSeek(handler, timing, chunkIndex, () async {
    await container.read(ttsServiceProvider).seekToWord(word);
    return _expectSeekResult(
        container, handler, chunk, words, word, chunkIndex);
  });
}

Future<T> _traceSourceSeek<T>(TtsAudioHandler handler, SpokenWordTiming timing,
    int chunkIndex, Future<T> Function() action) async {
  handler.enableSnapshotDiagnostics(true);
  handler.enableHighlightTrace(capacity: 512);
  try {
    return await action();
  } catch (error, stack) {
    final trace = handler.highlightTrace;
    final counters = handler.snapshotDiagnostics;
    final diagnostic = await handler.readSourcePositionSnapshot();
    Duration? target;
    try {
      target = handler.sourceSeekPosition(timing.start, timing.end);
    } catch (_) {
      // Preserve the original test failure if the target itself was invalid.
    }
    debugPrintSynchronously('JRI_FLITE_SEEK_FAILURE '
        'index=$chunkIndex startUs=${timing.start.inMicroseconds} '
        'boundUs=${timing.end.inMicroseconds} reliableEnd=${timing.hasReliableEnd} '
        'targetUs=${target?.inMicroseconds} '
        'diagnosticIndex=${diagnostic?.index} '
        'diagnosticPositionUs=${diagnostic?.position.inMicroseconds} '
        'playing=${handler.playbackState.value.playing} '
        'processing=${handler.playbackState.value.processingState} '
        'dropped=${trace.dropped} counters=$counters');
    for (final entry in trace.entries) {
      debugPrintSynchronously('JRI_FLITE_SEEK_TRACE '
          'seq=${entry.sequence} tUs=${entry.time.inMicroseconds} '
          'stage=${entry.stage} event=${entry.eventId} request=${entry.requestId} '
          'generation=${entry.generation} revision=${entry.revision} '
          'reason=${entry.reason} elapsedUs=${entry.elapsed?.inMicroseconds} '
          'index=${entry.index} positionUs=${entry.position?.inMicroseconds} '
          'nativePlaying=${entry.nativePlaying} '
          'range=${entry.rangeStart}:${entry.rangeEnd} '
          'previous=${entry.previousStart}:${entry.previousEnd} '
          'changed=${entry.changed} incomplete=${entry.incomplete}');
    }
    Error.throwWithStackTrace(error, stack);
  } finally {
    handler.disableHighlightTrace();
    handler.enableSnapshotDiagnostics(false);
  }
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
      reason: 'The highlight must reflect the available source interval');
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
    await _traceSourceSeek(handler, onsetOnly, 0, () async {
      await container.read(ttsServiceProvider).seekToWord(word);
      await _expectSeekResult(container, handler, testChunk, words, word, 0);
    });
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
  expect(remaining, isNotEmpty);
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
