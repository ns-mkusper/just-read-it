import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:just_read_it/services/audio_handler.dart';
import 'package:just_read_it/services/markdown_document.dart';
import 'package:just_read_it/services/markdown_reading_preference.dart';
import 'package:just_read_it/services/model_repository.dart';
import 'package:just_read_it/services/text_analysis.dart';
import 'package:just_read_it/services/tts_service.dart';
import 'package:just_read_it/ui/player_screen.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';

const _source = '# Golden remarkable heading words\n\n'
    'Explore [hel**lo** guide](https://example.test/path) together.\n\n'
    '- First apple entry\n'
    '- Second berry entry';
const _projection = 'Golden remarkable heading words\n'
    'Explore hello guide together.\n'
    'First apple entry\n'
    'Second berry entry';

void registerMarkdownTraceTests() {
  test('Markdown fixture has independent speech and display expectations', () {
    final document = MarkdownDocument.parse(_source);
    expect(document.speech, _projection);
    expect(document.displayText, _projection);
    expect(document.blocks.map((b) => b.kind), [
      MarkdownBlockKind.heading,
      MarkdownBlockKind.paragraph,
      MarkdownBlockKind.listItem,
      MarkdownBlockKind.listItem,
    ]);
    final hello = document.speech.indexOf('hello');
    expect(document.displayRangesForSpeech(MarkdownRange(hello, hello + 5)), [
      MarkdownRange(hello, hello + 3),
      MarkdownRange(hello + 3, hello + 5),
    ]);
    expect(document.styles.map((style) => style.kind),
        containsAll([MarkdownStyleKind.heading, MarkdownStyleKind.link]));
  });

  test('trace capacity is supported without dropping records', () {
    final handler = TtsAudioHandler(player: _TracePlayer());
    handler.enableHighlightTrace(capacity: 10000);
    expect(handler.highlightTrace.enabled, isTrue);
    expect(handler.highlightTrace.dropped, 0);
    handler.disableHighlightTrace();
  });

  test('offline attribution requires ordered, unique, confirmed joins', () {
    final source = _entry(1, 'source_emission', id: 1, reason: 'accepted');
    final marker = _entry(2, 'test_markdown_delivery', reason: 'observation:0');
    final update = _entry(3, 'highlight_update', id: 1);
    final delivery = _entry(4, 'provider_delivery', id: 1, reason: 'candidate');
    final complete =
        _entry(5, 'highlight_set_complete', id: 1, reason: 'confirmed');
    final entries = [source, marker, update, delivery, complete];
    final observation = _MappedObservation(0, 7, const [], const []);
    ({List<_ResolvedMapped> resolved, List<String> errors}) resolve(
            List<HighlightTraceEntry> values,
            {List<_MappedObservation>? observed,
            int dropped = 0,
            bool enabled = true}) =>
        _resolveMapped(HighlightTraceSnapshot(values, dropped, enabled),
            observed ?? [observation], 7);

    final valid = resolve(entries);
    expect(valid.errors, isEmpty);
    expect(valid.resolved.single.source.eventId, 1);
    expect(valid.resolved.single.marker.sequence, 2);
    expect(resolve([source, marker, update, delivery]).errors, isNotEmpty);
    expect(resolve([source, marker, marker, update, delivery, complete]).errors,
        isNotEmpty);
    expect(
        resolve([
          source,
          marker,
          update,
          delivery,
          _entry(5, 'highlight_set_complete', id: 1, reason: 'ambiguous')
        ]).errors,
        isNotEmpty);
    expect(resolve([marker, source, update, delivery, complete]).errors,
        isNotEmpty);
    expect(
        resolve([
          source,
          _entry(2, 'test_post_frame'),
          marker,
          update,
          delivery,
          complete
        ]).errors,
        isNotEmpty);
    expect(
        resolve([
          source,
          _entry(2, 'test_markdown_delivery', reason: 'observation:1'),
          update,
          delivery,
          complete
        ]).errors,
        isNotEmpty);
    expect(
        resolve(entries,
            observed: [_MappedObservation(0, 8, const [], const [])]).errors,
        isNotEmpty);
    expect(resolve(entries, observed: []).errors, isNotEmpty);
    expect(resolve(entries, dropped: 1).errors, isNotEmpty);
    expect(resolve(entries, enabled: false).errors, isNotEmpty);
    expect(
        resolve([
          source,
          _entry(2, 'source_emission', id: 9, reason: 'accepted'),
          _entry(3, 'test_markdown_delivery', reason: 'observation:0'),
          _entry(4, 'highlight_update', id: 1),
          _entry(5, 'provider_delivery', id: 1, reason: 'candidate'),
          _entry(6, 'highlight_set_complete', id: 1, reason: 'confirmed'),
        ]).errors,
        isNotEmpty,
        reason: 'A later snapshot cannot stand in for the triggering source');
    expect(
        resolve([
          source,
          _entry(2, 'test_markdown_delivery', id: 1, reason: 'observation:0'),
          update,
          delivery,
          complete,
        ]).errors,
        isNotEmpty,
        reason: 'A marker must not supply its own unverified event ID');
    final source2 = _entry(6, 'source_emission', id: 2, reason: 'accepted');
    final marker2 =
        _entry(7, 'test_markdown_delivery', reason: 'observation:1');
    final entries2 = [
      ...entries,
      source2,
      marker2,
      _entry(8, 'highlight_update', id: 2),
      _entry(9, 'provider_delivery', id: 2, reason: 'candidate'),
      _entry(10, 'highlight_set_complete', id: 2, reason: 'confirmed'),
    ];
    final observation2 = _MappedObservation(1, 7, const [], const []);
    final two = resolve(entries2, observed: [observation, observation2]);
    expect(two.errors, isEmpty);
    expect(two.resolved.map((item) => item.source.eventId), [1, 2]);
    expect(resolve(entries2, observed: [observation2, observation]).errors,
        isNotEmpty);
    expect(resolve(entries2, observed: [observation, observation]).errors,
        isNotEmpty);
    expect(
        resolve([
          _entry(1, 'source_emission',
              id: 1, reason: 'trace_started_mid_request'),
          marker,
          update,
          delivery,
          complete
        ]).errors,
        isNotEmpty);
    expect(
        resolve([
          source,
          marker,
          update,
          delivery,
          complete,
          _entry(6, 'source_emission', id: 1, reason: 'accepted')
        ]).errors,
        isNotEmpty);
  });

  testWidgets('mapped provider callback joins the actual triggering source',
      (tester) async {
    final document = MarkdownDocument.parse('one two');
    final player = _TracePlayer();
    final handler =
        TtsAudioHandler(player: player, monotonicNow: () => Duration.zero)
          ..enableHighlightTrace(capacity: 128);
    final container = ProviderContainer(overrides: [
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    final observations = <_MappedObservation>[];
    final subscription = _listenMapped(container, handler, observations);
    final frames = _PassiveFrameObserver(handler)..start();
    final speech = container.read(ttsServiceProvider) as TtsService;
    speech.attachSourceTimelineForTesting(
      text: document.speech,
      chunks: [document.speech],
      durations: const [Duration(seconds: 1)],
      timings: const [
        [
          SpokenWordTiming(
              textStart: 0,
              textEnd: 3,
              start: Duration(milliseconds: 100),
              end: Duration(milliseconds: 300)),
          SpokenWordTiming(
              textStart: 4,
              textEnd: 7,
              start: Duration(milliseconds: 300),
              end: Duration(milliseconds: 600))
        ]
      ],
      handler: handler,
      markdown: document,
    );
    await tester.pump();
    frames.stop();
    expect(
        handler.highlightTrace.entries
            .any((entry) => entry.stage == 'test_post_frame'),
        isTrue);
    expect(observations, hasLength(1));
    expect(observations.single.current, [const TextRange(start: 0, end: 3)]);
    final trace = handler.highlightTrace;
    final session = handler.highlightTraceSession!;
    final resolution = _resolveMapped(trace, observations, session);
    expect(resolution.errors, isEmpty);
    final resolved = resolution.resolved.single;
    expect(
        _joinErrors(trace.entries, resolved.source.eventId!, resolved.marker),
        isEmpty);
    final source = resolved.source;
    expect(_snapshotErrors(handler.highlightTrace.entries, source), isEmpty);
    final read = handler.highlightTrace.entries.singleWhere((entry) =>
        entry.stage == 'read_check' && entry.eventId == source.eventId);
    final expired = HighlightTraceEntry(
        sequence: read.sequence,
        stage: read.stage,
        time: read.time,
        eventId: read.eventId,
        requestId: read.requestId,
        generation: read.generation,
        revision: read.revision,
        reason: 'accepted',
        elapsed: const Duration(microseconds: 10001));
    final staleTrace = [
      for (final entry in handler.highlightTrace.entries)
        if (identical(entry, read)) expired else entry
    ];
    expect(_snapshotErrors(staleTrace, source), isNotEmpty);
    expect(
        _snapshotErrors(
            handler.highlightTrace.entries
                .where((entry) => !identical(entry, read))
                .toList(),
            source),
        isNotEmpty);
    final encoded = jsonEncode(_traceReport(trace, observations, session));
    expect(encoded, contains('test_post_frame'));
    expect(encoded, contains('eventId'));
    final chunks = container.read(sourceTimingChunksProvider);
    final windows = [const _SpeechWindow(Duration.zero, Duration(seconds: 1))];
    const initial = TextRange(start: 0, end: 3);
    final valid = _analyze(trace, observations, handler.highlightTraceSession!,
        document, chunks, windows,
        initial: initial,
        endpoint: (position: const Duration(milliseconds: 100), index: 0),
        speed: 1.0);
    expect(valid.errors, isEmpty);
    final lateSource = HighlightTraceEntry(
      sequence: source.sequence,
      stage: source.stage,
      time: source.time,
      eventId: source.eventId,
      requestId: source.requestId,
      generation: source.generation,
      revision: source.revision,
      reason: source.reason,
      position: const Duration(microseconds: 150001),
      index: source.index,
      nativePlaying: source.nativePlaying,
    );
    final late = _analyze(
        HighlightTraceSnapshot([
          for (final entry in trace.entries)
            if (identical(entry, source)) lateSource else entry
        ], 0, true),
        observations,
        session,
        document,
        chunks,
        windows,
        initial: initial,
        endpoint: (position: const Duration(microseconds: 150001), index: 0),
        speed: 1.0);
    expect(late.errors, contains(contains('internal offset 50.001ms')));
    final missed = _analyze(trace, observations, handler.highlightTraceSession!,
        document, chunks, windows,
        initial: initial,
        endpoint: (position: const Duration(milliseconds: 350), index: 0),
        speed: 1.0);
    expect(missed.errors, contains(contains('Missing mapped transition')));
    final altered = _MappedObservation(
        observations.single.ordinal,
        observations.single.session,
        observations.single.previous,
        [const TextRange(start: 4, end: 7)]);
    final mismatch = _analyze(trace, [altered], handler.highlightTraceSession!,
        document, chunks, windows,
        initial: initial,
        endpoint: (position: const Duration(milliseconds: 100), index: 0),
        speed: 1.0);
    expect(mismatch.errors, contains(contains('Mapped ranges do not match')));
    final dropped = _analyze(HighlightTraceSnapshot(trace.entries, 1, true),
        observations, handler.highlightTraceSession!, document, chunks, windows,
        initial: initial,
        endpoint: (position: const Duration(milliseconds: 100), index: 0),
        speed: 1.0);
    expect(dropped.errors, contains(contains('dropped 1')));
    final unavailable = HighlightTraceEntry(
        sequence: trace.entries.last.sequence + 1,
        stage: 'source_unavailable',
        time: trace.entries.last.time,
        eventId: 999,
        reason: 'timeout');
    final held = _analyze(
        HighlightTraceSnapshot([...trace.entries, unavailable], 0, true),
        observations,
        handler.highlightTraceSession!,
        document,
        chunks,
        windows,
        initial: initial,
        endpoint: (position: const Duration(milliseconds: 100), index: 0),
        speed: 1.0);
    expect(held.errors, isEmpty);
    expect(held.unavailable, 1);
    var next = unavailable.sequence;
    HighlightTraceEntry part(String stage,
            {int id = 1000,
            String? reason,
            Duration? elapsed,
            Duration? position,
            int? index,
            bool? playing,
            bool? changed,
            int? rangeStart,
            int? rangeEnd,
            int? previousStart,
            int? previousEnd}) =>
        HighlightTraceEntry(
            sequence: ++next,
            stage: stage,
            time: trace.entries.last.time,
            eventId: id,
            requestId: source.requestId! + id - 999,
            generation: source.generation,
            revision: source.revision,
            reason: reason,
            elapsed: elapsed,
            position: position,
            index: index,
            nativePlaying: playing,
            changed: changed,
            rangeStart: rangeStart,
            rangeEnd: rangeEnd,
            previousStart: previousStart,
            previousEnd: previousEnd);
    final start = part('request_start');
    final readCheck =
        part('read_check', reason: 'accepted', elapsed: Duration.zero);
    final deliveryCheck =
        part('delivery_check', reason: 'accepted', elapsed: Duration.zero);
    final nextSource = part('source_emission',
        reason: 'accepted',
        position: const Duration(milliseconds: 200),
        index: 0,
        playing: true);
    final marker = HighlightTraceEntry(
        sequence: ++next,
        stage: 'test_markdown_delivery',
        time: trace.entries.last.time,
        reason: 'observation:1');
    final update = part('highlight_update',
        changed: true, previousStart: 0, previousEnd: 3);
    final delivery = part('provider_delivery',
        reason: 'candidate', previousStart: 0, previousEnd: 3);
    final complete = part('highlight_set_complete', reason: 'confirmed');
    final clearEntries = [
      ...trace.entries,
      unavailable,
      start,
      readCheck,
      deliveryCheck,
      nextSource,
      marker,
      update,
      delivery,
      complete
    ];
    final clearObservations = [
      ...observations,
      _MappedObservation(1, session, [initial], const [])
    ];
    final clear = _analyze(
        HighlightTraceSnapshot(clearEntries, 0, true),
        clearObservations,
        handler.highlightTraceSession!,
        document,
        chunks,
        windows,
        initial: initial,
        endpoint: (position: const Duration(milliseconds: 200), index: 0),
        speed: 1.0);
    expect(clear.blackouts, 1);
    expect(clear.errors, contains(contains('Highlight cleared during speech')));
    final resumedStart = part('request_start', id: 1001);
    final resumedRead = part('read_check',
        id: 1001, reason: 'accepted', elapsed: Duration.zero);
    final resumedDeliveryCheck = part('delivery_check',
        id: 1001, reason: 'accepted', elapsed: Duration.zero);
    final resumedSource = part('source_emission',
        id: 1001,
        reason: 'accepted',
        position: const Duration(milliseconds: 250),
        index: 0,
        playing: true);
    final resumedMarker = HighlightTraceEntry(
        sequence: ++next,
        stage: 'test_markdown_delivery',
        time: trace.entries.last.time,
        reason: 'observation:2');
    final resumedUpdate = part('highlight_update',
        id: 1001, changed: true, rangeStart: 0, rangeEnd: 3);
    final resumedDelivery = part('provider_delivery',
        id: 1001, reason: 'candidate', rangeStart: 0, rangeEnd: 3);
    final resumedComplete =
        part('highlight_set_complete', id: 1001, reason: 'confirmed');
    final reappeared = _analyze(
        HighlightTraceSnapshot([
          ...clearEntries,
          resumedStart,
          resumedRead,
          resumedDeliveryCheck,
          resumedSource,
          resumedMarker,
          resumedUpdate,
          resumedDelivery,
          resumedComplete
        ], 0, true),
        [
          ...clearObservations,
          _MappedObservation(2, session, const [], [initial])
        ],
        session,
        document,
        chunks,
        windows,
        initial: initial,
        endpoint: (position: const Duration(milliseconds: 250), index: 0),
        speed: 1.0);
    expect(reappeared.reappearances, clear.reappearances + 1);
    expect(reappeared.blackouts, 1);
    expect(reappeared.errors,
        contains(contains('Highlight cleared during speech')));
    subscription.close();
    container.dispose();
    await tester.pump();
  });

  test('native onset sources need one earlier onset, not a poll request', () {
    HighlightTraceEntry entry(int sequence, String stage, Duration elapsed) =>
        HighlightTraceEntry(
            sequence: sequence,
            stage: stage,
            time: Duration.zero,
            eventId: 7,
            reason: stage == 'source_emission' ? 'accepted' : null,
            elapsed: elapsed,
            position: const Duration(milliseconds: 100),
            index: 0);
    const delay = Duration(milliseconds: 2);
    final onset = entry(1, 'native_onset', delay);
    final source = entry(2, 'source_emission', delay);
    expect(_snapshotErrors([onset, source], source), isEmpty);
    expect(_snapshotErrors([source], source), isNotEmpty);
    expect(_snapshotErrors([onset, onset, source], source), isNotEmpty);
    expect(
        _snapshotErrors([entry(3, 'native_onset', delay), source], source),
        isNotEmpty);
    expect(
        _snapshotErrors([entry(1, 'native_onset', Duration.zero), source],
            source),
        isNotEmpty);
  });

  test('silence windows use WAV frame boundaries', () {
    final wav = _fixtureWav(sampleRate: 1000, frames: 1000);
    final window = _windowFromWav(wav,
        before: const Duration(milliseconds: 100),
        after: const Duration(milliseconds: 200));
    expect(window.start, const Duration(milliseconds: 100));
    expect(window.end, const Duration(milliseconds: 800));
    wav[44] = 1;
    expect(
        () => _windowFromWav(wav,
            before: const Duration(milliseconds: 100),
            after: const Duration(milliseconds: 200)),
        throwsFormatException);
    expect(
        () => _windowFromWav(Uint8List(4),
            before: Duration.zero, after: Duration.zero),
        throwsFormatException);
  });
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  registerMarkdownTraceTests();

  testWidgets('Markdown Flite mapped transitions and heading/link seeks',
      (tester) async {
    await tester.runAsync(() async {
      final deadline = Stopwatch()..start();
      while ((tester.view.physicalSize.width <= 0 ||
              tester.view.physicalSize.height <= 0) &&
          deadline.elapsed < const Duration(seconds: 10)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    });
    expect(tester.view.physicalSize.width, greaterThan(0));
    expect(tester.view.physicalSize.height, greaterThan(0));
    WidgetController.hitTestWarningShouldBeFatal = true;
    addTearDown(() => WidgetController.hitTestWarningShouldBeFatal = false);

    final prefDir = await tester.runAsync(
        () => Directory.systemTemp.createTemp('jri_markdown_timing_'));
    expect(prefDir, isNotNull);
    final container = ProviderContainer(overrides: [
      markdownReadingPreferenceRepositoryProvider.overrideWithValue(
          MarkdownReadingPreferenceRepository(
              directory: Future.value(prefDir!))),
    ]);
    TtsAudioHandler? activeHandler;
    var stopped = false;
    addTearDown(() async {
      try {
        if (!stopped && activeHandler != null) await activeHandler!.hardStop();
      } finally {
        container.dispose();
        if (await prefDir.exists()) await prefDir.delete(recursive: true);
      }
    });
    await tester.runAsync(() async {
      await container.read(markdownReadingModeProvider.notifier).ready;
      await container
          .read(markdownReadingModeProvider.notifier)
          .setMode(MarkdownReadingMode.formatted);
      container.read(ttsConfigProvider.notifier).selectVoice(
          const VoiceSelection(
              id: 'flite-classic',
              displayName: 'Flite',
              backend: TtsEngineBackend.fliteClassic));
    });
    final temporary = await tester.runAsync(getTemporaryDirectory);
    expect(temporary, isNotNull);
    final existing = temporary!
        .listSync()
        .whereType<File>()
        .map((file) => file.path)
        .toSet();
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: PlayerScreen(text: _source)),
    ));

    final prepared = await tester.runAsync(() async {
      final handler = await container.read(audioHandlerProvider);
      activeHandler = handler;
      final deadline = Stopwatch()..start();
      while ((container.read(markdownSessionProvider) == null ||
              container.read(sourceTimingChunksProvider).isEmpty ||
              container.read(wordChunkDurationsProvider).isEmpty ||
              !handler.isSourceReady) &&
          deadline.elapsed < const Duration(seconds: 60)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(container.read(markdownSessionProvider), isNotNull,
          reason: 'Formatted Markdown session must initialize');
      expect(handler.isSourceReady, isTrue,
          reason: 'The first audio source must become ready');
      final document = container.read(markdownSessionProvider)!;
      expect(document.speech, _projection);
      expect(document.displayText, _projection);
      await handler.pause();
      final planned = buildMarkdownAudioSegments(document);
      expect(planned.length, greaterThanOrEqualTo(4));
      while ((!handler.isWordChunkAvailable(planned.length - 1) ||
              container.read(wordChunkDurationsProvider).length !=
                  planned.length) &&
          deadline.elapsed < const Duration(seconds: 90)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(handler.isWordChunkAvailable(planned.length - 1), isTrue,
          reason: 'Every audio segment must be buffered');
      expect(container.read(wordChunkDurationsProvider),
          hasLength(planned.length));
      await handler.pause();
      final chunks = container.read(sourceTimingChunksProvider);
      expect(chunks, hasLength(planned.length));
      expect(chunks.every((chunk) => chunk.timings.isNotEmpty), isTrue,
          reason: 'Every fixture segment needs real Flite source timings');
      expect(container.read(sourceHighlightManagedProvider), isTrue);
      expect(container.read(wordCuesProvider), isEmpty);
      expect(
          container.read(wordTimelineFallbackDurationProvider), Duration.zero);
      final windows = await _readWindows(temporary, existing, planned);
      for (var i = 0; i < chunks.length; i++) {
        for (final timing in chunks[i].timings) {
          expect(
              timing.start >= windows[i].start && timing.end <= windows[i].end,
              isTrue,
              reason: 'Source timing must lie within the actual speech window');
        }
      }
      return (
        handler: handler,
        document: document,
        chunks: chunks,
        windows: windows
      );
    });
    if (prepared == null) return;
    final handler = prepared.handler;
    final document = prepared.document;
    final chunks = prepared.chunks;
    final windows = prepared.windows;
    await tester.pump();
    expect(find.byKey(const Key('player.markdown.text')), findsOneWidget);
    final paragraph = tester.renderObject<RenderParagraph>(
        find.byKey(const Key('player.highlight.rich_text')));
    expect(paragraph.text.toPlainText(), document.displayText);

    final speech = container.read(ttsServiceProvider);
    final words = container.read(wordBoundariesProvider);
    final firstRange = _rangeFor(chunks.first, chunks.first.timings.first);
    final firstWord = firstWordForSourceRange(firstRange, words);
    expect(firstWord, isNotNull);
    final observations = <_MappedObservation>[];
    final subscription = _listenMapped(container, handler, observations);
    addTearDown(subscription.close);
    final phaseReports = <String, Object?>{};
    binding.reportData ??= <String, dynamic>{};
    binding.reportData!['markdownFliteTiming'] = {
      'fixtureSource': _source,
      'displayText': document.displayText,
      'speechText': document.speech,
      'chunks': [
        for (var i = 0; i < chunks.length; i++)
          {
            'index': i,
            'textStart': chunks[i].textStart,
            'textLength': chunks[i].textLength,
            'speechStartUs': windows[i].start.inMicroseconds,
            'speechEndUs': windows[i].end.inMicroseconds,
            'timings': [
              for (final timing in chunks[i].timings)
                {
                  'textStart': timing.textStart,
                  'textEnd': timing.textEnd,
                  'startUs': timing.start.inMicroseconds,
                  'endUs': timing.end.inMicroseconds,
                  'hasReliableEnd': timing.hasReliableEnd,
                }
            ],
          }
      ],
      'phases': phaseReports,
    };

    for (final speed in [1.0, 1.5, 2.0]) {
      observations.clear();
      final phaseReport = <String, Object?>{
        'speed': speed,
        'state': 'initializing'
      };
      phaseReports['${speed}x'] = phaseReport;
      final phase = await tester.runAsync(() async {
        await handler.setPlaybackSpeed(speed);
        expect(handler.playbackState.value.speed, speed);
        await speech.seekToWord(firstWord!);
        final expectedStart = handler.sourceSeekPosition(
            chunks.first.timings.first.start, chunks.first.timings.first.end);
        final start = await _waitForSnapshot(handler,
            (value) => value.index == 0 && value.position == expectedStart);
        expect(start.position, expectedStart);
        final wait = Stopwatch()..start();
        while (container.read(currentSourceHighlightProvider) != firstRange &&
            wait.elapsed < const Duration(seconds: 3)) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(container.read(currentSourceHighlightProvider), firstRange);
        expect(sourceRangeAtOrBeforePosition(chunks.first, start.position),
            firstRange);
        expect(container.read(currentMarkdownHighlightsProvider),
            _displayRanges(document, firstRange),
            reason: 'Initial speech and displayed ranges must agree');
        expect(container.read(currentWordIndexProvider), firstWord);
        handler.enableHighlightTrace(capacity: 10000);
        final session = handler.highlightTraceSession!;
        phaseReport['session'] = session;
        phaseReport['initialRange'] = [firstRange.start, firstRange.end];
        phaseReport['startingSnapshot'] = {
          'index': start.index,
          'positionUs': start.position.inMicroseconds,
        };
        phaseReport['state'] = 'measuring';
        final frameObserver = _PassiveFrameObserver(handler);
        late HighlightTraceSnapshot trace;
        try {
          frameObserver.start();
          unawaited(handler.play());
          final deadline = Stopwatch()..start();
          final last = chunks.length - 1;
          final lastOnset = chunks.last.timings.last.start;
          final lastRange = _rangeFor(chunks.last, chunks.last.timings.last);
          while (container.read(currentSourceHighlightProvider) != lastRange &&
              deadline.elapsed < const Duration(seconds: 90)) {
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
          trace = handler.highlightTrace;
          expect(container.read(currentSourceHighlightProvider), lastRange,
              reason: 'The last reported source range must be delivered');
          expect(_reachedLastOnset(trace, last, lastOnset), isTrue,
              reason: 'The last real source onset must be observed');
        } finally {
          frameObserver.stop();
          trace = handler.highlightTrace;
          handler.disableHighlightTrace();
          try {
            await handler.pause();
          } finally {
            phaseReport['trace'] = _traceReport(trace, observations, session);
            phaseReport['state'] = 'trace_captured';
          }
        }
        final endpoint = await _waitForSnapshot(handler, (_) => true);
        phaseReport['pausedEndpoint'] = {
          'index': endpoint.index,
          'positionUs': endpoint.position.inMicroseconds,
        };
        return (trace: trace, session: session, endpoint: endpoint);
      });
      if (phase == null) return;
      final result = _analyze(
          phase.trace, observations, phase.session, document, chunks, windows,
          initial: firstRange, endpoint: phase.endpoint, speed: speed);
      phaseReport['analysis'] = {
        'errors': List<String>.of(result.errors),
        'offsetsMs': List<double>.of(result.offsets),
        'unavailable': result.unavailable,
        'unavailableReasons': Map<String, int>.of(result.unavailableReasons),
        'blackouts': result.blackouts,
        'silenceClears': result.silenceClears,
        'reappearances': result.reappearances,
      };
      debugPrint(
          'JRI_MARKDOWN_FLITE_${speed}X samples=${result.offsets.length} '
          'unavailable=${result.unavailable} reasons=${result.unavailableReasons} '
          'blackouts=${result.blackouts} '
          'silenceClears=${result.silenceClears} reappearances=${result.reappearances}');
      expect(result.errors, isEmpty, reason: result.errors.join('\n'));
      expect(result.offsets.length, greaterThanOrEqualTo(4));
      final absolute = result.offsets.map((offset) => offset.abs()).toList()
        ..sort();
      final median = (absolute[(absolute.length - 1) ~/ 2] +
              absolute[absolute.length ~/ 2]) /
          2;
      expect(median, lessThan(20),
          reason: 'Markdown internal source-clock median at ${speed}x');
      final link = document.styles
          .singleWhere((style) => style.kind == MarkdownStyleKind.link);
      expect(
          result.mapped.any((range) =>
              range.start < link.displayRange.end &&
              range.end > link.displayRange.start),
          isTrue,
          reason: 'A real mapped transition must cover the link label');
      for (final block in document.blocks.where((block) =>
          block.kind == MarkdownBlockKind.heading ||
          block.kind == MarkdownBlockKind.listItem ||
          block.kind == MarkdownBlockKind.paragraph)) {
        expect(
            result.mapped.any((range) =>
                range.start < block.displayRange.end &&
                range.end > block.displayRange.start),
            isTrue,
            reason:
                'A mapped transition must cover ${block.kind} ${block.displayRange}');
      }
    }

    for (final token in ['Golden', 'hello']) {
      await _tapAndVerify(tester, container, handler, document, chunks, token);
    }
    await tester.runAsync(() async {
      await handler.hardStop();
      stopped = true;
    });
    await tester.pumpWidget(const SizedBox.shrink());
  }, timeout: const Timeout(Duration(minutes: 8)));
}

class _TracePlayer
    implements AudioPlayerController, NativePositionSnapshotProvider {
  @override
  Future<NativePositionSnapshot?> nativePositionSnapshot() async =>
      (position: const Duration(milliseconds: 100), index: 0, isPlaying: true);
  @override
  Stream<PlaybackEvent> get playbackEventStream => const Stream.empty();
  @override
  Stream<Duration> get positionStream => const Stream.empty();
  @override
  Stream<int?> get currentIndexStream => const Stream.empty();
  @override
  Stream<bool> get playingStream => const Stream.empty();
  @override
  Duration get position => const Duration(milliseconds: 100);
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

HighlightTraceEntry _entry(int sequence, String stage,
        {int? id, String? reason}) =>
    HighlightTraceEntry(
        sequence: sequence,
        stage: stage,
        time: Duration(microseconds: sequence),
        eventId: id,
        reason: reason);

List<String> _joinErrors(
    List<HighlightTraceEntry> entries, int id, HighlightTraceEntry marker) {
  List<HighlightTraceEntry> of(String stage) =>
      entries.where((e) => e.stage == stage && e.eventId == id).toList();
  final source = of('source_emission');
  final update = of('highlight_update');
  final delivery = of('provider_delivery');
  final complete = of('highlight_set_complete');
  if ([source, update, delivery, complete].any((list) => list.length != 1) ||
      entries.where((entry) => identical(entry, marker)).length != 1) {
    return ['Missing or duplicate mapped trace join for event $id'];
  }
  final markerIndex = entries.indexOf(marker);
  if (marker.stage != 'test_markdown_delivery' ||
      marker.eventId != null ||
      markerIndex == 0 ||
      !identical(entries[markerIndex - 1], source.single) ||
      !(source.single.sequence < marker.sequence &&
          marker.sequence < update.single.sequence &&
          update.single.sequence < delivery.single.sequence &&
          delivery.single.sequence < complete.single.sequence) ||
      delivery.single.reason != 'candidate' ||
      complete.single.reason != 'confirmed') {
    return ['Ambiguous or out-of-order mapped trace join for event $id'];
  }
  return const [];
}

List<String> _snapshotErrors(
    List<HighlightTraceEntry> entries, HighlightTraceEntry source) {
  List<HighlightTraceEntry> of(String stage) => entries
      .where((entry) => entry.stage == stage && entry.eventId == source.eventId)
      .toList();
  final onsets = of('native_onset');
  if (source.eventId == null ||
      (source.requestId == null && onsets.isEmpty) ||
      source.position == null ||
      source.index == null ||
      source.reason != 'accepted') {
    return ['Accepted source snapshot lacks a request or position'];
  }
  if (source.requestId == null) {
    // ExoPlayer reported reaching an onset; it carries no poll request, and
    // its delivery delay is added to the measured offset instead.
    if (onsets.length != 1) {
      return ['Ambiguous native onset for event ${source.eventId}'];
    }
    final onset = onsets.single;
    if (onset.sequence >= source.sequence ||
        onset.elapsed == null ||
        onset.elapsed!.isNegative ||
        source.elapsed != onset.elapsed) {
      return ['Invalid native onset provenance for event ${source.eventId}'];
    }
    return const [];
  }
  final starts = of('request_start');
  final reads = of('read_check');
  final deliveries = of('delivery_check');
  if (starts.length != 1 || reads.length != 1 || deliveries.length != 1) {
    return ['Missing or duplicate snapshot checks for event ${source.eventId}'];
  }
  final start = starts.single,
      read = reads.single,
      delivery = deliveries.single;
  final checks = [start, read, delivery];
  if (!(start.sequence < read.sequence &&
          read.sequence < delivery.sequence &&
          delivery.sequence < source.sequence) ||
      checks.any((entry) =>
          entry.requestId != source.requestId ||
          entry.generation != source.generation ||
          entry.revision != source.revision) ||
      read.reason != 'accepted' ||
      delivery.reason != 'accepted' ||
      read.elapsed == null ||
      delivery.elapsed == null ||
      read.elapsed!.isNegative ||
      delivery.elapsed!.isNegative ||
      read.elapsed! > TtsAudioHandler.snapshotFreshnessBudget ||
      delivery.elapsed! > TtsAudioHandler.snapshotFreshnessBudget) {
    return [
      'Invalid snapshot provenance or freshness for event ${source.eventId}'
    ];
  }
  return const [];
}

ProviderSubscription<List<TextRange>> _listenMapped(ProviderContainer container,
        TtsAudioHandler handler, List<_MappedObservation> observations) =>
    container.listen<List<TextRange>>(currentMarkdownHighlightsProvider,
        (previous, current) {
      if (!handler.highlightTraceEnabled) return;
      final session = handler.highlightTraceSession;
      final ordinal = observations.length;
      handler.recordHighlightTrace(
          stage: 'test_markdown_delivery',
          session: session,
          reason: 'observation:$ordinal');
      observations.add(_MappedObservation(
          ordinal, session, List.of(previous ?? const []), List.of(current)));
    });

class _PassiveFrameObserver {
  _PassiveFrameObserver(this.handler);
  final TtsAudioHandler handler;
  bool _active = false;

  void start() {
    _active = true;
    SchedulerBinding.instance.addPostFrameCallback(_onFrame);
  }

  void stop() => _active = false;

  void _onFrame(Duration timestamp) {
    if (!_active) return;
    handler.recordHighlightTrace(stage: 'test_post_frame', elapsed: timestamp);
    SchedulerBinding.instance.addPostFrameCallback(_onFrame);
  }
}

Map<String, Object?> _traceReport(HighlightTraceSnapshot trace,
    List<_MappedObservation> observations, int session) {
  final resolution = _resolveMapped(trace, observations, session);
  final resolved = {
    for (final item in resolution.resolved) item.observation.ordinal: item
  };
  return {
    'enabled': trace.enabled,
    'dropped': trace.dropped,
    'frameClockNote':
        'test_post_frame elapsedUs is a Flutter scheduler timestamp; timeUs is the handler monotonic clock. Post-frame observation does not request frames or measure display presentation.',
    'entries': [
      for (final entry in trace.entries)
        {
          'sequence': entry.sequence,
          'stage': entry.stage,
          'timeUs': entry.time.inMicroseconds,
          'eventId': entry.eventId,
          'requestId': entry.requestId,
          'generation': entry.generation,
          'revision': entry.revision,
          'reason': entry.reason,
          'elapsedUs': entry.elapsed?.inMicroseconds,
          'positionUs': entry.position?.inMicroseconds,
          'index': entry.index,
          'nativePlaying': entry.nativePlaying,
          'rangeStart': entry.rangeStart,
          'rangeEnd': entry.rangeEnd,
          'previousStart': entry.previousStart,
          'previousEnd': entry.previousEnd,
          'changed': entry.changed,
          'incomplete': entry.incomplete,
        }
    ],
    'attributionErrors': resolution.errors,
    'mappedObservations': [
      for (final observation in observations)
        {
          'ordinal': observation.ordinal,
          'sequence': resolved[observation.ordinal]?.marker.sequence,
          'session': observation.session,
          'eventId': resolved[observation.ordinal]?.source.eventId,
          'previous': [
            for (final range in observation.previous) [range.start, range.end]
          ],
          'current': [
            for (final range in observation.current) [range.start, range.end]
          ],
        }
    ],
  };
}

class _MappedObservation {
  _MappedObservation(this.ordinal, this.session, this.previous, this.current);
  final int ordinal;
  final int? session;
  final List<TextRange> previous;
  final List<TextRange> current;
}

class _ResolvedMapped {
  _ResolvedMapped(this.observation, this.marker, this.source);
  final _MappedObservation observation;
  final HighlightTraceEntry marker;
  final HighlightTraceEntry source;
}

({List<_ResolvedMapped> resolved, List<String> errors}) _resolveMapped(
    HighlightTraceSnapshot trace,
    List<_MappedObservation> observations,
    int session) {
  final resolved = <_ResolvedMapped>[];
  final errors = <String>[];
  if (!trace.enabled || trace.dropped != 0) {
    errors.add('Cannot resolve a disabled or dropped trace');
    return (resolved: resolved, errors: errors);
  }
  for (var i = 1; i < trace.entries.length; i++) {
    final previous = trace.entries[i - 1];
    final current = trace.entries[i];
    if (current.sequence <= previous.sequence || current.time < previous.time) {
      errors.add('Cannot resolve an out-of-order trace');
      return (resolved: resolved, errors: errors);
    }
  }
  final markers = trace.entries
      .where((entry) => entry.stage == 'test_markdown_delivery')
      .toList();
  if (markers.length != observations.length) {
    errors.add('Mapped observer records were lost or duplicated');
  }
  final seenIds = <int>{};
  for (var i = 0; i < observations.length && i < markers.length; i++) {
    final observation = observations[i];
    final marker = markers[i];
    if (observation.ordinal != i ||
        observation.session != session ||
        marker.reason != 'observation:$i' ||
        marker.eventId != null) {
      errors.add('Unattributed or out-of-order mapped provider update $i');
      continue;
    }
    final markerIndex = trace.entries.indexOf(marker);
    if (markerIndex <= 0) {
      errors.add('Mapped provider update $i has no preceding source');
      continue;
    }
    final source = trace.entries[markerIndex - 1];
    final id = source.eventId;
    if (source.stage != 'source_emission' ||
        source.reason != 'accepted' ||
        source.incomplete == true ||
        id == null ||
        !seenIds.add(id)) {
      errors.add('Mapped provider update $i has an ambiguous source');
      continue;
    }
    final joinErrors = _joinErrors(trace.entries, id, marker);
    if (joinErrors.isNotEmpty) {
      errors.addAll(joinErrors);
      continue;
    }
    resolved.add(_ResolvedMapped(observation, marker, source));
  }
  return (resolved: resolved, errors: errors);
}

class _SpeechWindow {
  const _SpeechWindow(this.start, this.end);
  final Duration start;
  final Duration end;
  bool contains(Duration position) => position >= start && position < end;
}

class _Result {
  final errors = <String>[];
  final offsets = <double>[];
  final mapped = <TextRange>[];
  var unavailable = 0;
  final unavailableReasons = <String, int>{};
  var blackouts = 0;
  var silenceClears = 0;
  var reappearances = 0;
}

TextRange _rangeFor(SourceTimingChunk chunk, SpokenWordTiming timing) =>
    TextRange(
        start: chunk.textStart + timing.textStart,
        end: chunk.textStart + timing.textEnd);

List<TextRange> _displayRanges(MarkdownDocument document, TextRange? range) =>
    range == null
        ? const []
        : document
            .displayRangesForSpeech(MarkdownRange(range.start, range.end))
            .map((part) => TextRange(start: part.start, end: part.end))
            .toList();

bool _sameRanges(List<TextRange> a, List<TextRange> b) =>
    a.length == b.length &&
    List.generate(a.length, (i) => a[i] == b[i]).every((x) => x);

_Result _analyze(
    HighlightTraceSnapshot trace,
    List<_MappedObservation> observations,
    int session,
    MarkdownDocument document,
    List<SourceTimingChunk> chunks,
    List<_SpeechWindow> windows,
    {required TextRange initial,
    required SourcePositionSnapshot endpoint,
    required double speed}) {
  final result = _Result();
  if (!trace.enabled || trace.dropped != 0) {
    result.errors.add('Trace disabled or dropped ${trace.dropped} entries');
  }
  if (!trace.entries.any((entry) => entry.stage == 'observer_attached')) {
    result.errors.add('Source provider observer did not attach');
  }
  var seq = -1;
  Duration? time;
  for (final e in trace.entries) {
    if (e.sequence <= seq || (time != null && e.time < time)) {
      result.errors.add('Trace is out of order');
    }
    seq = e.sequence;
    time = e.time;
    if ((e.stage == 'source_emission' || e.stage == 'source_unavailable') &&
        (e.eventId == null ||
            e.incomplete == true ||
            e.reason == 'trace_started_mid_request')) {
      result.errors.add('Incomplete source event at ${e.sequence}');
    }
    if (e.stage == 'source_unavailable') {
      result.unavailable++;
      final reason = e.reason ?? 'unknown';
      result.unavailableReasons
          .update(reason, (count) => count + 1, ifAbsent: () => 1);
    }
    if (e.stage == 'source_emission' && e.reason == 'accepted') {
      result.errors.addAll(_snapshotErrors(trace.entries, e));
    }
  }
  final resolution = _resolveMapped(trace, observations, session);
  result.errors.addAll(resolution.errors);
  final confirmed = <({int chunk, TextRange range, int sequence})>[];
  final seen = <TextRange>{initial};
  for (final resolved in resolution.resolved) {
    final observation = resolved.observation;
    final source = resolved.source;
    final id = source.eventId!;
    final parts = trace.entries.where((e) => e.eventId == id).toList();
    HighlightTraceEntry? single(String stage) {
      final found = parts.where((e) => e.stage == stage).toList();
      return found.length == 1 ? found.single : null;
    }

    final update = single('highlight_update');
    final delivery = single('provider_delivery');
    final complete = single('highlight_set_complete');
    if (update == null ||
        delivery == null ||
        complete == null ||
        update.changed != true ||
        update.rangeStart != delivery.rangeStart ||
        update.rangeEnd != delivery.rangeEnd ||
        update.previousStart != delivery.previousStart ||
        update.previousEnd != delivery.previousEnd) {
      result.errors.add(
          'Mapped update lacks a unique confirmed source cause for event $id');
      continue;
    }
    final previous = update.previousStart == null || update.previousEnd == null
        ? null
        : TextRange(start: update.previousStart!, end: update.previousEnd!);
    final range = update.rangeStart == null || update.rangeEnd == null
        ? null
        : TextRange(start: update.rangeStart!, end: update.rangeEnd!);
    if ((update.previousStart == null) != (update.previousEnd == null) ||
        (update.rangeStart == null) != (update.rangeEnd == null)) {
      result.errors.add('Malformed source range at event $id');
      continue;
    }
    final expectedBefore = _displayRanges(document, previous);
    final expectedAfter = _displayRanges(document, range);
    if (!_sameRanges(observation.previous, expectedBefore) ||
        !_sameRanges(observation.current, expectedAfter)) {
      result.errors.add(
          'Mapped ranges do not match the triggering source range at event $id');
    }
    final index = source.index;
    final position = source.position;
    if (source.reason != 'accepted' ||
        index == null ||
        position == null ||
        index < 0 ||
        index >= chunks.length ||
        index >= windows.length) {
      if (observation.current.isEmpty && observation.previous.isNotEmpty) {
        result.blackouts++;
      }
      result.errors.add(
          'Mapped update without an accepted native snapshot at event $id');
      continue;
    }
    final expectedRange = windows[index].contains(position)
        ? sourceRangeAtOrBeforePosition(chunks[index], position)
        : null;
    if (range != expectedRange) {
      result.errors.add(
          'Incorrect range for actual speech/silence position at event $id');
    }
    if (range == null) {
      if (windows[index].contains(position)) {
        result.blackouts++;
        result.errors.add('Highlight cleared during speech at event $id');
      } else {
        result.silenceClears++;
      }
      continue;
    }
    if (observation.current.isEmpty) {
      result.blackouts++;
      result.errors.add('Mapped highlight is empty during speech at event $id');
    }
    final matches = chunks[index]
        .timings
        .where((timing) => _rangeFor(chunks[index], timing) == range)
        .toList();
    if (matches.length != 1) {
      result.errors.add('Missing or ambiguous onset at event $id');
      continue;
    }
    final joinedDisplay = observation.current
        .map((part) => document.displayText.substring(part.start, part.end))
        .join();
    if (range.end > document.speech.length ||
        joinedDisplay != document.speech.substring(range.start, range.end)) {
      result.errors
          .add('Mapped text does not match fixture speech at event $id');
    }
    if (previous == null && seen.contains(range)) result.reappearances++;
    seen.add(range);
    result.mapped.addAll(observation.current);
    confirmed.add((chunk: index, range: range, sequence: source.sequence));
    // A native onset's measured delivery to Dart is part of the delay.
    final onset = parts.where((e) => e.stage == 'native_onset').toList();
    final deliveryMs = onset.length == 1
        ? (onset.single.elapsed?.inMicroseconds ?? 0) / 1000
        : 0.0;
    final offset =
        (position - matches.single.start).inMicroseconds / speed / 1000 +
            deliveryMs;
    result.offsets.add(offset);
    debugPrint('JRI_MARKDOWN_SAMPLE speed=$speed event=$id chunk=$index '
        'range=$range previous=$previous positionUs=${position.inMicroseconds} '
        'onsetUs=${matches.single.start.inMicroseconds} offsetMs=$offset '
        'mapped=${observation.current}');
    if (offset < -30 || offset > 50) {
      result.errors.add('Event $id internal offset ${offset}ms');
    }
  }
  for (final e in trace.entries
      .where((e) => e.stage == 'highlight_update' && e.changed == true)) {
    if (e.eventId == null ||
        resolution.resolved
                .where((value) => value.source.eventId == e.eventId)
                .length !=
            1) {
      result.errors.add(
          'Changed source highlight has missing or duplicate mapped delivery at ${e.sequence}');
    }
  }
  final anchor = <({int index, SpokenWordTiming timing})>[
    for (var i = 0; i < chunks.length; i++)
      for (final timing in chunks[i].timings)
        if (_rangeFor(chunks[i], timing) == initial) (index: i, timing: timing)
  ];
  if (anchor.length != 1) {
    result.errors.add('Initial source onset is ambiguous');
    return result;
  }
  var previous = (
    index: anchor.single.index,
    position: anchor.single.timing.start,
    sequence: -1
  );
  void cover(int index, Duration position, int sequence, String label) {
    if (index < previous.index ||
        index >= chunks.length ||
        (index == previous.index && position < previous.position)) {
      result.errors
          .add('Clock discontinuity prevents onset coverage at $label');
      return;
    }
    for (var i = previous.index; i <= index; i++) {
      for (final timing in chunks[i].timings) {
        if ((i > previous.index || timing.start > previous.position) &&
            (i < index || timing.start <= position)) {
          final range = _rangeFor(chunks[i], timing);
          if (!confirmed.any((value) =>
              value.chunk == i &&
              value.range == range &&
              value.sequence > previous.sequence)) {
            result.errors.add(
                'Missing mapped transition for traversed onset $range through $label');
          }
        }
      }
    }
    previous = (index: index, position: position, sequence: sequence);
  }

  for (final e in trace.entries.where((e) =>
      e.stage == 'source_emission' &&
      e.reason == 'accepted' &&
      e.nativePlaying == true)) {
    if (e.index == null || e.position == null || e.eventId == null) {
      result.errors.add('Malformed active source sample');
    } else {
      cover(e.index!, e.position!, e.sequence, 'event ${e.eventId}');
    }
  }
  cover(endpoint.index, endpoint.position, seq + 1, 'paused endpoint');
  return result;
}

bool _reachedLastOnset(
        HighlightTraceSnapshot trace, int index, Duration onset) =>
    trace.entries.any((e) =>
        e.stage == 'source_emission' &&
        e.reason == 'accepted' &&
        e.nativePlaying == true &&
        e.index == index &&
        e.position != null &&
        e.position! >= onset);

Future<SourcePositionSnapshot> _waitForSnapshot(TtsAudioHandler handler,
    bool Function(SourcePositionSnapshot) matches) async {
  final elapsed = Stopwatch()..start();
  while (elapsed.elapsed < const Duration(seconds: 3)) {
    final snapshot = await handler.readSourcePositionSnapshot();
    if (snapshot != null && matches(snapshot)) return snapshot;
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  throw StateError('No matching fresh native source snapshot');
}

Future<void> _tapAndVerify(
    WidgetTester tester,
    ProviderContainer container,
    TtsAudioHandler handler,
    MarkdownDocument document,
    List<SourceTimingChunk> chunks,
    String token) async {
  final display = document.displayText.indexOf(token);
  expect(display, greaterThanOrEqualTo(0));
  final speechOffset = document.speechOffsetForDisplay(display);
  expect(speechOffset, isNotNull);
  final words = container.read(wordBoundariesProvider);
  final word = words.firstWhere(
      (word) => word.start <= speechOffset! && speechOffset < word.end);
  final index = chunks.indexWhere((chunk) =>
      word.start >= chunk.textStart &&
      word.end <= chunk.textStart + chunk.textLength);
  expect(index, greaterThanOrEqualTo(0));
  final timing = sourceTimingForWord(chunks[index], word);
  expect(timing, isNotNull);
  final expectedPosition =
      handler.sourceSeekPosition(timing!.start, timing.end);
  final range = _rangeFor(chunks[index], timing);
  final expectedMapped = _displayRanges(document, range);
  expect(expectedMapped, isNotEmpty);
  final scroll = tester.widget<SingleChildScrollView>(find
      .descendant(
          of: find.byKey(const Key('player.markdown.text')),
          matching: find.byType(SingleChildScrollView))
      .first);
  scroll.controller!.jumpTo(0);
  await tester.pump();
  final paragraph = tester.renderObject<RenderParagraph>(
      find.byKey(const Key('player.highlight.rich_text')));
  final boxes = paragraph.getBoxesForSelection(
      TextSelection(baseOffset: display, extentOffset: display + 1));
  expect(boxes, isNotEmpty);
  await tester.tapAt(paragraph.localToGlobal(boxes.first.toRect().center));
  await tester.pump();
  await tester.runAsync(() async {
    final actual = await _waitForSnapshot(
        handler,
        (snapshot) =>
            snapshot.index == index && snapshot.position == expectedPosition);
    expect(actual.index, index);
    expect(actual.position, expectedPosition);
    final elapsed = Stopwatch()..start();
    while ((!_sameRanges(container.read(currentMarkdownHighlightsProvider),
                expectedMapped) ||
            container.read(currentSourceHighlightProvider) != range) &&
        elapsed.elapsed < const Duration(seconds: 3)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(container.read(currentSourceHighlightProvider), range);
    expect(container.read(currentMarkdownHighlightsProvider), expectedMapped);
    expect(container.read(currentWordIndexProvider),
        firstWordForSourceRange(range, words));
  });
  await tester.pump();
  final layer = tester
      .renderObject<RenderParagraph>(
          find.byKey(const Key('player.highlight.rich_text')))
      .parent! as HighlightRenderBox;
  expect(
      layer.words,
      expectedMapped
          .map((range) =>
              TextSelection(baseOffset: range.start, extentOffset: range.end))
          .toList());
}

Future<List<_SpeechWindow>> _readWindows(Directory directory,
    Set<String> existing, List<MarkdownAudioSegment> segments) async {
  final files = directory
      .listSync()
      .whereType<File>()
      .where((file) =>
          !existing.contains(file.path) &&
          file.uri.pathSegments.last.startsWith('just_read_it_markdown_'))
      .toList();
  final result = <_SpeechWindow>[];
  for (var i = 0; i < segments.length; i++) {
    final candidates =
        files.where((file) => file.path.endsWith('_$i.wav')).toList();
    if (candidates.length != 1) {
      throw StateError('Cannot uniquely match WAV for segment $i');
    }
    result.add(_windowFromWav(await candidates.single.readAsBytes(),
        before: segments[i].pauseBefore, after: segments[i].pauseAfter));
  }
  return result;
}

_SpeechWindow _windowFromWav(Uint8List bytes,
    {required Duration before, required Duration after}) {
  if (bytes.length < 12 ||
      String.fromCharCodes(bytes.sublist(0, 4)) != 'RIFF' ||
      String.fromCharCodes(bytes.sublist(8, 12)) != 'WAVE') {
    throw const FormatException('Invalid WAV header');
  }
  final data = ByteData.sublistView(bytes);
  if (data.getUint32(4, Endian.little) + 8 != bytes.length) {
    throw const FormatException('Invalid WAV length');
  }
  int? sampleRate, blockAlign, dataBytes, dataStart, format, bits, channels;
  for (var offset = 12; offset < bytes.length;) {
    if (offset + 8 > bytes.length) {
      throw const FormatException('Truncated WAV chunk');
    }
    final id = String.fromCharCodes(bytes.sublist(offset, offset + 4));
    final size = data.getUint32(offset + 4, Endian.little);
    final start = offset + 8;
    final next = start + size + (size & 1);
    if (next > bytes.length) throw const FormatException('Truncated WAV data');
    if (id == 'fmt ') {
      if (sampleRate != null || size < 16) {
        throw const FormatException('Invalid WAV format');
      }
      format = data.getUint16(start, Endian.little);
      channels = data.getUint16(start + 2, Endian.little);
      sampleRate = data.getUint32(start + 4, Endian.little);
      blockAlign = data.getUint16(start + 12, Endian.little);
      bits = data.getUint16(start + 14, Endian.little);
    } else if (id == 'data') {
      if (dataBytes != null) {
        throw const FormatException('Multiple WAV data chunks');
      }
      dataBytes = size;
      dataStart = start;
    }
    offset = next;
  }
  if (sampleRate == null ||
      sampleRate == 0 ||
      blockAlign == null ||
      blockAlign == 0 ||
      dataBytes == null ||
      dataStart == null ||
      format != 1 ||
      bits != 16 ||
      channels == null ||
      channels == 0 ||
      blockAlign != channels * 2 ||
      dataBytes % blockAlign != 0 ||
      before.isNegative ||
      after.isNegative) {
    throw const FormatException('Missing or invalid WAV timing data');
  }
  int frames(Duration duration) =>
      (duration.inMicroseconds * sampleRate! + 500000) ~/ 1000000;
  final prefix = frames(before),
      suffix = frames(after),
      total = dataBytes ~/ blockAlign;
  if (prefix + suffix > total) {
    throw const FormatException('Silence exceeds WAV duration');
  }
  final prefixEnd = dataStart + prefix * blockAlign;
  final suffixStart = dataStart + (total - suffix) * blockAlign;
  if (bytes.sublist(dataStart, prefixEnd).any((byte) => byte != 0) ||
      bytes
          .sublist(suffixStart, dataStart + dataBytes)
          .any((byte) => byte != 0)) {
    throw const FormatException('Expected PCM silence is absent');
  }
  Duration atFrame(int frame) => Duration(
      microseconds: (frame * 1000000 + sampleRate! ~/ 2) ~/ sampleRate);
  return _SpeechWindow(atFrame(prefix), atFrame(total - suffix));
}

Uint8List _fixtureWav({required int sampleRate, required int frames}) {
  final bytes = Uint8List(44 + frames * 2);
  final data = ByteData.sublistView(bytes);
  bytes.setRange(0, 4, 'RIFF'.codeUnits);
  data.setUint32(4, bytes.length - 8, Endian.little);
  bytes.setRange(8, 16, 'WAVEfmt '.codeUnits);
  data.setUint32(16, 16, Endian.little);
  data.setUint16(20, 1, Endian.little);
  data.setUint16(22, 1, Endian.little);
  data.setUint32(24, sampleRate, Endian.little);
  data.setUint32(28, sampleRate * 2, Endian.little);
  data.setUint16(32, 2, Endian.little);
  data.setUint16(34, 16, Endian.little);
  bytes.setRange(36, 40, 'data'.codeUnits);
  data.setUint32(40, frames * 2, Endian.little);
  return bytes;
}
