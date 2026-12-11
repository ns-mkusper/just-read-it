import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:just_audio/just_audio.dart';
import 'package:just_read_it/services/audio_handler.dart';
import 'package:just_read_it/services/text_analysis.dart';
import 'package:just_read_it/services/tts_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('real unsupported native platform cannot enable a Dart-clock fallback',
      () async {
    if (Platform.isAndroid) return;
    final player = AudioPlayer(handleInterruptions: false);
    addTearDown(player.dispose);
    final handler = TtsAudioHandler(
      player: JustAudioPlayerController(player),
      useNativeHighlightSnapshots: false,
    );
    expect(handler.usesNativeHighlightSnapshots, isTrue);
    expect(await handler.readSourcePositionSnapshot(), isNull);
    expect(await handler.sourcePositionSnapshots().toList(), [null]);
    final container = ProviderContainer(overrides: [
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    addTearDown(container.dispose);
    final speech = container.read(ttsServiceProvider) as TtsService;
    speech.attachSourceTimelineForTesting(
      text: 'one',
      chunks: const ['one'],
      durations: const [Duration(seconds: 1)],
      timings: const [
        [
          SpokenWordTiming(
            textStart: 0,
            textEnd: 3,
            start: Duration.zero,
            end: Duration(seconds: 1),
          )
        ]
      ],
      handler: handler,
    );
    await Future<void>.delayed(Duration.zero);
    expect(container.read(currentSourceHighlightProvider), isNull,
        reason: 'The real player’s Dart position must not select a cue');
  });

  testWidgets('missing native provider never falls back to the Dart clock',
      (tester) async {
    final player = _NoNativePositionPlayer();
    final handler = TtsAudioHandler(player: player);
    final container = ProviderContainer(overrides: [
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    final speech = container.read(ttsServiceProvider) as TtsService;
    speech.attachSourceTimelineForTesting(
      text: 'one',
      chunks: const ['one'],
      durations: const [Duration(seconds: 1)],
      timings: const [
        [
          SpokenWordTiming(
            textStart: 0,
            textEnd: 3,
            start: Duration(milliseconds: 100),
            end: Duration(milliseconds: 500),
          )
        ]
      ],
      handler: handler,
    );
    player.positionEvents.add(const Duration(milliseconds: 200));
    await tester.pump(const Duration(milliseconds: 100));
    expect(handler.usesNativeHighlightSnapshots, isTrue);
    expect(container.read(currentSourceHighlightProvider), isNull);
    expect(player.positionReads, 0,
        reason: 'Managed highlighting must not read the extrapolated clock');
    container.dispose();
    await tester.pump();
    await player.positionEvents.close();
  });

  test('native playing wakeups survive real just_audio event deduplication',
      () async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const mainChannel = MethodChannel('com.ryanheise.just_audio.methods');
    const codec = StandardMethodCodec();
    final unchanged = <String, Object?>{
      'processingState': 3,
      'updateTime': 123456,
      'updatePosition': 100000,
      'bufferedPosition': 100000,
      'duration': 1000000,
      'icyMetadata': null,
      'currentIndex': 0,
      'androidAudioSessionId': null,
    };
    String? id;
    messenger.setMockMethodCallHandler(mainChannel, (call) async {
      if (call.method == 'init') {
        id = (call.arguments as Map)['id'] as String;
        messenger.setMockMethodCallHandler(
            MethodChannel('com.ryanheise.just_audio.methods.$id'),
            (call) async {
          if (call.method == 'load') {
            await messenger.handlePlatformMessage(
                'com.ryanheise.just_audio.events.$id',
                codec.encodeSuccessEnvelope(unchanged),
                null);
            return {'duration': 1000000};
          }
          return <String, Object>{};
        });
        for (final prefix in ['events', 'data']) {
          messenger.setMockMethodCallHandler(
              MethodChannel('com.ryanheise.just_audio.$prefix.$id'),
              (_) async => null);
        }
        return null;
      }
      return <String, Object>{};
    });
    final player = AudioPlayer(
      handleInterruptions: false,
      handleAudioSessionActivation: false,
      androidApplyAudioAttributes: false,
    );
    final events = <PlaybackEvent>[];
    var wakeups = 0;
    final eventSub = player.playbackEventStream.listen(events.add);
    final wakeSub = player.androidNativePlayingChanges.listen((_) => wakeups++);
    try {
      await player
          .setAudioSource(AudioSource.uri(Uri.parse('file:///tmp/dedupe.wav')));
      expect(id, isNotNull);
      final eventChannel = 'com.ryanheise.just_audio.events.$id';
      final methodChannel = 'com.ryanheise.just_audio.methods.$id';
      await messenger.handlePlatformMessage(
          eventChannel, codec.encodeSuccessEnvelope(unchanged), null);
      await Future<void>.delayed(Duration.zero);
      expect(events.last.processingState, ProcessingState.ready);
      final afterFirst = events.length;
      await messenger.handlePlatformMessage(
          eventChannel, codec.encodeSuccessEnvelope(unchanged), null);
      await Future<void>.delayed(Duration.zero);
      expect(events.length, afterFirst,
          reason:
              'The real just_audio path deduplicates equal playback events');
      for (var i = 0; i < 2; i++) {
        await messenger.handlePlatformMessage(
            methodChannel,
            codec.encodeMethodCall(const MethodCall('nativeIsPlayingChanged')),
            null);
      }
      expect(wakeups, 2);
      expect(events.length, afterFirst);
    } finally {
      await wakeSub.cancel();
      await eventSub.cancel();
      await player.dispose();
      messenger.setMockMethodCallHandler(mainChannel, null);
      if (id != null) {
        messenger.setMockMethodCallHandler(
            MethodChannel('com.ryanheise.just_audio.methods.$id'), null);
        for (final prefix in ['events', 'data']) {
          messenger.setMockMethodCallHandler(
              MethodChannel('com.ryanheise.just_audio.$prefix.$id'), null);
        }
      }
    }
  });

  test('snapshot RTT uses a monotonic 10ms budget, without correction',
      () async {
    var now = Duration.zero;
    final player = _FakeAudioPlayerController()..playingValue = true;
    final handler = TtsAudioHandler(
      player: player,
      monotonicNow: () => now,
    );
    final within = Completer<SourcePositionSnapshot?>();
    player.snapshotQueue.add(within);
    final accepted = handler.readSourcePositionSnapshot();
    now += const Duration(milliseconds: 10);
    const value = (position: Duration(milliseconds: 123), index: 1);
    within.complete(value);
    expect(await accepted, value);

    final late = Completer<SourcePositionSnapshot?>();
    player.snapshotQueue.add(late);
    final rejected = handler.readSourcePositionSnapshot();
    now += const Duration(microseconds: 10001);
    late.complete(value);
    expect(await rejected, isNull);
  });

  test('a paused snapshot stays valid past the playback budget', () async {
    var now = Duration.zero;
    final player = _FakeAudioPlayerController();
    final handler = TtsAudioHandler(
      player: player,
      monotonicNow: () => now,
    );
    const value = (position: Duration(milliseconds: 123), index: 1);
    final slow = Completer<SourcePositionSnapshot?>();
    player.snapshotQueue.add(slow);
    final accepted = handler.readSourcePositionSnapshot();
    now += const Duration(milliseconds: 40);
    slow.complete(value);
    expect(await accepted, value,
        reason: 'A paused position cannot go stale; only a slow call is late');

    final tooSlow = Completer<SourcePositionSnapshot?>();
    player.snapshotQueue.add(tooSlow);
    final rejected = handler.readSourcePositionSnapshot();
    now +=
        TtsAudioHandler.pausedSnapshotBudget + const Duration(microseconds: 1);
    tooSlow.complete(value);
    expect(await rejected, isNull);
  });

  test('snapshot is rechecked for freshness at delivery', () async {
    var reads = 0;
    final player = _FakeAudioPlayerController()
      ..playingValue = true
      ..snapshotValue = (position: const Duration(milliseconds: 123), index: 0);
    final handler = TtsAudioHandler(
      player: player,
      monotonicNow: () =>
          ++reads <= 2 ? Duration.zero : const Duration(microseconds: 10001),
    );
    expect(await handler.readSourcePositionSnapshot(), isNull);
  });

  test('snapshot is unavailable throughout an in-flight speed update',
      () async {
    final player = _FakeAudioPlayerController();
    final handler = TtsAudioHandler(player: player);
    player.snapshotValue =
        (position: const Duration(milliseconds: 200), index: 0);
    player.speedGate = Completer<void>();
    final speed = handler.setPlaybackSpeed(1.5);
    await player.speedStarted.future;
    final calls = player.snapshotCalls;
    expect(await handler.readSourcePositionSnapshot(), isNull);
    expect(player.snapshotCalls, calls);
    player.speedGate!.complete();
    await speed;
    expect(player.speedValue, 1.5);
    expect(await handler.readSourcePositionSnapshot(), player.snapshotValue);
  });

  testWidgets('speed completion refreshes the paused native snapshot',
      (tester) async {
    final player = _FakeAudioPlayerController();
    final handler = TtsAudioHandler(
      player: player,
      monotonicNow: () => Duration.zero,
    );
    player.snapshotValue =
        (position: const Duration(milliseconds: 100), index: 0);
    final events = <SourcePositionSnapshot?>[];
    final subscription = handler.sourcePositionSnapshots().listen(events.add);
    await tester.pump();
    player.speedGate = Completer<void>();
    unawaited(handler.setPlaybackSpeed(1.5));
    await tester.pump();
    expect(events.last, player.snapshotValue,
        reason: 'A pending speed update must retain the previous snapshot');
    final callsWhileBlocked = player.snapshotCalls;
    player.snapshotValue =
        (position: const Duration(milliseconds: 101), index: 0);
    player.speedGate!.complete();
    await tester.pump();
    expect(events.last, player.snapshotValue);
    expect(player.snapshotCalls, greaterThan(callsWhileBlocked));
    final callsAfter = player.snapshotCalls;
    await tester.pump(const Duration(seconds: 1));
    expect(player.snapshotCalls, callsAfter);
    unawaited(subscription.cancel());
    await tester.pump();
  });

  test('native snapshots are fresh atomic pairs without speed extrapolation',
      () async {
    final player = _FakeAudioPlayerController();
    final handler =
        TtsAudioHandler(player: player, useNativeHighlightSnapshots: true);
    player.positionValue = const Duration(seconds: 12);
    player.currentIndexValue = 7;
    player.snapshotValue =
        (position: const Duration(milliseconds: 125), index: 1);
    await handler.setPlaybackSpeed(1.5);
    expect(await handler.readSourcePositionSnapshot(), player.snapshotValue);
    player.snapshotValue =
        (position: const Duration(milliseconds: 130), index: 2);
    expect(await handler.readSourcePositionSnapshot(), player.snapshotValue);
    await handler.pause();
    expect(await handler.readSourcePositionSnapshot(), player.snapshotValue);
    expect(player.snapshotCalls, 3);
  });

  test('overlapping diagnostic reads fail closed and seeks invalidate',
      () async {
    final player = _FakeAudioPlayerController();
    final handler = TtsAudioHandler(
      player: player,
      useNativeHighlightSnapshots: true,
      monotonicNow: () => Duration.zero,
    );
    final old = Completer<SourcePositionSnapshot?>();
    player.snapshotQueue.add(old);
    final first = handler.readSourcePositionSnapshot();
    player.snapshotValue =
        (position: const Duration(milliseconds: 210), index: 1);
    expect(await handler.readSourcePositionSnapshot(), isNull);
    expect(player.snapshotCalls, 1);
    const firstValue = (position: Duration(milliseconds: 500), index: 0);
    old.complete(firstValue);
    expect(await first, firstValue);
    expect(await handler.readSourcePositionSnapshot(), player.snapshotValue);

    final beforeSeek = Completer<SourcePositionSnapshot?>();
    player.snapshotQueue.add(beforeSeek);
    final pending = handler.readSourcePositionSnapshot();
    await handler.seek(const Duration(milliseconds: 50));
    beforeSeek
        .complete((position: const Duration(milliseconds: 220), index: 1));
    expect(await pending, isNull);
    player.snapshotValue =
        (position: const Duration(milliseconds: 50), index: 1);
    expect(await handler.readSourcePositionSnapshot(), player.snapshotValue);
  });

  test('pause and speed changes invalidate in-flight snapshots', () async {
    final player = _FakeAudioPlayerController();
    final handler =
        TtsAudioHandler(player: player, useNativeHighlightSnapshots: true);
    final beforePause = Completer<SourcePositionSnapshot?>();
    player.snapshotQueue.add(beforePause);
    final pendingPause = handler.readSourcePositionSnapshot();
    await handler.pause();
    beforePause
        .complete((position: const Duration(milliseconds: 10), index: 0));
    expect(await pendingPause, isNull);

    final beforeSpeed = Completer<SourcePositionSnapshot?>();
    player.snapshotQueue.add(beforeSpeed);
    final pendingSpeed = handler.readSourcePositionSnapshot();
    await handler.setPlaybackSpeed(1.5);
    beforeSpeed
        .complete((position: const Duration(milliseconds: 20), index: 0));
    expect(await pendingSpeed, isNull);
  });

  test('source invalidation rejects a pending native snapshot', () async {
    final player = _FakeAudioPlayerController();
    final handler =
        TtsAudioHandler(player: player, useNativeHighlightSnapshots: true);
    final old = Completer<SourcePositionSnapshot?>();
    player.snapshotQueue.add(old);
    final pending = handler.readSourcePositionSnapshot();
    handler.invalidatePendingSource();
    old.complete((position: const Duration(milliseconds: 100), index: 0));
    expect(await pending, isNull);
    expect(await handler.readSourcePositionSnapshot(), isNull);
  });

  test('in-flight seek and replacement fail closed until completed', () async {
    final player = _FakeAudioPlayerController();
    final handler =
        TtsAudioHandler(player: player, useNativeHighlightSnapshots: true);
    player.snapshotValue =
        (position: const Duration(milliseconds: 200), index: 0);
    player.seekGate = Completer<void>();
    final seek = handler.seek(const Duration(milliseconds: 300));
    await player.seekStarted.future;
    expect(await handler.readSourcePositionSnapshot(), isNull);
    player.seekGate!.complete();
    await seek;
    player.snapshotValue =
        (position: const Duration(milliseconds: 300), index: 0);
    expect(await handler.readSourcePositionSnapshot(), player.snapshotValue);

    final old = Completer<SourcePositionSnapshot?>();
    player.snapshotQueue.add(old);
    final pending = handler.readSourcePositionSnapshot();
    player.sourceGate = Completer<void>();
    handler.setPlaybackDesired(false);
    final replacement = handler.playFileQueue(File('/tmp/new-snapshot.wav'),
        duration: const Duration(seconds: 1), totalDuration: null);
    await player.sourceStarted.future;
    old.complete((position: const Duration(milliseconds: 300), index: 0));
    expect(await pending, isNull);
    expect(await handler.readSourcePositionSnapshot(), isNull);
    player.sourceGate!.complete();
    await replacement;
    player.snapshotValue = (position: Duration.zero, index: 0);
    expect(await handler.readSourcePositionSnapshot(), player.snapshotValue);
  });

  testWidgets('slow snapshot times out, never extrapolates and stops polling',
      (tester) async {
    final player = _FakeAudioPlayerController()..playingValue = true;
    final handler = TtsAudioHandler(
      player: player,
      useNativeHighlightSnapshots: true,
      monotonicNow: () => Duration.zero,
    );
    final events = <SourcePositionSnapshot?>[];
    player.snapshotValue =
        (position: const Duration(milliseconds: 200), index: 0);
    final subscription = handler.sourcePositionSnapshots().listen(events.add);
    await tester.pump();
    expect(events.last, player.snapshotValue);
    player.speedValue = 1.5;
    await tester.pump(const Duration(milliseconds: 25));
    expect(events.last, player.snapshotValue);
    await tester.pump(const Duration(milliseconds: 100));
    expect(events.last, player.snapshotValue,
        reason: 'A held native position must not advance with elapsed time');

    final slow = Completer<SourcePositionSnapshot?>();
    player.snapshotQueue.add(slow);
    await tester.pump(const Duration(milliseconds: 25));
    final calls = player.snapshotCalls;
    await tester.pump(TtsAudioHandler.snapshotFreshnessBudget);
    expect(events.last, player.snapshotValue,
        reason: 'A timed-out sample must not emit a null');
    await tester.pump(const Duration(milliseconds: 25));
    expect(player.snapshotCalls, calls + 1,
        reason: 'A second bounded request can recover from a hung request');
    expect(events.last, player.snapshotValue);
    slow.complete((position: const Duration(milliseconds: 500), index: 0));
    await tester.pump();
    expect(events.last, player.snapshotValue,
        reason: 'A timed-out response must not overwrite a fresh sample');
    unawaited(subscription.cancel());
    await tester.pump();
    final afterCancel = player.snapshotCalls;
    await tester.pump(const Duration(seconds: 1));
    expect(player.snapshotCalls, afterCancel);
  });

  testWidgets('active timed-out sample holds and retries after 25ms',
      (tester) async {
    final player = _FakeAudioPlayerController()
      ..playingValue = true
      ..snapshotValue = (position: const Duration(milliseconds: 200), index: 0);
    final handler =
        TtsAudioHandler(player: player, monotonicNow: () => Duration.zero)
          ..enableSnapshotDiagnostics(true);
    final values = <SourcePositionSnapshot?>[];
    final subscription = handler.sourcePositionSnapshots().listen(values.add);
    await tester.pump();
    expect(values.last, player.snapshotValue);
    final slow = Completer<SourcePositionSnapshot?>();
    player.snapshotQueue.add(slow);
    await tester.pump(const Duration(milliseconds: 25));
    final calls = player.snapshotCalls;
    await tester.pump(TtsAudioHandler.snapshotFreshnessBudget);
    expect(values.last, player.snapshotValue);
    expect(handler.snapshotDiagnostics['source.timeout'], 1);
    await tester.pump(const Duration(milliseconds: 24));
    expect(player.snapshotCalls, calls);
    await tester.pump(const Duration(milliseconds: 1));
    expect(player.snapshotCalls, calls + 1);
    expect(values.last, player.snapshotValue);
    slow.complete((position: const Duration(milliseconds: 999), index: 0));
    await tester.pump();
    expect(values.last, player.snapshotValue,
        reason: 'The timed-out result must not replace the fresh retry');
    unawaited(subscription.cancel());
    await tester.pump();
  });

  testWidgets('cancelling after timeout stops the quick retry', (tester) async {
    final player = _FakeAudioPlayerController()
      ..playingValue = true
      ..snapshotValue = (position: const Duration(milliseconds: 200), index: 0);
    final handler =
        TtsAudioHandler(player: player, monotonicNow: () => Duration.zero);
    final values = <SourcePositionSnapshot?>[];
    final subscription = handler.sourcePositionSnapshots().listen(values.add);
    await tester.pump();
    final hung = Completer<SourcePositionSnapshot?>();
    player.snapshotQueue.add(hung);
    await tester.pump(const Duration(milliseconds: 25));
    await tester.pump(TtsAudioHandler.snapshotFreshnessBudget);
    expect(values.last, player.snapshotValue);
    final calls = player.snapshotCalls;
    unawaited(subscription.cancel());
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(player.snapshotCalls, calls);
    hung.complete(null);
    await tester.pump();
  });

  testWidgets('repeated active timeouts back off and retain both call slots',
      (tester) async {
    final player = _FakeAudioPlayerController()
      ..playingValue = true
      ..snapshotValue = (position: const Duration(milliseconds: 200), index: 0);
    final handler = TtsAudioHandler(
      player: player,
      monotonicNow: () => Duration.zero,
    )..enableSnapshotDiagnostics(true);
    final values = <SourcePositionSnapshot?>[];
    final subscription = handler.sourcePositionSnapshots().listen(values.add);
    await tester.pump();
    final first = Completer<SourcePositionSnapshot?>();
    final second = Completer<SourcePositionSnapshot?>();
    player.snapshotQueue.addAll([first, second]);
    await tester.pump(const Duration(milliseconds: 25));
    await tester.pump(TtsAudioHandler.snapshotFreshnessBudget);
    expect(values.last, player.snapshotValue);
    await tester.pump(const Duration(milliseconds: 25));
    expect(player.snapshotCalls, 3);
    await tester.pump(TtsAudioHandler.snapshotFreshnessBudget);
    expect(values.last, player.snapshotValue);
    await tester.pump(const Duration(milliseconds: 249));
    expect(player.snapshotCalls, 3,
        reason: 'A second timeout must return to the slow retry cadence');
    await tester.pump(const Duration(milliseconds: 1));
    expect(player.snapshotCalls, 3,
        reason: 'Timed-out native calls still occupy both slots');
    expect(handler.snapshotDiagnostics['source.slot_limit'], 1);
    first.complete((position: const Duration(milliseconds: 999), index: 0));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(values.last, player.snapshotValue);
    second.complete(null);
    unawaited(subscription.cancel());
    await tester.pump();
  });

  testWidgets('mixed hung calls remain capped across source replacement',
      (tester) async {
    final player = _FakeAudioPlayerController()
      ..playingValue = true
      ..snapshotValue = (position: const Duration(milliseconds: 200), index: 0);
    final handler = TtsAudioHandler(
      player: player,
      monotonicNow: () => Duration.zero,
    )..enableSnapshotDiagnostics(true);
    final values = <SourcePositionSnapshot?>[];
    final subscription = handler.sourcePositionSnapshots().listen(values.add);
    await tester.pump();
    final diagnostic = Completer<SourcePositionSnapshot?>();
    final source = Completer<SourcePositionSnapshot?>();
    player.snapshotQueue.addAll([diagnostic, source]);
    final diagnosticRead = handler.readSourcePositionSnapshot();
    await tester.pump(const Duration(milliseconds: 25));
    expect(await diagnosticRead, isNull);
    await tester.pump(TtsAudioHandler.snapshotFreshnessBudget);
    expect(values.last, player.snapshotValue);
    await tester.pump(const Duration(milliseconds: 25));
    expect(handler.snapshotDiagnostics['source.slot_limit'], 1);
    final callsAtCap = player.snapshotCalls;
    expect(callsAtCap, 3);

    handler.invalidatePendingSource();
    handler.setPlaybackDesired(false);
    unawaited(handler.playFileQueue(File('/tmp/mixed-hung-slots.wav'),
        duration: const Duration(seconds: 1), totalDuration: null));
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(player.snapshotCalls, callsAtCap,
        reason: 'Replacement cannot discard underlying native calls');
    expect(values.last, isNull);
    diagnostic.complete(null);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(player.snapshotCalls, greaterThan(callsAtCap));
    expect(values.last, player.snapshotValue);
    source.complete((position: const Duration(milliseconds: 999), index: 0));
    unawaited(subscription.cancel());
    await tester.pump();
  });

  for (final stage in ['read', 'delivery']) {
    testWidgets('expired active $stage sample holds and gets one quick retry',
        (tester) async {
      final player = _FakeAudioPlayerController()..playingValue = true;
      player.snapshotValue =
          (position: const Duration(milliseconds: 100), index: 0);
      var forceExpired = false;
      var clockReads = 0;
      final handler = TtsAudioHandler(
        player: player,
        monotonicNow: () {
          if (!forceExpired) return Duration.zero;
          final read = clockReads++ % (stage == 'read' ? 2 : 3);
          return read >= (stage == 'read' ? 1 : 2)
              ? const Duration(microseconds: 10001)
              : Duration.zero;
        },
      )..enableSnapshotDiagnostics(true);
      final values = <SourcePositionSnapshot?>[];
      final subscription = handler.sourcePositionSnapshots().listen(values.add);
      await tester.pump();
      expect(values.last, player.snapshotValue);

      forceExpired = true;
      player.snapshotValue =
          (position: const Duration(milliseconds: 200), index: 0);
      await tester.pump(const Duration(milliseconds: 25));
      expect(
          values.last, (position: const Duration(milliseconds: 100), index: 0),
          reason: 'An expired sample must not emit a new value');
      expect(handler.snapshotDiagnostics['source.expired'], 1);
      expect(handler.snapshotDiagnostics['source.expired.$stage'], 1);
      expect(handler.snapshotDiagnostics['source.expired.max_us'], 10001);
      final calls = player.snapshotCalls;
      await tester.pump(const Duration(milliseconds: 24));
      expect(player.snapshotCalls, calls);
      await tester.pump(const Duration(milliseconds: 1));
      expect(player.snapshotCalls, calls + 1);
      expect(
          values.last, (position: const Duration(milliseconds: 100), index: 0),
          reason: 'A second expired sample must not emit a new value');

      forceExpired = false;
      await tester.pump(const Duration(milliseconds: 249));
      expect(player.snapshotCalls, calls + 1,
          reason: 'Repeated failures must return to the bounded retry cadence');
      await tester.pump(const Duration(milliseconds: 1));
      expect(player.snapshotCalls, calls + 2);
      expect(values.last, player.snapshotValue,
          reason: 'Only a fresh snapshot restores highlighting');

      forceExpired = true;
      clockReads = 0;
      await tester.pump(const Duration(milliseconds: 25));
      expect(values.last, player.snapshotValue,
          reason: 'The previous accepted sample remains');
      final recoveredCalls = player.snapshotCalls;
      forceExpired = false;
      await tester.pump(const Duration(milliseconds: 25));
      expect(player.snapshotCalls, recoveredCalls + 1,
          reason: 'Fresh recovery permits a quick retry on a later expiration');
      expect(values.last, player.snapshotValue);
      unawaited(subscription.cancel());
      await tester.pump();
    });
  }

  testWidgets('an over-budget paused sample keeps the one-second retry',
      (tester) async {
    final player = _FakeAudioPlayerController();
    player.snapshotValue = (position: Duration.zero, index: 0);
    var expired = true;
    var reads = 0;
    final handler = TtsAudioHandler(
      player: player,
      monotonicNow: () => expired && reads++ > 0
          ? TtsAudioHandler.pausedSnapshotBudget +
              const Duration(microseconds: 1)
          : Duration.zero,
    )..enableSnapshotDiagnostics(true);
    final values = <SourcePositionSnapshot?>[];
    final subscription = handler.sourcePositionSnapshots().listen(values.add);
    await tester.pump();
    expect(values, isEmpty);
    expect(handler.snapshotDiagnostics['source.expired.read'], 1);
    final calls = player.snapshotCalls;
    expired = false;
    await tester.pump(const Duration(milliseconds: 999));
    expect(player.snapshotCalls, calls);
    await tester.pump(const Duration(milliseconds: 1));
    expect(values.last, player.snapshotValue);
    await tester.pump(const Duration(seconds: 2));
    expect(player.snapshotCalls, calls + 1);
    unawaited(subscription.cancel());
    await tester.pump();
  });

  testWidgets('negative clock expires without fast retry', (tester) async {
    final player = _FakeAudioPlayerController()..playingValue = true;
    player.snapshotValue =
        (position: const Duration(milliseconds: 100), index: 0);
    var negative = false;
    var clockReads = 0;
    final handler = TtsAudioHandler(
      player: player,
      monotonicNow: () => negative && clockReads++ > 0
          ? const Duration(microseconds: -1)
          : Duration.zero,
    )..enableSnapshotDiagnostics(true);
    final values = <SourcePositionSnapshot?>[];
    final subscription = handler.sourcePositionSnapshots().listen(values.add);
    await tester.pump();
    negative = true;
    await tester.pump(const Duration(milliseconds: 25));
    expect(values.last, player.snapshotValue);
    expect(handler.snapshotDiagnostics['source.expired.negative_clock'], 1);
    final calls = player.snapshotCalls;
    negative = false;
    await tester.pump(const Duration(milliseconds: 249));
    expect(player.snapshotCalls, calls);
    await tester.pump(const Duration(milliseconds: 1));
    expect(values.last, player.snapshotValue);
    unawaited(subscription.cancel());
    await tester.pump();
  });

  testWidgets('cancelling an expired active sample stops its quick retry',
      (tester) async {
    final player = _FakeAudioPlayerController()..playingValue = true;
    player.snapshotValue = (position: Duration.zero, index: 0);
    var expired = false;
    var reads = 0;
    final handler = TtsAudioHandler(
      player: player,
      monotonicNow: () => expired && reads++ > 0
          ? const Duration(microseconds: 10001)
          : Duration.zero,
    );
    final values = <SourcePositionSnapshot?>[];
    final subscription = handler.sourcePositionSnapshots().listen(values.add);
    await tester.pump();
    expired = true;
    await tester.pump(const Duration(milliseconds: 25));
    expect(values.last, player.snapshotValue);
    final calls = player.snapshotCalls;
    unawaited(subscription.cancel());
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(player.snapshotCalls, calls);
  });

  testWidgets('active sampling recovers after two slow responses',
      (tester) async {
    final player = _FakeAudioPlayerController()..playingValue = true;
    final first = Completer<SourcePositionSnapshot?>();
    final second = Completer<SourcePositionSnapshot?>();
    player.snapshotQueue.addAll([first, second]);
    player.snapshotValue =
        (position: const Duration(milliseconds: 300), index: 0);
    final handler = TtsAudioHandler(
      player: player,
      monotonicNow: () => Duration.zero,
    );
    final values = <SourcePositionSnapshot?>[];
    final subscription = handler.sourcePositionSnapshots().listen(values.add);
    await tester.pump();
    await tester.pump(TtsAudioHandler.snapshotFreshnessBudget);
    first.complete((position: const Duration(milliseconds: 100), index: 0));
    await tester.pump();
    expect(values, isEmpty);
    await tester.pump(const Duration(milliseconds: 250));
    expect(player.snapshotCalls, 2);
    await tester.pump(TtsAudioHandler.snapshotFreshnessBudget);
    second.complete((position: const Duration(milliseconds: 200), index: 0));
    await tester.pump();
    expect(values, isEmpty);
    await tester.pump(const Duration(milliseconds: 250));
    expect(player.snapshotCalls, 3);
    expect(values.last, player.snapshotValue);
    unawaited(subscription.cancel());
    await tester.pump();
  });

  testWidgets('paused unavailable snapshots retry slowly until recovery',
      (tester) async {
    final player = _FakeAudioPlayerController();
    final handler =
        TtsAudioHandler(player: player, monotonicNow: () => Duration.zero);
    final values = <SourcePositionSnapshot?>[];
    final subscription = handler.sourcePositionSnapshots().listen(values.add);
    await tester.pump();
    for (var i = 0; i < 5; i++) {
      final before = player.snapshotCalls;
      await tester.pump(const Duration(milliseconds: 999));
      expect(player.snapshotCalls, before,
          reason: 'Unavailable paused snapshots must not poll above 1Hz');
      await tester.pump(const Duration(milliseconds: 1));
      expect(player.snapshotCalls, before + 1);
      expect(values, isEmpty);
    }
    expect(player.snapshotCalls, 6);
    player.snapshotValue =
        (position: const Duration(milliseconds: 300), index: 0);
    await tester.pump(const Duration(seconds: 1));
    expect(player.snapshotCalls, 7);
    expect(values.last, player.snapshotValue);
    await tester.pump(const Duration(seconds: 10));
    expect(player.snapshotCalls, 7, reason: 'A stable pause must stop polling');
    unawaited(subscription.cancel());
    await tester.pump();
  });

  testWidgets('a pause with an unavailable read catches up within 50 ms',
      (tester) async {
    final player = _FakeAudioPlayerController()..playingValue = true;
    final handler =
        TtsAudioHandler(player: player, monotonicNow: () => Duration.zero);
    final values = <SourcePositionSnapshot?>[];
    final subscription = handler.sourcePositionSnapshots().listen(values.add);
    await tester.pump(const Duration(milliseconds: 30));
    expect(values, isEmpty);
    // The read at the moment of the pause is unavailable; the paused position
    // becomes readable right after. The highlight must not wait a second.
    await handler.pause();
    await tester.pump(const Duration(milliseconds: 1));
    expect(values, isEmpty);
    player.snapshotValue =
        (position: const Duration(milliseconds: 300), index: 0);
    await tester.pump(const Duration(milliseconds: 60));
    expect(values.last, player.snapshotValue);
    unawaited(subscription.cancel());
    await tester.pump();
  });

  testWidgets('cancelling an unavailable paused stream stops retries',
      (tester) async {
    final player = _FakeAudioPlayerController();
    final handler =
        TtsAudioHandler(player: player, monotonicNow: () => Duration.zero);
    final subscription = handler.sourcePositionSnapshots().listen((_) {});
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(player.snapshotCalls, 2);
    unawaited(subscription.cancel());
    await tester.pump();
    await tester.pump(const Duration(seconds: 10));
    expect(player.snapshotCalls, 2);
  });

  testWidgets('cancelled hung paused request cannot restart retries',
      (tester) async {
    final player = _FakeAudioPlayerController();
    final hung = Completer<SourcePositionSnapshot?>();
    player.snapshotQueue.add(hung);
    final handler =
        TtsAudioHandler(player: player, monotonicNow: () => Duration.zero);
    final oldValues = <SourcePositionSnapshot?>[];
    final oldSubscription =
        handler.sourcePositionSnapshots().listen(oldValues.add);
    await tester.pump();
    await tester.pump(TtsAudioHandler.snapshotFreshnessBudget);
    expect(oldValues, isEmpty);
    unawaited(oldSubscription.cancel());
    await tester.pump();
    await tester.pump(const Duration(seconds: 10));
    expect(player.snapshotCalls, 1);

    player.snapshotValue =
        (position: const Duration(milliseconds: 300), index: 0);
    final newValues = <SourcePositionSnapshot?>[];
    final newSubscription =
        handler.sourcePositionSnapshots().listen(newValues.add);
    await tester.pump();
    expect(newValues.last, player.snapshotValue);
    expect(player.snapshotCalls, 2);
    final oldCount = oldValues.length;
    hung.complete((position: const Duration(milliseconds: 100), index: 0));
    await tester.pump();
    await tester.pump(const Duration(seconds: 10));
    expect(oldValues.length, oldCount);
    expect(newValues.last, player.snapshotValue);
    expect(player.snapshotCalls, 2);
    unawaited(newSubscription.cancel());
    await tester.pump();
  });

  testWidgets(
      'paused stuck requests remain bounded and recover when a slot frees',
      (tester) async {
    final player = _FakeAudioPlayerController();
    final first = Completer<SourcePositionSnapshot?>();
    final second = Completer<SourcePositionSnapshot?>();
    player.snapshotQueue.addAll([first, second]);
    player.snapshotValue =
        (position: const Duration(milliseconds: 300), index: 0);
    final handler =
        TtsAudioHandler(player: player, monotonicNow: () => Duration.zero);
    final values = <SourcePositionSnapshot?>[];
    final subscription = handler.sourcePositionSnapshots().listen(values.add);
    await tester.pump();
    await tester.pump(TtsAudioHandler.snapshotFreshnessBudget);
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(TtsAudioHandler.snapshotFreshnessBudget);
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    expect(player.snapshotCalls, 2);
    expect(values, isEmpty);
    first.complete((position: const Duration(milliseconds: 100), index: 0));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(player.snapshotCalls, 3);
    expect(values.last, player.snapshotValue);
    second.complete((position: const Duration(milliseconds: 200), index: 0));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(values.last, player.snapshotValue);
    final recoveredCalls = player.snapshotCalls;
    await tester.pump(const Duration(seconds: 10));
    expect(player.snapshotCalls, recoveredCalls);
    unawaited(subscription.cancel());
    await tester.pump();
  });

  testWidgets('a late paused response does not start a polling loop',
      (tester) async {
    final player = _FakeAudioPlayerController();
    final handler = TtsAudioHandler(
      player: player,
      monotonicNow: () => Duration.zero,
    );
    final slow = Completer<SourcePositionSnapshot?>();
    player.snapshotQueue.add(slow);
    final values = <SourcePositionSnapshot?>[];
    final subscription = handler.sourcePositionSnapshots().listen(values.add);
    await tester.pump();
    await tester.pump(TtsAudioHandler.pausedSnapshotBudget);
    expect(values, isEmpty);
    slow.complete((position: const Duration(milliseconds: 100), index: 0));
    player.snapshotValue =
        (position: const Duration(milliseconds: 200), index: 0);
    await tester.pump();
    expect(player.snapshotCalls, 1);
    await tester.pump(const Duration(seconds: 1));
    expect(player.snapshotCalls, 2);
    expect(values.last, player.snapshotValue);
    await tester.pump(const Duration(seconds: 10));
    expect(player.snapshotCalls, 2);
    unawaited(subscription.cancel());
    await tester.pump();
  });

  testWidgets('paused sampling is event driven and resumes only when ready',
      (tester) async {
    final player = _FakeAudioPlayerController();
    final handler = TtsAudioHandler(
      player: player,
      monotonicNow: () => Duration.zero,
    );
    player.snapshotValue =
        (position: const Duration(milliseconds: 100), index: 0);
    final snapshots = <SourcePositionSnapshot?>[];
    final subscription =
        handler.sourcePositionSnapshots().listen(snapshots.add);
    await tester.pump();
    expect(snapshots.last, player.snapshotValue);
    var calls = player.snapshotCalls;
    await tester.pump(const Duration(seconds: 10));
    expect(player.snapshotCalls, calls,
        reason: 'Paused playback must not poll');

    player.snapshotValue =
        (position: const Duration(milliseconds: 200), index: 0);
    unawaited(handler.seek(const Duration(milliseconds: 200)));
    await tester.pump();
    expect(player.snapshotCalls, greaterThan(calls));
    expect(snapshots.last, player.snapshotValue);
    calls = player.snapshotCalls;
    await tester.pump(const Duration(seconds: 1));
    expect(player.snapshotCalls, calls);

    player.playingValue = true;
    player.playingEvents.add(true);
    await tester.pump();
    calls = player.snapshotCalls;
    await tester.pump(const Duration(milliseconds: 75));
    expect(player.snapshotCalls, greaterThan(calls));

    // A ready player with play-when-ready set may still be suppressed.
    player.nativePlayingOverride = false;
    player.nativeSignals.add(null);
    await tester.pump();
    calls = player.snapshotCalls;
    await tester.pump(const Duration(seconds: 1));
    expect(player.snapshotCalls, calls,
        reason: 'Native isPlaying=false must stop periodic polling');
    player.nativePlayingOverride = true;
    player.nativeSignals.add(null);
    await tester.pump();
    calls = player.snapshotCalls;
    await tester.pump(const Duration(milliseconds: 25));
    expect(player.snapshotCalls, greaterThan(calls));

    player.processingStateValue = ProcessingState.buffering;
    player.playbackEvents.add(PlaybackEvent(
      processingState: ProcessingState.buffering,
      currentIndex: 0,
    ));
    await tester.pump();
    expect(snapshots.last, player.snapshotValue,
        reason: 'Buffering holds the previous native sample');
    calls = player.snapshotCalls;
    await tester.pump(const Duration(seconds: 1));
    expect(player.snapshotCalls, calls, reason: 'Buffering must not poll');

    player.processingStateValue = ProcessingState.ready;
    player.playbackEvents.add(PlaybackEvent(
      processingState: ProcessingState.ready,
      currentIndex: 0,
    ));
    await tester.pump();
    expect(snapshots.last, player.snapshotValue);
    player.playingValue = false;
    player.playingEvents.add(false);
    await tester.pump();
    calls = player.snapshotCalls;
    await tester.pump(const Duration(seconds: 10));
    expect(player.snapshotCalls, calls);
    unawaited(subscription.cancel());
    await tester.pump();
  });

  testWidgets('stuck native requests are bounded and a reset can recover',
      (tester) async {
    final player = _FakeAudioPlayerController()..playingValue = true;
    final handler = TtsAudioHandler(
      player: player,
      monotonicNow: () => Duration.zero,
    );
    final first = Completer<SourcePositionSnapshot?>();
    player.snapshotQueue.add(first);
    final values = <SourcePositionSnapshot?>[];
    final subscription = handler.sourcePositionSnapshots().listen(values.add);
    await tester.pump();
    await tester.pump(TtsAudioHandler.snapshotFreshnessBudget);
    expect(values, isEmpty);
    expect(player.snapshotCalls, 1);

    // Replace the source while the first platform response never arrives.
    handler.invalidatePendingSource();
    handler.setPlaybackDesired(false);
    player.snapshotValue = (position: Duration.zero, index: 0);
    unawaited(handler.playFileQueue(File('/tmp/snapshot-reset.wav'),
        duration: const Duration(seconds: 1), totalDuration: null));
    await tester.pump();
    await tester.pump();
    expect(values.last, player.snapshotValue);
    expect(player.snapshotCalls, greaterThanOrEqualTo(2));

    // A second unanswered request exhausts the global two-call cap.
    final second = Completer<SourcePositionSnapshot?>();
    player.snapshotQueue.add(second);
    player.playingValue = true;
    player.playingEvents.add(true);
    await tester.pump();
    await tester.pump(TtsAudioHandler.snapshotFreshnessBudget);
    final cappedCalls = player.snapshotCalls;
    await tester.pump(const Duration(seconds: 2));
    expect(player.snapshotCalls, cappedCalls);
    expect(values.last, player.snapshotValue);
    handler.invalidatePendingSource();
    handler.setPlaybackDesired(false);
    unawaited(handler.playFileQueue(File('/tmp/snapshot-reset-again.wav'),
        duration: const Duration(seconds: 1), totalDuration: null));
    await tester.pump();
    await tester.pump();
    expect(player.snapshotCalls, cappedCalls,
        reason: 'Source replacement must not discard occupied slots');
    first.complete((position: const Duration(milliseconds: 999), index: 0));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(values.last, player.snapshotValue);
    expect(player.snapshotCalls, greaterThan(cappedCalls));
    second.complete(null);
    unawaited(subscription.cancel());
    await tester.pump();
  });

  testWidgets('snapshot diagnostics distinguish unavailable and timeout',
      (tester) async {
    final player = _FakeAudioPlayerController()..playingValue = true;
    final handler = TtsAudioHandler(
      player: player,
      monotonicNow: () => Duration.zero,
    )..enableSnapshotDiagnostics(true);
    final subscription = handler.sourcePositionSnapshots().listen((_) {});
    await tester.pump();
    expect(handler.snapshotDiagnostics['source.native_unavailable'], 1);
    expect(handler.snapshotDiagnostics['source.unavailable'], 1);
    final pending = Completer<SourcePositionSnapshot?>();
    player.snapshotQueue.add(pending);
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump(TtsAudioHandler.snapshotFreshnessBudget);
    expect(handler.snapshotDiagnostics['source.timeout'], 1);
    expect(handler.snapshotDiagnostics['source.native_unavailable'], 1);
    expect(handler.snapshotDiagnostics['source.unavailable'], 2);
    pending.complete(null);
    unawaited(subscription.cancel());
    await tester.pump();
    handler.enableSnapshotDiagnostics(false);
    expect(handler.snapshotDiagnostics, isEmpty);
  });

  testWidgets('overlapping slow diagnostics do not starve source sampling',
      (tester) async {
    final player = _FakeAudioPlayerController()
      ..playingValue = true
      ..snapshotValue = (position: const Duration(milliseconds: 150), index: 0);
    final handler = TtsAudioHandler(
      player: player,
      monotonicNow: () => Duration.zero,
    )..enableSnapshotDiagnostics(true);
    final values = <SourcePositionSnapshot?>[];
    final subscription = handler.sourcePositionSnapshots().listen(values.add);
    await tester.pump();
    expect(values.last, player.snapshotValue);

    final first = Completer<SourcePositionSnapshot?>();
    final second = Completer<SourcePositionSnapshot?>();
    player.snapshotQueue.addAll([first, second]);
    final firstRead = handler.readSourcePositionSnapshot();
    final secondRead = handler.readSourcePositionSnapshot();
    // A rejected second diagnostic must not consume the fake source response.
    player.snapshotQueue.clear();
    await tester.pump(const Duration(milliseconds: 25));
    expect(values.last, player.snapshotValue,
        reason: 'A diagnostic-only load must leave a slot for the source');
    expect(values, isNot(contains(null)));
    expect(player.snapshotCalls, 3);
    expect(await firstRead, isNull);
    expect(await secondRead, isNull);
    expect(handler.snapshotDiagnostics['source.slot_limit'], isNull);
    expect(handler.snapshotDiagnostics['diagnostic.slot_limit'], 1);

    first.complete(null);
    second.complete(null);
    unawaited(subscription.cancel());
    await tester.pump();
  });

  testWidgets('timed-out diagnostic holds its slot until native completion',
      (tester) async {
    final player = _FakeAudioPlayerController()
      ..snapshotValue = (position: const Duration(milliseconds: 150), index: 0);
    final handler = TtsAudioHandler(
      player: player,
      monotonicNow: () => Duration.zero,
    )..enableSnapshotDiagnostics(true);
    final pending = Completer<SourcePositionSnapshot?>();
    player.snapshotQueue.add(pending);
    final firstRead = handler.readSourcePositionSnapshot();
    await tester.pump(TtsAudioHandler.pausedSnapshotBudget);
    expect(await firstRead, isNull);
    expect(await handler.readSourcePositionSnapshot(), isNull);
    expect(await handler.readSourcePositionSnapshot(), isNull);
    expect(player.snapshotCalls, 1);
    expect(handler.snapshotDiagnostics['diagnostic.slot_limit'], 2);

    handler.invalidatePendingSource();
    handler.setPlaybackDesired(false);
    unawaited(handler.playFileQueue(File('/tmp/diagnostic-slot-reset.wav'),
        duration: const Duration(seconds: 1), totalDuration: null));
    await tester.pump();
    await tester.pump();
    expect(await handler.readSourcePositionSnapshot(), isNull,
        reason: 'Source replacement must not release the diagnostic slot');
    expect(player.snapshotCalls, 1);

    // A failed underlying future also releases the reservation.
    pending.completeError(StateError('native failure'));
    await tester.pump();
    expect(await handler.readSourcePositionSnapshot(), player.snapshotValue);
    expect(player.snapshotCalls, 2);
  });

  testWidgets(
      'highlight trace follows the triggering snapshot through recovery',
      (tester) async {
    var now = Duration.zero;
    final player = _FakeAudioPlayerController()
      ..playingValue = true
      ..snapshotValue = (position: const Duration(milliseconds: 150), index: 0);
    final handler = TtsAudioHandler(player: player, monotonicNow: () => now);
    expect(handler.highlightTrace.enabled, isFalse);
    expect(handler.highlightTrace.entries, isEmpty);
    handler.enableHighlightTrace(capacity: 100);
    final container = ProviderContainer(overrides: [
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    final observed = <TextRange?>[];
    final observer = container.listen<TextRange?>(
      currentSourceHighlightProvider,
      (_, value) => observed.add(value),
    );
    final speech = container.read(ttsServiceProvider) as TtsService;
    speech.attachSourceTimelineForTesting(
      text: 'one two',
      chunks: const ['one two'],
      durations: const [Duration(seconds: 1)],
      timings: const [
        [
          SpokenWordTiming(
            textStart: 0,
            textEnd: 3,
            start: Duration(milliseconds: 100),
            end: Duration(milliseconds: 400),
          ),
          SpokenWordTiming(
            textStart: 4,
            textEnd: 7,
            start: Duration(milliseconds: 500),
            end: Duration(milliseconds: 900),
          ),
        ],
      ],
      handler: handler,
    );
    await tester.pump();
    expect(observed, [const TextRange(start: 0, end: 3)]);
    await tester.pump(const Duration(milliseconds: 25));
    expect(observed, hasLength(1), reason: 'Identical ranges are deduplicated');

    final slow = Completer<SourcePositionSnapshot?>();
    player.snapshotQueue.add(slow);
    await tester.pump(const Duration(milliseconds: 25));
    now = const Duration(microseconds: 10001);
    slow.complete((position: const Duration(milliseconds: 200), index: 0));
    await tester.pump();
    expect(observed, [const TextRange(start: 0, end: 3)]);
    player.snapshotValue =
        (position: const Duration(milliseconds: 600), index: 0);
    await tester.pump(const Duration(milliseconds: 25));
    expect(observed, [
      const TextRange(start: 0, end: 3),
      const TextRange(start: 4, end: 7),
    ]);

    final trace = handler.highlightTrace;
    expect(trace.dropped, 0);
    final deliveries = trace.entries
        .where((entry) => entry.stage == 'provider_delivery')
        .toList();
    expect(deliveries, hasLength(2));
    final ids = deliveries.map((entry) => entry.eventId).toList();
    expect(ids.every((id) => id != null), isTrue);
    expect(ids.toSet(), hasLength(2));
    final emissions = trace.entries
        .where((entry) => entry.stage == 'source_emission')
        .toList();
    HighlightTraceEntry emissionFor(int? id) =>
        emissions.singleWhere((entry) => entry.eventId == id);
    expect(emissionFor(ids[0]).position, const Duration(milliseconds: 150));
    expect(emissionFor(ids[0]).index, 0);
    expect(emissionFor(ids[0]).nativePlaying, isTrue);
    final unavailable = trace.entries.singleWhere((entry) =>
        entry.stage == 'source_unavailable' && entry.reason == 'expired');
    expect(unavailable.position, isNull);
    expect(emissions.any((entry) => entry.eventId == unavailable.eventId),
        isFalse);
    expect(emissionFor(ids[1]).position, const Duration(milliseconds: 600));
    expect(deliveries[0].rangeStart, 0);
    expect(deliveries[0].rangeEnd, 3);
    expect(deliveries[1].rangeStart, 4);
    final expiredCheck = trace.entries.singleWhere((entry) =>
        entry.stage == 'read_check' && entry.eventId == unavailable.eventId);
    expect(expiredCheck.reason, 'expired');
    expect(expiredCheck.elapsed, const Duration(microseconds: 10001));
    for (final id in ids) {
      final emission = emissionFor(id);
      final delivery = deliveries.singleWhere((entry) => entry.eventId == id);
      expect(delivery.sequence, greaterThan(emission.sequence));
      expect(delivery.time, greaterThanOrEqualTo(emission.time));
      expect(
          trace.entries.where((entry) =>
              entry.stage == 'highlight_update' &&
              entry.eventId == id &&
              entry.changed == true),
          hasLength(1));
      expect(
          trace.entries
              .singleWhere((entry) =>
                  entry.stage == 'highlight_set_complete' &&
                  entry.eventId == id)
              .reason,
          'confirmed');
    }
    expect(
        trace.entries.any((entry) =>
            entry.stage == 'highlight_update' &&
            entry.changed == false &&
            entry.reason == 'source'),
        isTrue);
    expect(player.snapshotCalls,
        trace.entries.where((entry) => entry.stage == 'request_start').length,
        reason: 'Tracing must not issue a separate native read');
    player.snapshotValue =
        (position: const Duration(milliseconds: 700), index: 0);
    expect((await handler.readSourcePositionSnapshot())?.position,
        const Duration(milliseconds: 700));
    expect(emissionFor(ids[0]).position, const Duration(milliseconds: 150),
        reason: 'A later diagnostic read is not the triggering snapshot');
    observer.close();
    container.dispose();
    await tester.pump();
  });

  testWidgets('highlight trace is bounded, opt-in and survives disable',
      (tester) async {
    final player = _FakeAudioPlayerController()
      ..playingValue = true
      ..snapshotValue = (position: Duration.zero, index: 0);
    final handler =
        TtsAudioHandler(player: player, monotonicNow: () => Duration.zero);
    expect(() => handler.enableHighlightTrace(capacity: 0), throwsRangeError);
    expect(
        () => handler.enableHighlightTrace(capacity: 10001), throwsRangeError);
    final subscription = handler.sourcePositionSnapshots().listen((_) {});
    await tester.pump();
    expect(handler.highlightTrace.entries, isEmpty);
    handler.enableHighlightTrace(capacity: 3);
    await tester.pump(const Duration(milliseconds: 25));
    final trace = handler.highlightTrace;
    expect(trace.entries, hasLength(3));
    expect(trace.dropped, greaterThan(0));
    expect(() => trace.entries.clear(), throwsUnsupportedError);
    expect(trace.entries.map((e) => e.sequence).toList(),
        orderedEquals(trace.entries.map((e) => e.sequence).toList()..sort()));
    handler.disableHighlightTrace();
    final recorded = handler.highlightTrace.entries.length;
    await tester.pump(const Duration(milliseconds: 50));
    expect(handler.highlightTrace.enabled, isFalse);
    expect(handler.highlightTrace.entries, hasLength(recorded));
    handler.enableHighlightTrace(capacity: 10);
    expect(handler.highlightTrace.entries, isEmpty);
    expect(handler.highlightTrace.dropped, 0);
    unawaited(subscription.cancel());
    await tester.pump();
  });

  testWidgets('disabling highlight trace detaches its provider observer',
      (tester) async {
    final player = _FakeAudioPlayerController()
      ..snapshotValue = (position: const Duration(milliseconds: 150), index: 0);
    final handler =
        TtsAudioHandler(player: player, monotonicNow: () => Duration.zero)
          ..enableHighlightTrace();
    final container = ProviderContainer(overrides: [
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    final speech = container.read(ttsServiceProvider) as TtsService;
    speech.attachSourceTimelineForTesting(
      text: 'one',
      chunks: const ['one'],
      durations: const [Duration(seconds: 1)],
      timings: const [
        [
          SpokenWordTiming(
            textStart: 0,
            textEnd: 3,
            start: Duration(milliseconds: 100),
            end: Duration(milliseconds: 900),
          ),
        ],
      ],
      handler: handler,
    );
    await tester.pump();
    final element =
        container.readProviderElement(currentSourceHighlightProvider);
    expect(element.hasListeners, isTrue);
    handler.disableHighlightTrace();
    expect(element.hasListeners, isFalse,
        reason: 'Trace shutdown must detach immediately, even while paused');
    handler.enableHighlightTrace();
    expect(element.hasListeners, isTrue,
        reason: 'Re-enabling must attach before the next source event');
    expect(
        handler.highlightTrace.entries
            .any((e) => e.stage == 'observer_attached'),
        isTrue);
    handler.disableHighlightTrace();
    expect(element.hasListeners, isFalse);
    container.dispose();
    handler.enableHighlightTrace();
    expect(handler.highlightTrace.entries, isEmpty,
        reason: 'Disposed services must no longer observe trace lifecycle');
    handler.disableHighlightTrace();
    await tester.pump();
  });

  testWidgets('reentrant provider changes mark trace attribution ambiguous',
      (tester) async {
    final player = _FakeAudioPlayerController()
      ..playingValue = true
      ..snapshotValue = (position: const Duration(milliseconds: 150), index: 0);
    final handler =
        TtsAudioHandler(player: player, monotonicNow: () => Duration.zero)
          ..enableHighlightTrace();
    final container = ProviderContainer(overrides: [
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    var changed = false;
    final observer = container.listen<TextRange?>(
      currentSourceHighlightProvider,
      (previous, current) {
        if (!changed && current != null) {
          changed = true;
          final notifier =
              container.read(currentSourceHighlightProvider.notifier);
          notifier.state = null;
          notifier.state = current;
        }
      },
    );
    final speech = container.read(ttsServiceProvider) as TtsService;
    speech.attachSourceTimelineForTesting(
      text: 'one',
      chunks: const ['one'],
      durations: const [Duration(seconds: 1)],
      timings: const [
        [
          SpokenWordTiming(
              textStart: 0,
              textEnd: 3,
              start: Duration(milliseconds: 100),
              end: Duration(milliseconds: 900)),
        ],
      ],
      handler: handler,
    );
    await tester.pump();
    expect(changed, isTrue);
    expect(
        handler.highlightTrace.entries.any((entry) =>
            entry.stage == 'highlight_set_complete' &&
            entry.reason == 'ambiguous'),
        isTrue);
    observer.close();
    container.dispose();
    await tester.pump();
  });

  testWidgets('trace started mid-request marks the missing request history',
      (tester) async {
    final player = _FakeAudioPlayerController()..playingValue = true;
    final pending = Completer<SourcePositionSnapshot?>();
    player.snapshotQueue.add(pending);
    final handler =
        TtsAudioHandler(player: player, monotonicNow: () => Duration.zero);
    final events = <SourcePositionEvent>[];
    final subscription = handler.sourcePositionEvents().listen(events.add);
    await tester.pump();
    handler.enableHighlightTrace();
    pending.complete((position: const Duration(milliseconds: 123), index: 0));
    await tester.pump();
    expect(events.single.snapshot!.position, const Duration(milliseconds: 123));
    final emission = handler.highlightTrace.entries.single;
    expect(emission.stage, 'source_emission');
    expect(emission.reason, 'trace_started_mid_request');
    expect(emission.eventId, events.single.traceId);
    expect(emission.requestId, isNull);
    unawaited(subscription.cancel());
    await tester.pump();
  });

  testWidgets('trace restart does not reuse an old request identity',
      (tester) async {
    final player = _FakeAudioPlayerController()..playingValue = true;
    final pending = Completer<SourcePositionSnapshot?>();
    player.snapshotQueue.add(pending);
    final handler =
        TtsAudioHandler(player: player, monotonicNow: () => Duration.zero)
          ..enableHighlightTrace();
    final events = <SourcePositionEvent>[];
    final subscription = handler.sourcePositionEvents().listen(events.add);
    await tester.pump();
    final oldId = handler.highlightTrace.entries.single.eventId;
    handler.disableHighlightTrace();
    handler.enableHighlightTrace();
    pending.complete((position: const Duration(milliseconds: 123), index: 0));
    await tester.pump();
    final emission = handler.highlightTrace.entries.single;
    expect(emission.reason, 'trace_started_mid_request');
    expect(emission.eventId, isNot(oldId));
    expect(emission.eventId, events.single.traceId);
    expect(emission.requestId, isNull);
    unawaited(subscription.cancel());
    await tester.pump();
  });

  testWidgets('trace records timeout without accepting a late native result',
      (tester) async {
    final player = _FakeAudioPlayerController()..playingValue = true;
    final pending = Completer<SourcePositionSnapshot?>();
    player.snapshotQueue.add(pending);
    final handler =
        TtsAudioHandler(player: player, monotonicNow: () => Duration.zero)
          ..enableHighlightTrace();
    final events = <SourcePositionEvent>[];
    final subscription = handler.sourcePositionEvents().listen(events.add);
    await tester.pump();
    await tester.pump(TtsAudioHandler.snapshotFreshnessBudget);
    expect(events, isEmpty);
    final emission = handler.highlightTrace.entries
        .singleWhere((entry) => entry.stage == 'source_unavailable');
    expect(emission.reason, 'timeout');
    expect(emission.eventId, isNotNull);
    expect(emission.position, isNull);
    pending.complete((position: const Duration(milliseconds: 999), index: 0));
    await tester.pump();
    expect(events, isEmpty);
    unawaited(subscription.cancel());
    await tester.pump();
  });

  testWidgets('mid-request trace retains the timeout reason and marks a gap',
      (tester) async {
    final player = _FakeAudioPlayerController()..playingValue = true;
    final pending = Completer<SourcePositionSnapshot?>();
    player.snapshotQueue.add(pending);
    final handler =
        TtsAudioHandler(player: player, monotonicNow: () => Duration.zero);
    final events = <SourcePositionEvent>[];
    final subscription = handler.sourcePositionEvents().listen(events.add);
    await tester.pump();
    handler.enableHighlightTrace();
    await tester.pump(TtsAudioHandler.snapshotFreshnessBudget);
    expect(events, isEmpty);
    final failure = handler.highlightTrace.entries.single;
    expect(failure.stage, 'source_unavailable');
    expect(failure.reason, 'timeout');
    expect(failure.incomplete, isTrue);
    expect(failure.eventId, isNotNull);
    pending.complete(null);
    unawaited(subscription.cancel());
    await tester.pump();
  });

  testWidgets('traced delivery expiry remains fail closed', (tester) async {
    var reads = 0;
    final player = _FakeAudioPlayerController()
      ..playingValue = true
      ..snapshotValue = (position: const Duration(milliseconds: 100), index: 0);
    final handler = TtsAudioHandler(
      player: player,
      monotonicNow: () =>
          ++reads <= 2 ? Duration.zero : const Duration(microseconds: 10001),
    )..enableHighlightTrace();
    final values = <SourcePositionSnapshot?>[];
    final subscription = handler.sourcePositionSnapshots().listen(values.add);
    await tester.pump();
    expect(values, isEmpty);
    final entries = handler.highlightTrace.entries;
    expect(
        entries.singleWhere((e) => e.stage == 'read_check').reason, 'accepted');
    final delivery = entries.singleWhere((e) => e.stage == 'delivery_check');
    expect(delivery.reason, 'expired');
    expect(delivery.elapsed, const Duration(microseconds: 10001));
    final emission =
        entries.singleWhere((e) => e.stage == 'source_unavailable');
    expect(emission.eventId, delivery.eventId);
    expect(emission.reason, 'expired');
    expect(emission.position, isNull);
    unawaited(subscription.cancel());
    await tester.pump();
  });

  testWidgets('trace identifies invalidation and discards cancelled requests',
      (tester) async {
    final player = _FakeAudioPlayerController()
      ..playingValue = true
      ..snapshotValue = (position: const Duration(milliseconds: 150), index: 0);
    final first = Completer<SourcePositionSnapshot?>();
    player.snapshotQueue.add(first);
    final handler =
        TtsAudioHandler(player: player, monotonicNow: () => Duration.zero)
          ..enableHighlightTrace();
    final events = <SourcePositionEvent>[];
    final subscription = handler.sourcePositionEvents().listen(events.add);
    await tester.pump();
    player.nativeSignals.add(null);
    await tester.pump();
    expect(events, isEmpty,
        reason: 'Playback wakeups must not emit a clearing event');
    first.complete((position: const Duration(milliseconds: 10), index: 0));
    await tester.pump();
    expect(events.last.snapshot, player.snapshotValue);
    expect(
        handler.highlightTrace.entries.any(
            (e) => e.stage == 'source_discarded' && e.reason == 'invalidated'),
        isTrue);

    final pending = Completer<SourcePositionSnapshot?>();
    player.snapshotQueue.add(pending);
    await tester.pump(const Duration(milliseconds: 25));
    unawaited(subscription.cancel());
    await tester.pump();
    final emitted = events.length;
    pending.complete((position: const Duration(milliseconds: 20), index: 0));
    await tester.pump();
    expect(events, hasLength(emitted));
    expect(
        handler.highlightTrace.entries.any(
            (e) => e.stage == 'source_discarded' && e.reason == 'cancelled'),
        isTrue);
  });

  testWidgets('diagnostic snapshot cannot clear an in-flight highlight sample',
      (tester) async {
    final player = _FakeAudioPlayerController()
      ..playingValue = true
      ..snapshotValue = (position: const Duration(milliseconds: 150), index: 0);
    final handler = TtsAudioHandler(
      player: player,
      monotonicNow: () => Duration.zero,
    )..enableSnapshotDiagnostics(true);
    final container = ProviderContainer(overrides: [
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    final changes = <TextRange?>[];
    final changeSub = container.listen<TextRange?>(
      currentSourceHighlightProvider,
      (_, value) => changes.add(value),
    );
    final speech = container.read(ttsServiceProvider) as TtsService;
    speech.attachSourceTimelineForTesting(
      text: 'one',
      chunks: const ['one'],
      durations: const [Duration(seconds: 1)],
      timings: const [
        [
          SpokenWordTiming(
            textStart: 0,
            textEnd: 3,
            start: Duration(milliseconds: 100),
            end: Duration(milliseconds: 900),
          ),
        ],
      ],
      handler: handler,
    );
    await tester.pump();
    expect(container.read(currentSourceHighlightProvider),
        const TextRange(start: 0, end: 3));
    changes.clear();
    final sampled = Completer<SourcePositionSnapshot?>();
    player.snapshotQueue.add(sampled);
    await tester.pump(const Duration(milliseconds: 25));
    final diagnostic = handler.readSourcePositionSnapshot();
    await tester.pump();
    expect(await diagnostic, player.snapshotValue);
    sampled.complete(player.snapshotValue);
    await tester.pump();
    expect(container.read(currentSourceHighlightProvider),
        const TextRange(start: 0, end: 3));
    expect(changes, isEmpty,
        reason:
            'An independent fresh read must not clear the current source range');
    expect(handler.snapshotDiagnostics['source.superseded'], isNull);
    expect(handler.snapshotDiagnostics['source.emitted_null'], isNull);
    changeSub.close();
    container.dispose();
    await tester.pump();
  });

  testWidgets('buffer-only playback events do not clear a current highlight',
      (tester) async {
    final player = _FakeAudioPlayerController()
      ..playingValue = true
      ..snapshotValue = (position: const Duration(milliseconds: 150), index: 0);
    final handler = TtsAudioHandler(
      player: player,
      monotonicNow: () => Duration.zero,
    )..enableSnapshotDiagnostics(true);
    final baseline = PlaybackEvent(
      processingState: ProcessingState.ready,
      updateTime: DateTime.fromMillisecondsSinceEpoch(123456),
      updatePosition: const Duration(milliseconds: 150),
      currentIndex: 0,
      bufferedPosition: const Duration(milliseconds: 400),
    );
    player.playbackEvents.add(baseline);
    final container = ProviderContainer(overrides: [
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    final changes = <TextRange?>[];
    final changeSub = container.listen<TextRange?>(
      currentSourceHighlightProvider,
      (_, value) => changes.add(value),
    );
    final speech = container.read(ttsServiceProvider) as TtsService;
    speech.attachSourceTimelineForTesting(
      text: 'one',
      chunks: const ['one'],
      durations: const [Duration(seconds: 1)],
      timings: const [
        [
          SpokenWordTiming(
              textStart: 0,
              textEnd: 3,
              start: Duration(milliseconds: 100),
              end: Duration(milliseconds: 900))
        ],
      ],
      handler: handler,
    );
    await tester.pump();
    expect(container.read(currentSourceHighlightProvider),
        const TextRange(start: 0, end: 3));
    changes.clear();
    final sampled = Completer<SourcePositionSnapshot?>();
    player.snapshotQueue.add(sampled);
    await tester.pump(const Duration(milliseconds: 25));
    player.playbackEvents.add(baseline.copyWith(
      bufferedPosition: const Duration(milliseconds: 700),
    ));
    sampled.complete(player.snapshotValue);
    await tester.pump();
    expect(changes, isEmpty,
        reason: 'Buffer growth alone does not change the sampled media clock');
    var invalidations = handler.snapshotDiagnostics['invalidations'] ?? 0;
    player.playbackEvents.add(baseline.copyWith(
      updatePosition: const Duration(milliseconds: 500),
    ));
    await tester.pump();
    expect(changes, isEmpty,
        reason: 'A clock event must not clear the held highlight');
    expect(handler.snapshotDiagnostics['invalidations'], ++invalidations);
    changes.clear();
    player.playbackEvents.add(baseline.copyWith(
      updatePosition: const Duration(milliseconds: 500),
      updateTime: baseline.updateTime.add(const Duration(milliseconds: 1)),
    ));
    await tester.pump();
    expect(changes, isEmpty);
    expect(handler.snapshotDiagnostics['invalidations'], ++invalidations,
        reason: 'A changed clock anchor must invalidate in-flight reads');
    changes.clear();
    player.playbackEvents.add(baseline.copyWith(
      currentIndex: 1,
      updatePosition: const Duration(milliseconds: 500),
      updateTime: baseline.updateTime.add(const Duration(milliseconds: 1)),
    ));
    await tester.pump();
    expect(changes, isEmpty);
    expect(handler.snapshotDiagnostics['invalidations'], ++invalidations,
        reason: 'A media item transition must invalidate in-flight reads');
    changes.clear();
    player.playbackEvents.add(baseline.copyWith(
      currentIndex: 1,
      updatePosition: const Duration(milliseconds: 500),
      updateTime: baseline.updateTime.add(const Duration(milliseconds: 1)),
      androidAudioSessionId: 7,
    ));
    await tester.pump();
    expect(changes, isEmpty);
    expect(handler.snapshotDiagnostics['invalidations'], ++invalidations,
        reason: 'A changed audio session must invalidate in-flight reads');
    changeSub.close();
    container.dispose();
    await tester.pump();
  });

  testWidgets('highlight sample cannot invalidate an in-flight diagnostic read',
      (tester) async {
    final player = _FakeAudioPlayerController()
      ..playingValue = true
      ..snapshotValue = (position: const Duration(milliseconds: 150), index: 0);
    final handler = TtsAudioHandler(
      player: player,
      monotonicNow: () => Duration.zero,
    );
    final snapshots = <SourcePositionSnapshot?>[];
    final subscription =
        handler.sourcePositionSnapshots().listen(snapshots.add);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 24));
    final pending = Completer<SourcePositionSnapshot?>();
    player.snapshotQueue.add(pending);
    final diagnostic = handler.readSourcePositionSnapshot();
    await tester.pump(const Duration(milliseconds: 1));
    expect(snapshots.last, player.snapshotValue);
    pending.complete(player.snapshotValue);
    await tester.pump();
    expect(await diagnostic, player.snapshotValue);
    expect(snapshots, isNot(contains(null)));
    unawaited(subscription.cancel());
    await tester.pump();
  });

  testWidgets('managed source samples the native player on successive frames',
      (tester) async {
    final player = _FakeAudioPlayerController()
      ..playingValue = true
      ..snapshotValue = (position: const Duration(milliseconds: 100), index: 0);
    final handler =
        TtsAudioHandler(player: player, monotonicNow: () => Duration.zero);
    final container = ProviderContainer(overrides: [
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    addTearDown(container.dispose);
    final speech = container.read(ttsServiceProvider) as TtsService;
    speech.attachSourceTimelineForTesting(
      text: 'one two',
      chunks: const ['one two'],
      durations: const [Duration(seconds: 1)],
      timings: const [
        [
          SpokenWordTiming(
              textStart: 0,
              textEnd: 3,
              start: Duration(milliseconds: 100),
              end: Duration(milliseconds: 200)),
          SpokenWordTiming(
              textStart: 4,
              textEnd: 7,
              start: Duration(milliseconds: 400),
              end: Duration(milliseconds: 500),
              hasReliableEnd: false),
        ]
      ],
      handler: handler,
    );
    await tester.pump();
    expect(container.read(currentSourceHighlightProvider),
        const TextRange(start: 0, end: 3));
    var calls = player.snapshotCalls;
    player.snapshotValue =
        (position: const Duration(milliseconds: 300), index: 0);
    await tester.pump(const Duration(milliseconds: 16));
    expect(player.snapshotCalls, calls + 1);
    expect(container.read(currentSourceHighlightProvider),
        const TextRange(start: 0, end: 3),
        reason: 'The prior onset is held across its reported end');
    calls = player.snapshotCalls;
    player.snapshotValue =
        (position: const Duration(milliseconds: 400), index: 0);
    await tester.pump(const Duration(milliseconds: 16));
    expect(player.snapshotCalls, calls + 1);
    expect(container.read(currentSourceHighlightProvider),
        const TextRange(start: 4, end: 7),
        reason: 'The whole reported onset-only range is selected');
    calls = player.snapshotCalls;
    await tester.pump(const Duration(milliseconds: 8));
    expect(player.snapshotCalls, calls + 1,
        reason: 'Sampling follows actual frames rather than a 25ms timer');
    container.dispose();
    await tester.pump();
  });

  testWidgets('frames during a native read coalesce into one fresh read',
      (tester) async {
    final pending = Completer<SourcePositionSnapshot?>();
    final player = _FakeAudioPlayerController()
      ..playingValue = true
      ..snapshotValue = (position: const Duration(milliseconds: 500), index: 0)
      ..snapshotQueue.add(pending);
    var now = Duration.zero;
    final handler = TtsAudioHandler(player: player, monotonicNow: () => now)
      ..enableHighlightTrace();
    final ticks = StreamController<bool>.broadcast(sync: true);
    final events = <SourcePositionEvent>[];
    final subscription = handler
        .sourcePositionEvents(frameTicks: ticks.stream)
        .listen(events.add);
    await tester.pump();
    expect(player.snapshotCalls, 1);
    for (var i = 0; i < 5; i++) {
      ticks.add(false);
    }
    await tester.pump();
    expect(player.snapshotCalls, 1,
        reason: 'Frames must not start overlapping source-lane reads');
    now = const Duration(milliseconds: 3);
    pending.complete((position: const Duration(milliseconds: 100), index: 0));
    await tester.pump();
    expect(player.snapshotCalls, 2,
        reason: 'One fresh read starts without waiting for another frame');
    expect(events.map((event) => event.snapshot?.position), [
      const Duration(milliseconds: 100),
      const Duration(milliseconds: 500),
    ]);
    final starts = handler.highlightTrace.entries
        .where((entry) => entry.stage == 'request_start')
        .toList();
    expect(starts, hasLength(2));
    expect(starts[0].requestId, isNot(starts[1].requestId));
    final reads = handler.highlightTrace.entries
        .where((entry) => entry.stage == 'read_check')
        .toList();
    expect(reads.map((entry) => entry.reason), ['accepted', 'accepted']);
    expect(
        reads.every((entry) =>
            entry.elapsed! <= TtsAudioHandler.snapshotFreshnessBudget),
        isTrue);
    final deliveries = handler.highlightTrace.entries
        .where((entry) => entry.stage == 'delivery_check')
        .toList();
    expect(deliveries.map((entry) => entry.reason), ['accepted', 'accepted']);
    expect(
        deliveries.every((entry) =>
            entry.elapsed! <= TtsAudioHandler.snapshotFreshnessBudget),
        isTrue);
    await tester.pump(const Duration(milliseconds: 100));
    expect(player.snapshotCalls, 2,
        reason: 'A burst of frames must not create a polling loop');
    unawaited(subscription.cancel());
    await tester.pump();
    await ticks.close();
  });

  testWidgets('coalesced frame retries an expired read without accepting it',
      (tester) async {
    final pending = Completer<SourcePositionSnapshot?>();
    final player = _FakeAudioPlayerController()
      ..playingValue = true
      ..snapshotValue = (position: const Duration(milliseconds: 500), index: 0)
      ..snapshotQueue.add(pending);
    var now = Duration.zero;
    final handler = TtsAudioHandler(player: player, monotonicNow: () => now)
      ..enableHighlightTrace();
    final ticks = StreamController<bool>.broadcast(sync: true);
    final events = <SourcePositionEvent>[];
    final subscription = handler
        .sourcePositionEvents(frameTicks: ticks.stream)
        .listen(events.add);
    await tester.pump();
    ticks.add(false);
    now = const Duration(milliseconds: 11);
    pending.complete((position: const Duration(milliseconds: 100), index: 0));
    await tester.pump();
    expect(player.snapshotCalls, 2);
    expect(events.single.snapshot, player.snapshotValue);
    expect(
        handler.highlightTrace.entries.any((entry) =>
            entry.stage == 'read_check' &&
            entry.reason == 'expired' &&
            entry.elapsed! > TtsAudioHandler.snapshotFreshnessBudget),
        isTrue);
    expect(
        handler.highlightTrace.entries.any((entry) =>
            entry.stage == 'source_unavailable' && entry.reason == 'expired'),
        isTrue);
    unawaited(subscription.cancel());
    await tester.pump();
    await ticks.close();
  });

  testWidgets('coalesced frames keep timed-out native calls bounded',
      (tester) async {
    final first = Completer<SourcePositionSnapshot?>();
    final second = Completer<SourcePositionSnapshot?>();
    final player = _FakeAudioPlayerController()
      ..playingValue = true
      ..snapshotValue = (position: const Duration(milliseconds: 500), index: 0)
      ..snapshotQueue.addAll([first, second]);
    final handler =
        TtsAudioHandler(player: player, monotonicNow: () => Duration.zero)
          ..enableSnapshotDiagnostics(true)
          ..enableHighlightTrace();
    final ticks = StreamController<bool>.broadcast(sync: true);
    final events = <SourcePositionEvent>[];
    final subscription = handler
        .sourcePositionEvents(frameTicks: ticks.stream)
        .listen(events.add);
    await tester.pump();
    ticks.add(false);
    ticks.add(false);
    await tester.pump(TtsAudioHandler.snapshotFreshnessBudget);
    expect(player.snapshotCalls, 2,
        reason: 'A queued frame triggers a fresh request after timeout');
    ticks.add(false);
    ticks.add(false);
    await tester.pump(TtsAudioHandler.snapshotFreshnessBudget);
    expect(player.snapshotCalls, 2,
        reason: 'Timed-out native calls still occupy both slots');
    expect(handler.snapshotDiagnostics['source.slot_limit'], 1);
    expect(events, isEmpty, reason: 'Unavailable samples emit no null');
    await tester.pump(const Duration(milliseconds: 100));
    expect(player.snapshotCalls, 2);
    first.complete((position: const Duration(milliseconds: 100), index: 0));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 25));
    expect(player.snapshotCalls, 3);
    expect(events.single.snapshot, player.snapshotValue);
    second.complete((position: const Duration(milliseconds: 200), index: 0));
    await tester.pump();
    expect(events.single.snapshot, player.snapshotValue,
        reason: 'Late native results cannot replace the fresh sample');
    unawaited(subscription.cancel());
    await tester.pump();
    await ticks.close();
  });

  for (final state in [
    'paused',
    'suppressed',
    'background',
    'cancelled',
    'replaced'
  ]) {
    testWidgets('queued frame is dropped when $state before completion',
        (tester) async {
      final pending = Completer<SourcePositionSnapshot?>();
      final player = _FakeAudioPlayerController()
        ..playingValue = true
        ..snapshotValue =
            (position: const Duration(milliseconds: 500), index: 0)
        ..snapshotQueue.add(pending);
      final handler =
          TtsAudioHandler(player: player, monotonicNow: () => Duration.zero);
      final ticks = StreamController<bool>.broadcast(sync: true);
      final events = <SourcePositionEvent>[];
      var foreground = true;
      final subscription = handler
          .sourcePositionEvents(
              frameTicks: ticks.stream, canSample: () => foreground)
          .listen(events.add);
      await tester.pump();
      ticks.add(false);
      ticks.add(false);
      if (state == 'paused') player.playingValue = false;
      if (state == 'suppressed') player.nativePlayingOverride = false;
      if (state == 'background') foreground = false;
      if (state == 'replaced') handler.invalidatePendingSource();
      if (state == 'cancelled') {
        unawaited(subscription.cancel());
        await tester.pump();
      }
      pending.complete((position: const Duration(milliseconds: 100), index: 0));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(player.snapshotCalls, 1,
          reason: 'No queued frame may restart sampling while $state');
      if (state == 'replaced') {
        expect(events, hasLength(1));
        expect(events.single.snapshot, isNull,
            reason: 'Source replacement explicitly clears the old highlight');
      }
      if (state == 'background') {
        expect(events, isEmpty);
        foreground = true;
        ticks.add(true);
        await tester.pump();
        expect(player.snapshotCalls, 2);
        expect(events.single.snapshot, player.snapshotValue);
      }
      if (state != 'cancelled') {
        unawaited(subscription.cancel());
        await tester.pump();
      }
      await ticks.close();
    });
  }

  testWidgets('forced lifecycle refresh and frames share one follow-up read',
      (tester) async {
    final pending = Completer<SourcePositionSnapshot?>();
    final player = _FakeAudioPlayerController()
      ..playingValue = true
      ..snapshotValue = (position: const Duration(milliseconds: 500), index: 0)
      ..snapshotQueue.add(pending);
    final handler =
        TtsAudioHandler(player: player, monotonicNow: () => Duration.zero)
          ..enableHighlightTrace();
    final ticks = StreamController<bool>.broadcast(sync: true);
    final events = <SourcePositionEvent>[];
    final subscription = handler
        .sourcePositionEvents(frameTicks: ticks.stream)
        .listen(events.add);
    await tester.pump();
    ticks.add(false);
    ticks.add(true);
    ticks.add(false);
    ticks.add(false);
    pending.complete((position: const Duration(milliseconds: 100), index: 0));
    await tester.pump();
    expect(player.snapshotCalls, 2);
    expect(events.single.snapshot, player.snapshotValue);
    expect(
        handler.highlightTrace.entries.any((entry) =>
            entry.stage == 'source_discarded' && entry.reason == 'invalidated'),
        isTrue);
    await tester.pump(const Duration(milliseconds: 100));
    expect(player.snapshotCalls, 2);
    unawaited(subscription.cancel());
    await tester.pump();
    await ticks.close();
  });

  testWidgets(
      'revision invalidation replaces a queued frame with one fresh read',
      (tester) async {
    final pending = Completer<SourcePositionSnapshot?>();
    final player = _FakeAudioPlayerController()
      ..playingValue = true
      ..snapshotValue = (position: const Duration(milliseconds: 500), index: 0)
      ..snapshotQueue.add(pending);
    final handler =
        TtsAudioHandler(player: player, monotonicNow: () => Duration.zero)
          ..enableHighlightTrace();
    final ticks = StreamController<bool>.broadcast(sync: true);
    final events = <SourcePositionEvent>[];
    final subscription = handler
        .sourcePositionEvents(frameTicks: ticks.stream)
        .listen(events.add);
    await tester.pump();
    ticks.add(false);
    ticks.add(false);
    final speed = handler.setPlaybackSpeed(1.5);
    await tester.pump();
    await speed;
    expect(player.snapshotCalls, 1);
    pending.complete((position: const Duration(milliseconds: 100), index: 0));
    await tester.pump();
    expect(player.snapshotCalls, 2);
    expect(events.single.snapshot, player.snapshotValue);
    expect(
        handler.highlightTrace.entries.any((entry) =>
            entry.stage == 'source_discarded' && entry.reason == 'invalidated'),
        isTrue);
    await tester.pump(const Duration(milliseconds: 100));
    expect(player.snapshotCalls, 2);
    unawaited(subscription.cancel());
    await tester.pump();
    await ticks.close();
  });

  testWidgets(
      'source frame sampling stops in background, pause and suppression',
      (tester) async {
    final player = _FakeAudioPlayerController()
      ..playingValue = true
      ..snapshotValue = (position: const Duration(milliseconds: 100), index: 0);
    final handler =
        TtsAudioHandler(player: player, monotonicNow: () => Duration.zero);
    final container = ProviderContainer(overrides: [
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    addTearDown(container.dispose);
    final speech = container.read(ttsServiceProvider) as TtsService;
    speech.attachSourceTimelineForTesting(
      text: 'one',
      chunks: const ['one'],
      durations: const [Duration(seconds: 1)],
      timings: const [
        [
          SpokenWordTiming(
              textStart: 0,
              textEnd: 3,
              start: Duration.zero,
              end: Duration(seconds: 1))
        ]
      ],
      handler: handler,
    );
    await tester.pump();
    speech.didChangeAppLifecycleState(AppLifecycleState.paused);
    var calls = player.snapshotCalls;
    player.nativeSignals.add(null);
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 100));
    expect(player.snapshotCalls, calls, reason: 'Background must not poll');
    speech.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await tester.pump();
    expect(player.snapshotCalls, greaterThan(calls),
        reason: 'Resume requests a fresh snapshot');
    player.playingValue = false;
    player.playingEvents.add(false);
    await tester.pump();
    calls = player.snapshotCalls;
    await tester.pump(const Duration(milliseconds: 100));
    expect(player.snapshotCalls, calls,
        reason: 'Paused playback must not poll');
    player.playingValue = true;
    player.playingEvents.add(true);
    player.nativePlayingOverride = false;
    player.nativeSignals.add(null);
    await tester.pump();
    calls = player.snapshotCalls;
    await tester.pump(const Duration(milliseconds: 100));
    expect(player.snapshotCalls, calls,
        reason: 'Native suppression must stop the ticker');
    player.nativePlayingOverride = true;
    player.nativeSignals.add(null);
    await tester.pump();
    calls = player.snapshotCalls;
    await tester.pump(const Duration(milliseconds: 16));
    expect(player.snapshotCalls, greaterThan(calls));
    container.dispose();
    await tester.pump();
    calls = player.snapshotCalls;
    await tester.pump(const Duration(milliseconds: 100));
    expect(player.snapshotCalls, calls,
        reason: 'Disposal must stop frame sampling');
  });

  testWidgets('native wakeup resumes frame sampling after a timed-out read',
      (tester) async {
    final player = _FakeAudioPlayerController()
      ..playingValue = true
      ..nativePlayingOverride = false
      ..snapshotValue = (position: const Duration(milliseconds: 100), index: 0);
    final handler = TtsAudioHandler(
      player: player,
      monotonicNow: () => Duration.zero,
    )
      ..enableSnapshotDiagnostics(true)
      ..enableHighlightTrace();
    final container = ProviderContainer(overrides: [
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    addTearDown(container.dispose);
    final changes = <TextRange?>[];
    final observer = container.listen<TextRange?>(
        currentSourceHighlightProvider, (_, value) => changes.add(value));
    final speech = container.read(ttsServiceProvider) as TtsService;
    speech.attachSourceTimelineForTesting(
      text: 'one two',
      chunks: const ['one two'],
      durations: const [Duration(seconds: 1)],
      timings: const [
        [
          SpokenWordTiming(
              textStart: 0,
              textEnd: 3,
              start: Duration.zero,
              end: Duration(milliseconds: 300)),
          SpokenWordTiming(
              textStart: 4,
              textEnd: 7,
              start: Duration(milliseconds: 400),
              end: Duration(seconds: 1)),
        ]
      ],
      handler: handler,
    );
    await tester.pump();
    expect(changes, [const TextRange(start: 0, end: 3)]);
    final initialCalls = player.snapshotCalls;
    await tester.pump(const Duration(milliseconds: 100));
    expect(player.snapshotCalls, initialCalls,
        reason: 'A confirmed suppressed player must not poll');

    final timedOut = Completer<SourcePositionSnapshot?>();
    player.snapshotQueue.add(timedOut);
    player.nativePlayingOverride = true;
    player.snapshotValue = null;
    player.nativeSignals.add(null);
    await tester.pump();
    await tester.pump(TtsAudioHandler.snapshotFreshnessBudget);
    expect(handler.snapshotDiagnostics['source.timeout'], 1);
    expect(changes, [const TextRange(start: 0, end: 3)]);
    final callsBeforeFrame = player.snapshotCalls;
    player.snapshotValue =
        (position: const Duration(milliseconds: 500), index: 0);
    await tester.pump(const Duration(milliseconds: 16));
    expect(player.snapshotCalls, greaterThan(callsBeforeFrame),
        reason: 'The next frame must not wait for the 250ms fallback');
    expect(changes, [
      const TextRange(start: 0, end: 3),
      const TextRange(start: 4, end: 7),
    ]);
    expect(
        handler.highlightTrace.entries.any((entry) =>
            entry.stage == 'source_unavailable' && entry.reason == 'timeout'),
        isTrue);
    timedOut.complete((position: const Duration(milliseconds: 100), index: 0));
    await tester.pump();
    expect(container.read(currentSourceHighlightProvider),
        const TextRange(start: 4, end: 7));
    observer.close();
    container.dispose();
    await tester.pump();
  });

  testWidgets('native resume recovers when its first wakeup sample times out',
      (tester) async {
    final player = _FakeAudioPlayerController()
      ..playingValue = true
      ..nativePlayingOverride = false
      ..snapshotValue = (position: const Duration(milliseconds: 100), index: 0);
    final handler = TtsAudioHandler(
      player: player,
      monotonicNow: () => Duration.zero,
    )
      ..enableHighlightTrace()
      ..enableSnapshotDiagnostics(true);
    final container = ProviderContainer(overrides: [
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    addTearDown(container.dispose);
    final changes = <TextRange?>[];
    final observer = container.listen<TextRange?>(
        currentSourceHighlightProvider, (_, value) => changes.add(value));
    final speech = container.read(ttsServiceProvider) as TtsService;
    speech.attachSourceTimelineForTesting(
      text: 'one two',
      chunks: const ['one two'],
      durations: const [Duration(seconds: 1)],
      timings: const [
        [
          SpokenWordTiming(
              textStart: 0,
              textEnd: 3,
              start: Duration.zero,
              end: Duration(milliseconds: 300)),
          SpokenWordTiming(
              textStart: 4,
              textEnd: 7,
              start: Duration(milliseconds: 400),
              end: Duration(seconds: 1)),
        ]
      ],
      handler: handler,
    );
    await tester.pump();
    expect(container.read(currentSourceHighlightProvider),
        const TextRange(start: 0, end: 3));
    var calls = player.snapshotCalls;
    await tester.pump(const Duration(milliseconds: 100));
    expect(player.snapshotCalls, calls,
        reason: 'Suppression stops frame polling');

    final slow = Completer<SourcePositionSnapshot?>();
    player.snapshotQueue.add(slow);
    player.nativePlayingOverride = true;
    player.snapshotValue =
        (position: const Duration(milliseconds: 500), index: 0);
    player.nativeSignals.add(null);
    await tester.pump();
    expect(player.snapshotCalls, calls + 1);
    await tester.pump(TtsAudioHandler.snapshotFreshnessBudget);
    expect(handler.snapshotDiagnostics['source.timeout'], 1);
    expect(container.read(currentSourceHighlightProvider),
        const TextRange(start: 4, end: 7),
        reason: 'The next frame can recover immediately after the timeout');
    expect(changes, isNot(contains(null)));
    expect(
        handler.highlightTrace.entries.any((entry) =>
            entry.stage == 'source_unavailable' && entry.reason == 'timeout'),
        isTrue);
    calls = player.snapshotCalls;
    await tester.pump(const Duration(milliseconds: 16));
    expect(player.snapshotCalls, calls + 1,
        reason: 'A fresh native isPlaying sample restarts frame polling');
    slow.complete((position: const Duration(milliseconds: 100), index: 0));
    await tester.pump();
    expect(container.read(currentSourceHighlightProvider),
        const TextRange(start: 4, end: 7));
    observer.close();
    container.dispose();
    await tester.pump();
  });

  testWidgets('native wakeup retries unavailable samples on the next frame',
      (tester) async {
    final player = _FakeAudioPlayerController()
      ..playingValue = true
      ..nativePlayingOverride = false
      ..snapshotValue = (position: const Duration(milliseconds: 100), index: 0);
    final handler = TtsAudioHandler(
      player: player,
      monotonicNow: () => Duration.zero,
    )..enableSnapshotDiagnostics(true);
    final container = ProviderContainer(overrides: [
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    addTearDown(container.dispose);
    final changes = <TextRange?>[];
    final observer = container.listen<TextRange?>(
        currentSourceHighlightProvider, (_, value) => changes.add(value));
    final speech = container.read(ttsServiceProvider) as TtsService;
    speech.attachSourceTimelineForTesting(
      text: 'one two',
      chunks: const ['one two'],
      durations: const [Duration(seconds: 1)],
      timings: const [
        [
          SpokenWordTiming(
              textStart: 0,
              textEnd: 3,
              start: Duration.zero,
              end: Duration(milliseconds: 300)),
          SpokenWordTiming(
              textStart: 4,
              textEnd: 7,
              start: Duration(milliseconds: 400),
              end: Duration(seconds: 1)),
        ]
      ],
      handler: handler,
    );
    await tester.pump();
    player.nativePlayingOverride = true;
    player.snapshotValue = null;
    player.nativeSignals.add(null);
    await tester.pump();
    expect(handler.snapshotDiagnostics['source.native_unavailable'],
        greaterThanOrEqualTo(1));
    expect(changes, [const TextRange(start: 0, end: 3)]);
    final calls = player.snapshotCalls;
    player.snapshotValue =
        (position: const Duration(milliseconds: 500), index: 0);
    await tester.pump(const Duration(milliseconds: 16));
    expect(player.snapshotCalls, greaterThan(calls));
    expect(changes, [
      const TextRange(start: 0, end: 3),
      const TextRange(start: 4, end: 7),
    ]);
    observer.close();
    container.dispose();
    await tester.pump();
  });

  testWidgets('frame-driven wakeup retries in 25ms when no frames arrive',
      (tester) async {
    final player = _FakeAudioPlayerController()
      ..playingValue = true
      ..nativePlayingOverride = false
      ..snapshotValue = (position: const Duration(milliseconds: 100), index: 0);
    final handler = TtsAudioHandler(
      player: player,
      monotonicNow: () => Duration.zero,
    )..enableSnapshotDiagnostics(true);
    final ticks = StreamController<bool>.broadcast(sync: true);
    final events = <SourcePositionEvent>[];
    final subscription = handler
        .sourcePositionEvents(frameTicks: ticks.stream)
        .listen(events.add);
    await tester.pump();
    expect(events.single.nativePlaying, isFalse);
    player.nativePlayingOverride = true;
    player.snapshotValue = null;
    player.nativeSignals.add(null);
    await tester.pump();
    expect(events, hasLength(1), reason: 'An unavailable sample emits no null');
    expect(handler.snapshotDiagnostics['source.native_unavailable'], 1);
    var calls = player.snapshotCalls;
    for (var i = 0; i < 3; i++) {
      await tester.pump(const Duration(milliseconds: 24));
      expect(player.snapshotCalls, calls);
      await tester.pump(const Duration(milliseconds: 1));
      expect(player.snapshotCalls, ++calls);
      expect(events, hasLength(1));
    }
    player.snapshotValue =
        (position: const Duration(milliseconds: 500), index: 0);
    await tester.pump(const Duration(milliseconds: 24));
    expect(player.snapshotCalls, calls);
    await tester.pump(const Duration(milliseconds: 1));
    expect(player.snapshotCalls, calls + 1);
    expect(events.last.snapshot, player.snapshotValue);
    expect(events.last.nativePlaying, isTrue);
    unawaited(subscription.cancel());
    await tester.pump();
    await ticks.close();
  });

  testWidgets('stopped-ticker recovery stays capped until a native slot frees',
      (tester) async {
    final player = _FakeAudioPlayerController()
      ..playingValue = true
      ..nativePlayingOverride = false
      ..snapshotValue = (position: const Duration(milliseconds: 100), index: 0);
    final handler = TtsAudioHandler(
      player: player,
      monotonicNow: () => Duration.zero,
    )..enableSnapshotDiagnostics(true);
    final container = ProviderContainer(overrides: [
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    addTearDown(container.dispose);
    final speech = container.read(ttsServiceProvider) as TtsService;
    speech.attachSourceTimelineForTesting(
      text: 'one two',
      chunks: const ['one two'],
      durations: const [Duration(seconds: 1)],
      timings: const [
        [
          SpokenWordTiming(
              textStart: 0,
              textEnd: 3,
              start: Duration.zero,
              end: Duration(milliseconds: 300)),
          SpokenWordTiming(
              textStart: 4,
              textEnd: 7,
              start: Duration(milliseconds: 400),
              end: Duration(seconds: 1)),
        ]
      ],
      handler: handler,
    );
    await tester.pump();
    final initialCalls = player.snapshotCalls;
    final first = Completer<SourcePositionSnapshot?>();
    final second = Completer<SourcePositionSnapshot?>();
    player.snapshotQueue.addAll([first, second]);
    player.nativePlayingOverride = true;
    player.snapshotValue =
        (position: const Duration(milliseconds: 500), index: 0);
    player.nativeSignals.add(null);
    await tester.pump();
    await tester.pump(TtsAudioHandler.snapshotFreshnessBudget);
    await tester.pump(const Duration(milliseconds: 250));
    expect(player.snapshotCalls, initialCalls + 2);
    await tester.pump(TtsAudioHandler.snapshotFreshnessBudget);
    await tester.pump(const Duration(milliseconds: 250));
    expect(handler.snapshotDiagnostics['source.slot_limit'], 1);
    await tester.pump(const Duration(seconds: 1));
    expect(player.snapshotCalls, initialCalls + 2,
        reason: 'Unfinished native calls must continue to occupy both slots');
    expect(container.read(currentSourceHighlightProvider),
        const TextRange(start: 0, end: 3));
    first.complete((position: const Duration(milliseconds: 100), index: 0));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(player.snapshotCalls, greaterThan(initialCalls + 2));
    expect(container.read(currentSourceHighlightProvider),
        const TextRange(start: 4, end: 7));
    second.complete((position: const Duration(milliseconds: 100), index: 0));
    await tester.pump();
    expect(container.read(currentSourceHighlightProvider),
        const TextRange(start: 4, end: 7));
    container.dispose();
    await tester.pump();
  });

  testWidgets('backgrounding a stopped-ticker retry prevents native polling',
      (tester) async {
    final player = _FakeAudioPlayerController()
      ..playingValue = true
      ..nativePlayingOverride = false
      ..snapshotValue = (position: const Duration(milliseconds: 100), index: 0);
    final handler =
        TtsAudioHandler(player: player, monotonicNow: () => Duration.zero);
    final container = ProviderContainer(overrides: [
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    addTearDown(container.dispose);
    final speech = container.read(ttsServiceProvider) as TtsService;
    speech.attachSourceTimelineForTesting(
      text: 'one',
      chunks: const ['one'],
      durations: const [Duration(seconds: 1)],
      timings: const [
        [
          SpokenWordTiming(
              textStart: 0,
              textEnd: 3,
              start: Duration.zero,
              end: Duration(seconds: 1)),
        ]
      ],
      handler: handler,
    );
    await tester.pump();
    final slow = Completer<SourcePositionSnapshot?>();
    player.snapshotQueue.add(slow);
    player.nativePlayingOverride = true;
    player.nativeSignals.add(null);
    await tester.pump();
    await tester.pump(TtsAudioHandler.snapshotFreshnessBudget);
    speech.didChangeAppLifecycleState(AppLifecycleState.paused);
    final calls = player.snapshotCalls;
    await tester.pump(const Duration(seconds: 1));
    expect(player.snapshotCalls, calls);
    speech.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await tester.pump();
    expect(player.snapshotCalls, greaterThan(calls));
    slow.complete(null);
    container.dispose();
    await tester.pump();
  });

  testWidgets('confirmed suppression ends wakeup retries', (tester) async {
    final player = _FakeAudioPlayerController()
      ..playingValue = true
      ..nativePlayingOverride = false
      ..snapshotValue = (position: const Duration(milliseconds: 100), index: 0);
    final handler =
        TtsAudioHandler(player: player, monotonicNow: () => Duration.zero);
    final container = ProviderContainer(overrides: [
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    addTearDown(container.dispose);
    final speech = container.read(ttsServiceProvider) as TtsService;
    speech.attachSourceTimelineForTesting(
      text: 'one',
      chunks: const ['one'],
      durations: const [Duration(seconds: 1)],
      timings: const [
        [
          SpokenWordTiming(
              textStart: 0,
              textEnd: 3,
              start: Duration.zero,
              end: Duration(seconds: 1)),
        ]
      ],
      handler: handler,
    );
    await tester.pump();
    player.snapshotValue = null;
    player.nativeSignals.add(null);
    await tester.pump();
    final calls = player.snapshotCalls;
    player.snapshotValue =
        (position: const Duration(milliseconds: 100), index: 0);
    await tester.pump(const Duration(milliseconds: 250));
    expect(player.snapshotCalls, calls + 1);
    await tester.pump(const Duration(seconds: 2));
    expect(player.snapshotCalls, calls + 1,
        reason: 'Native isPlaying=false must stop both ticker and retries');
    container.dispose();
    await tester.pump();
  });

  testWidgets('disposing a pending wakeup retry stops native polling',
      (tester) async {
    final player = _FakeAudioPlayerController()
      ..playingValue = true
      ..nativePlayingOverride = false
      ..snapshotValue = (position: const Duration(milliseconds: 100), index: 0);
    final handler =
        TtsAudioHandler(player: player, monotonicNow: () => Duration.zero);
    final container = ProviderContainer(overrides: [
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    addTearDown(container.dispose);
    final speech = container.read(ttsServiceProvider) as TtsService;
    speech.attachSourceTimelineForTesting(
      text: 'one',
      chunks: const ['one'],
      durations: const [Duration(seconds: 1)],
      timings: const [
        [
          SpokenWordTiming(
              textStart: 0,
              textEnd: 3,
              start: Duration.zero,
              end: Duration(seconds: 1)),
        ]
      ],
      handler: handler,
    );
    await tester.pump();
    final slow = Completer<SourcePositionSnapshot?>();
    player.snapshotQueue.add(slow);
    player.nativePlayingOverride = true;
    player.nativeSignals.add(null);
    await tester.pump();
    await tester.pump(TtsAudioHandler.snapshotFreshnessBudget);
    final calls = player.snapshotCalls;
    container.dispose();
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    expect(player.snapshotCalls, calls);
    slow.complete(null);
    await tester.pump();
    expect(player.snapshotCalls, calls);
  });

  testWidgets('a new frame cancels the fallback retry after recovery',
      (tester) async {
    final player = _FakeAudioPlayerController()
      ..playingValue = true
      ..snapshotValue = (position: const Duration(milliseconds: 100), index: 0);
    final handler =
        TtsAudioHandler(player: player, monotonicNow: () => Duration.zero);
    final ticks = StreamController<bool>.broadcast(sync: true);
    final events = <SourcePositionEvent>[];
    final subscription = handler
        .sourcePositionEvents(frameTicks: ticks.stream)
        .listen(events.add);
    await tester.pump();
    expect(events.last.snapshot, player.snapshotValue);
    final slow = Completer<SourcePositionSnapshot?>();
    player.snapshotQueue.add(slow);
    ticks.add(false);
    await tester.pump();
    await tester.pump(TtsAudioHandler.snapshotFreshnessBudget);
    final calls = player.snapshotCalls;
    ticks.add(false);
    await tester.pump();
    expect(player.snapshotCalls, calls + 1);
    expect(events.last.snapshot, player.snapshotValue);
    await tester.pump(const Duration(seconds: 1));
    expect(player.snapshotCalls, calls + 1,
        reason: 'A successful frame must cancel the pending fallback timer');
    slow.complete(null);
    unawaited(subscription.cancel());
    await tester.pump();
    await ticks.close();
  });

  testWidgets('frame sampling retains the two-call bound after hung requests',
      (tester) async {
    final player = _FakeAudioPlayerController()
      ..playingValue = true
      ..snapshotValue = (position: const Duration(milliseconds: 100), index: 0);
    final handler =
        TtsAudioHandler(player: player, monotonicNow: () => Duration.zero)
          ..enableSnapshotDiagnostics(true);
    final container = ProviderContainer(overrides: [
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    addTearDown(container.dispose);
    final speech = container.read(ttsServiceProvider) as TtsService;
    speech.attachSourceTimelineForTesting(
      text: 'one two',
      chunks: const ['one two'],
      durations: const [Duration(seconds: 1)],
      timings: const [
        [
          SpokenWordTiming(
              textStart: 0,
              textEnd: 3,
              start: Duration.zero,
              end: Duration(milliseconds: 300)),
          SpokenWordTiming(
              textStart: 4,
              textEnd: 7,
              start: Duration(milliseconds: 400),
              end: Duration(seconds: 1)),
        ]
      ],
      handler: handler,
    );
    await tester.pump();
    final initial = player.snapshotCalls;
    final first = Completer<SourcePositionSnapshot?>();
    final second = Completer<SourcePositionSnapshot?>();
    player.snapshotQueue.addAll([first, second]);
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(TtsAudioHandler.snapshotFreshnessBudget);
    await tester.pump(TtsAudioHandler.snapshotFreshnessBudget);
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(player.snapshotCalls, initial + 2,
        reason: 'Timed-out underlying calls still occupy the two slots');
    expect(container.read(currentSourceHighlightProvider),
        const TextRange(start: 0, end: 3));
    expect(handler.snapshotDiagnostics['source.slot_limit'],
        greaterThanOrEqualTo(1));
    player.snapshotValue =
        (position: const Duration(milliseconds: 500), index: 0);
    first.complete((position: const Duration(milliseconds: 100), index: 0));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    expect(container.read(currentSourceHighlightProvider),
        const TextRange(start: 4, end: 7));
    second.complete((position: const Duration(milliseconds: 100), index: 0));
    await tester.pump();
    expect(container.read(currentSourceHighlightProvider),
        const TextRange(start: 4, end: 7),
        reason: 'Late responses cannot overwrite a newer sample');
    container.dispose();
    await tester.pump();
  });

  testWidgets('resume discards a snapshot started before backgrounding',
      (tester) async {
    final player = _FakeAudioPlayerController()
      ..playingValue = true
      ..snapshotValue = (position: const Duration(milliseconds: 100), index: 0);
    final handler =
        TtsAudioHandler(player: player, monotonicNow: () => Duration.zero)
          ..enableHighlightTrace();
    final container = ProviderContainer(overrides: [
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    addTearDown(container.dispose);
    final speech = container.read(ttsServiceProvider) as TtsService;
    speech.attachSourceTimelineForTesting(
      text: 'one two',
      chunks: const ['one two'],
      durations: const [Duration(seconds: 1)],
      timings: const [
        [
          SpokenWordTiming(
              textStart: 0,
              textEnd: 3,
              start: Duration.zero,
              end: Duration(milliseconds: 300)),
          SpokenWordTiming(
              textStart: 4,
              textEnd: 7,
              start: Duration(milliseconds: 400),
              end: Duration(seconds: 1)),
        ]
      ],
      handler: handler,
    );
    await tester.pump();
    final pending = Completer<SourcePositionSnapshot?>();
    player.snapshotQueue.add(pending);
    await tester.pump(const Duration(milliseconds: 16));
    speech.didChangeAppLifecycleState(AppLifecycleState.paused);
    speech.didChangeAppLifecycleState(AppLifecycleState.resumed);
    player.snapshotValue =
        (position: const Duration(milliseconds: 500), index: 0);
    pending.complete((position: const Duration(milliseconds: 100), index: 0));
    await tester.pump();
    expect(
        handler.highlightTrace.entries.any((entry) =>
            entry.stage == 'source_discarded' && entry.reason == 'invalidated'),
        isTrue);
    expect(container.read(currentSourceHighlightProvider),
        const TextRange(start: 4, end: 7));
    container.dispose();
    await tester.pump();
  });

  testWidgets('source replacement clears and rejects an in-flight old sample',
      (tester) async {
    final player = _FakeAudioPlayerController()
      ..playingValue = true
      ..snapshotValue = (position: const Duration(milliseconds: 100), index: 0);
    final handler =
        TtsAudioHandler(player: player, monotonicNow: () => Duration.zero);
    final container = ProviderContainer(overrides: [
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    addTearDown(container.dispose);
    final speech = container.read(ttsServiceProvider) as TtsService;
    speech.attachSourceTimelineForTesting(
      text: 'one',
      chunks: const ['one'],
      durations: const [Duration(seconds: 1)],
      timings: const [
        [
          SpokenWordTiming(
              textStart: 0,
              textEnd: 3,
              start: Duration.zero,
              end: Duration(seconds: 1))
        ]
      ],
      handler: handler,
    );
    await tester.pump();
    final pending = Completer<SourcePositionSnapshot?>();
    player.snapshotQueue.add(pending);
    await tester.pump(const Duration(milliseconds: 16));
    handler.invalidatePendingSource();
    expect(container.read(currentSourceHighlightProvider), isNull);
    pending.complete((position: const Duration(milliseconds: 100), index: 0));
    await tester.pump();
    expect(container.read(currentSourceHighlightProvider), isNull);
    final calls = player.snapshotCalls;
    await tester.pump(const Duration(milliseconds: 100));
    expect(player.snapshotCalls, calls);
    container.dispose();
    await tester.pump();
  });

  testWidgets('clock invalidation rejects an old frame without clearing',
      (tester) async {
    final player = _FakeAudioPlayerController()
      ..playingValue = true
      ..snapshotValue = (position: const Duration(milliseconds: 100), index: 0);
    final handler =
        TtsAudioHandler(player: player, monotonicNow: () => Duration.zero)
          ..enableHighlightTrace();
    final baseline = PlaybackEvent(
      processingState: ProcessingState.ready,
      updateTime: DateTime.fromMillisecondsSinceEpoch(1000),
      updatePosition: const Duration(milliseconds: 100),
      currentIndex: 0,
    );
    player.playbackEvents.add(baseline);
    final container = ProviderContainer(overrides: [
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    addTearDown(container.dispose);
    final changes = <TextRange?>[];
    final observer = container.listen<TextRange?>(
        currentSourceHighlightProvider, (_, value) => changes.add(value));
    final speech = container.read(ttsServiceProvider) as TtsService;
    speech.attachSourceTimelineForTesting(
      text: 'one two',
      chunks: const ['one two'],
      durations: const [Duration(seconds: 1)],
      timings: const [
        [
          SpokenWordTiming(
              textStart: 0,
              textEnd: 3,
              start: Duration.zero,
              end: Duration(milliseconds: 300)),
          SpokenWordTiming(
              textStart: 4,
              textEnd: 7,
              start: Duration(milliseconds: 400),
              end: Duration(seconds: 1)),
        ]
      ],
      handler: handler,
    );
    await tester.pump();
    changes.clear();
    final old = Completer<SourcePositionSnapshot?>();
    player.snapshotQueue.add(old);
    await tester.pump(const Duration(milliseconds: 16));
    player.snapshotValue =
        (position: const Duration(milliseconds: 500), index: 0);
    player.playbackEvents.add(
        baseline.copyWith(updatePosition: const Duration(milliseconds: 500)));
    old.complete((position: const Duration(milliseconds: 100), index: 0));
    await tester.pump();
    expect(changes, [const TextRange(start: 4, end: 7)]);
    expect(
        handler.highlightTrace.entries.any((entry) =>
            entry.stage == 'source_discarded' && entry.reason == 'invalidated'),
        isTrue);
    observer.close();
    container.dispose();
    await tester.pump();
  });

  testWidgets('seek and stop clear held highlight and reject old snapshots',
      (tester) async {
    final player = _FakeAudioPlayerController()
      ..playingValue = true
      ..snapshotValue = (position: const Duration(milliseconds: 100), index: 0);
    final handler =
        TtsAudioHandler(player: player, monotonicNow: () => Duration.zero);
    final container = ProviderContainer(overrides: [
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    addTearDown(container.dispose);
    final speech = container.read(ttsServiceProvider) as TtsService;
    speech.attachSourceTimelineForTesting(
      text: 'one two',
      chunks: const ['one two'],
      durations: const [Duration(seconds: 1)],
      timings: const [
        [
          SpokenWordTiming(
              textStart: 0,
              textEnd: 3,
              start: Duration.zero,
              end: Duration(milliseconds: 300)),
          SpokenWordTiming(
              textStart: 4,
              textEnd: 7,
              start: Duration(milliseconds: 400),
              end: Duration(seconds: 1)),
        ]
      ],
      handler: handler,
    );
    await tester.pump();
    expect(container.read(currentSourceHighlightProvider),
        const TextRange(start: 0, end: 3));
    final old = Completer<SourcePositionSnapshot?>();
    player.snapshotQueue.add(old);
    await tester.pump(const Duration(milliseconds: 16));
    player.seekGate = Completer<void>();
    unawaited(handler.seek(const Duration(milliseconds: 500)));
    await tester.pump();
    expect(container.read(currentSourceHighlightProvider), isNull);
    old.complete((position: const Duration(milliseconds: 100), index: 0));
    await tester.pump();
    expect(container.read(currentSourceHighlightProvider), isNull,
        reason: 'An old sample must not restore a pre-seek highlight');
    player.snapshotValue =
        (position: const Duration(milliseconds: 500), index: 0);
    player.seekGate!.complete();
    await tester.pump();
    expect(container.read(currentSourceHighlightProvider),
        const TextRange(start: 4, end: 7));
    unawaited(handler.stopForUser());
    await tester.pump();
    expect(container.read(currentSourceHighlightProvider), isNull);
    final calls = player.snapshotCalls;
    await tester.pump(const Duration(milliseconds: 100));
    expect(player.snapshotCalls, calls,
        reason: 'Stop must not restart sampling');
    expect(container.read(currentSourceHighlightProvider), isNull);
    container.dispose();
    await tester.pump();
  });

  testWidgets(
      'native source timeline holds on unavailable and uses atomic chunk pair',
      (tester) async {
    final player = _FakeAudioPlayerController()..playingValue = true;
    final handler = TtsAudioHandler(
      player: player,
      useNativeHighlightSnapshots: true,
      monotonicNow: () => Duration.zero,
    )..enableHighlightTrace();
    final container = ProviderContainer(overrides: [
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    final speech = container.read(ttsServiceProvider) as TtsService;
    player.positionValue = const Duration(milliseconds: 150);
    player.currentIndexValue = 0;
    player.snapshotValue =
        (position: const Duration(milliseconds: 150), index: 1);
    speech.attachSourceTimelineForTesting(
      text: 'one two',
      chunks: const ['one ', 'two'],
      durations: const [Duration(seconds: 1), Duration(seconds: 1)],
      timings: const [
        [
          SpokenWordTiming(
              textStart: 0,
              textEnd: 3,
              start: Duration(milliseconds: 100),
              end: Duration(milliseconds: 300))
        ],
        [
          SpokenWordTiming(
              textStart: 0,
              textEnd: 3,
              start: Duration(milliseconds: 100),
              end: Duration(milliseconds: 300))
        ],
      ],
      handler: handler,
    );
    await tester.pump();
    expect(container.read(currentSourceHighlightProvider),
        const TextRange(start: 4, end: 7));
    player.snapshotValue = null;
    await tester.pump(const Duration(milliseconds: 25));
    expect(container.read(currentSourceHighlightProvider),
        const TextRange(start: 4, end: 7));
    final failure = handler.highlightTrace.entries
        .lastWhere((entry) => entry.stage == 'source_unavailable');
    expect(failure.reason, 'native_unavailable');
    expect(
        handler.highlightTrace.entries.any((entry) =>
            entry.stage == 'source_emission' &&
            entry.eventId == failure.eventId),
        isFalse);
    container.dispose();
    await tester.pump(const Duration(milliseconds: 100));
    final calls = player.snapshotCalls;
    await tester.pump(const Duration(milliseconds: 100));
    expect(player.snapshotCalls, calls);
  });

  testWidgets('onset-only playback holds the reported group until next onset',
      (tester) async {
    final player = _FakeAudioPlayerController()
      ..playingValue = true
      ..snapshotValue = (position: const Duration(milliseconds: 50), index: 0);
    final handler = TtsAudioHandler(
      player: player,
      useNativeHighlightSnapshots: true,
      monotonicNow: () => Duration.zero,
    );
    final container = ProviderContainer(overrides: [
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    final anchors = <int>[];
    final subscription = container.listen<int>(
        currentWordIndexProvider, (_, next) => anchors.add(next));
    final speech = container.read(ttsServiceProvider) as TtsService;
    speech.attachSourceTimelineForTesting(
      text: 'First. Second third skipped. Last.',
      chunks: const ['First. Second third skipped. ', 'Last.'],
      durations: const [Duration(seconds: 1), Duration(seconds: 1)],
      timings: const [
        [
          SpokenWordTiming(
              textStart: 0,
              textEnd: 6,
              start: Duration.zero,
              end: Duration(milliseconds: 100)),
          SpokenWordTiming(
              textStart: 7,
              textEnd: 19,
              start: Duration(milliseconds: 100),
              end: Duration(milliseconds: 400),
              hasReliableEnd: false),
        ],
        [
          SpokenWordTiming(
              textStart: 0,
              textEnd: 5,
              start: Duration(milliseconds: 100),
              end: Duration(milliseconds: 300))
        ],
      ],
      handler: handler,
    );
    await tester.pump();
    expect(container.read(currentSourceHighlightProvider),
        const TextRange(start: 0, end: 6));
    expect(container.read(currentWordIndexProvider), 0);

    player.snapshotValue =
        (position: const Duration(milliseconds: 150), index: 0);
    await tester.pump(const Duration(milliseconds: 25));
    await tester.pump();
    expect(container.read(currentSourceHighlightProvider),
        const TextRange(start: 7, end: 19));
    expect(container.read(currentWordIndexProvider), 1,
        reason: 'The grouped onset locates the first word of the new sentence');
    expect(anchors, [1]);

    container.read(currentWordIndexProvider.notifier).state = 3;
    player.snapshotValue =
        (position: const Duration(milliseconds: 250), index: 0);
    await tester.pump(const Duration(milliseconds: 25));
    await tester.pump();
    expect(container.read(currentSourceHighlightProvider),
        const TextRange(start: 7, end: 19));
    expect(container.read(currentWordIndexProvider), 3,
        reason: 'An unchanged onset must not reset the navigation anchor');

    player.snapshotValue =
        (position: const Duration(milliseconds: 450), index: 0);
    await tester.pump(const Duration(milliseconds: 25));
    await tester.pump();
    expect(container.read(currentSourceHighlightProvider),
        const TextRange(start: 7, end: 19));
    expect(container.read(currentWordIndexProvider), 3);

    player.snapshotValue =
        (position: const Duration(milliseconds: 150), index: 1);
    await tester.pump(const Duration(milliseconds: 25));
    await tester.pump();
    expect(container.read(currentSourceHighlightProvider),
        const TextRange(start: 29, end: 34));
    expect(container.read(currentWordIndexProvider), 4);
    player.snapshotValue = null;
    await tester.pump(const Duration(milliseconds: 25));
    await tester.pump();
    expect(container.read(currentSourceHighlightProvider),
        const TextRange(start: 29, end: 34));
    expect(container.read(currentWordIndexProvider), 4);
    subscription.close();
    container.dispose();
    await tester.pump();
  });

  testWidgets('a seek clears held onset before a fresh snapshot',
      (tester) async {
    final player = _FakeAudioPlayerController()
      ..playingValue = true
      ..snapshotValue = (position: const Duration(milliseconds: 150), index: 0);
    final handler = TtsAudioHandler(
      player: player,
      useNativeHighlightSnapshots: true,
      monotonicNow: () => Duration.zero,
    );
    final container = ProviderContainer(overrides: [
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    final speech = container.read(ttsServiceProvider) as TtsService;
    speech.attachSourceTimelineForTesting(
      text: 'Start. Alpha. Bravo.',
      chunks: const ['Start. Alpha. Bravo.'],
      durations: const [Duration(seconds: 1)],
      timings: const [
        [
          SpokenWordTiming(
              textStart: 0,
              textEnd: 6,
              start: Duration.zero,
              end: Duration(milliseconds: 100)),
          SpokenWordTiming(
              textStart: 7,
              textEnd: 13,
              start: Duration(milliseconds: 100),
              end: Duration(milliseconds: 400),
              hasReliableEnd: false),
          SpokenWordTiming(
              textStart: 14,
              textEnd: 20,
              start: Duration(milliseconds: 500),
              end: Duration(milliseconds: 800),
              hasReliableEnd: false),
        ],
      ],
      handler: handler,
    );
    await tester.pump();
    expect(container.read(currentWordIndexProvider), 1);
    expect(container.read(currentSourceHighlightProvider),
        const TextRange(start: 7, end: 13));

    player.snapshotValue = null;
    unawaited(speech.seekToWord(2));
    await tester.pump();
    await tester.pump();
    expect(player.seekCalls.last.position, const Duration(milliseconds: 500));
    expect(container.read(currentWordIndexProvider), 2);
    expect(container.read(currentSourceHighlightProvider), isNull);

    player.snapshotValue =
        (position: const Duration(milliseconds: 150), index: 0);
    player.nativeSignals.add(null);
    await tester.pump();
    await tester.pump();
    expect(container.read(currentWordIndexProvider), 1,
        reason:
            'A fresh snapshot after a discontinuity must re-observe onset A');
    expect(container.read(currentSourceHighlightProvider),
        const TextRange(start: 7, end: 13));
    container.dispose();
    await tester.pump();
  });

  test('an onset-only marker is not inferred after its bound', () async {
    final player = _FakeAudioPlayerController()
      ..positionValue = const Duration(milliseconds: 450);
    final handler =
        TtsAudioHandler(player: player, useNativeHighlightSnapshots: false);
    final container = ProviderContainer(overrides: [
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    addTearDown(container.dispose);
    final speech = container.read(ttsServiceProvider) as TtsService;
    speech.attachSourceTimelineForTesting(
      text: 'First. Second missing.',
      chunks: const ['First. Second missing.'],
      durations: const [Duration(seconds: 1)],
      timings: const [
        [
          SpokenWordTiming(
              textStart: 0,
              textEnd: 6,
              start: Duration.zero,
              end: Duration(milliseconds: 100)),
          SpokenWordTiming(
              textStart: 7,
              textEnd: 13,
              start: Duration(milliseconds: 100),
              end: Duration(milliseconds: 400),
              hasReliableEnd: false),
        ]
      ],
      handler: handler,
    );
    expect(container.read(currentSourceHighlightProvider), isNull);
    expect(container.read(currentWordIndexProvider), 0);
  });

  test('unknown queue duration remains unknown while startup uses first audio',
      () async {
    final player = _FakeAudioPlayerController()
      ..playedPosition = const Duration(milliseconds: 150);
    final handler = TtsAudioHandler(player: player);
    final first = await handler
        .playFileQueue(File('/tmp/unknown-first.wav'),
            duration: const Duration(milliseconds: 250), totalDuration: null)
        .timeout(const Duration(seconds: 1));
    expect(first, const Duration(milliseconds: 250));
    expect(player.playCalls, 1);
    expect(handler.mediaItem.value!.duration, isNull);
    await handler.appendFileToQueue(File('/tmp/unknown-second.wav'));
    expect(handler.mediaItem.value!.duration, isNull);
  });

  test('known queue total is advertised independently of startup duration',
      () async {
    final player = _FakeAudioPlayerController()
      ..playedPosition = const Duration(milliseconds: 150);
    final handler = TtsAudioHandler(player: player);
    await handler
        .playFileQueue(File('/tmp/known-first.wav'),
            duration: const Duration(milliseconds: 250),
            totalDuration: const Duration(seconds: 20))
        .timeout(const Duration(seconds: 1));
    expect(handler.mediaItem.value!.duration, const Duration(seconds: 20));
    expect(player.playCalls, 1);
  });

  test('single-file and PCM playback retain their measured media durations',
      () async {
    final player = _FakeAudioPlayerController()
      ..playedPosition = const Duration(milliseconds: 150);
    final handler = TtsAudioHandler(player: player);
    await handler
        .playFile(File('/tmp/single.wav'),
            duration: const Duration(milliseconds: 250))
        .timeout(const Duration(seconds: 1));
    expect(
        handler.mediaItem.value!.duration, const Duration(milliseconds: 250));
    final duration = await handler
        .playPcm(Uint8List(4), 8)
        .timeout(const Duration(seconds: 1));
    expect(duration, const Duration(milliseconds: 250));
    expect(handler.mediaItem.value!.duration, duration);
  });

  test('a rate changed during synthesis overrides the captured startup rate',
      () async {
    final player = _FakeAudioPlayerController();
    final handler = TtsAudioHandler(player: player);
    handler.invalidatePendingSource();
    await handler.setPlaybackSpeed(1.5);
    handler.setPlaybackDesired(true);

    await handler.playFileQueue(File('/tmp/startup.wav'),
        duration: const Duration(seconds: 1),
        totalDuration: const Duration(seconds: 1),
        speed: 1.0);
    expect(player.playSpeeds, [1.5]);
    expect(handler.playbackState.value.speed, 1.5);
    await handler.stopForUser();
    await handler.play();
    expect(player.playSpeeds, [1.5, 1.5]);
  });

  test('a rate changed while setup is blocked wins before autoplay', () async {
    final player = _FakeAudioPlayerController();
    final handler = TtsAudioHandler(player: player);
    player.stopGate = Completer<void>();
    final start = handler.playFileQueue(File('/tmp/blocked.wav'),
        duration: const Duration(seconds: 1),
        totalDuration: const Duration(seconds: 1),
        speed: 1.0);
    await player.stopStarted.future;
    await handler.setPlaybackSpeed(1.5);
    player.stopGate!.complete();
    await start;
    expect(player.playSpeeds, [1.5]);
    expect(player.speed, 1.5);
  });

  test('rapid rate changes are serialized and latest wins before play',
      () async {
    final player = _FakeAudioPlayerController();
    final handler = TtsAudioHandler(player: player);
    player.sourceGate = Completer<void>();
    final start = handler.playFileQueue(File('/tmp/rapid.wav'),
        duration: const Duration(seconds: 1),
        totalDuration: const Duration(seconds: 1));
    await player.sourceStarted.future;
    player.speedGate = Completer<void>();
    final first = handler.setPlaybackSpeed(1.25);
    await player.speedStarted.future;
    final second = handler.setPlaybackSpeed(1.5);
    final third = handler.setPlaybackSpeed(2.0);
    player.sourceGate!.complete();
    await Future<void>.delayed(Duration.zero);
    expect(player.playCalls, 0);
    player.speedGate!.complete();
    await Future.wait([first, second, third, start]);
    expect(player.playSpeeds, [2.0]);
    expect(player.speed, 2.0);
    expect(handler.playbackState.value.speed, 2.0);
  });

  test('stop during loading retains the changed rate for later play', () async {
    final player = _FakeAudioPlayerController();
    final handler = TtsAudioHandler(player: player);
    player.sourceGate = Completer<void>();
    final start = handler.playFileQueue(File('/tmp/paused.wav'),
        duration: const Duration(seconds: 1),
        totalDuration: const Duration(seconds: 1));
    await player.sourceStarted.future;
    await handler.setPlaybackSpeed(1.5);
    await handler.stopForUser();
    player.sourceGate!.complete();
    await start;
    expect(player.playCalls, 0);
    await handler.play();
    expect(player.playSpeeds, [1.5]);
  });

  test('resuming waits for an in-flight user rate change', () async {
    final player = _FakeAudioPlayerController();
    final handler = TtsAudioHandler(player: player);
    await handler.playFileQueue(File('/tmp/resume.wav'),
        duration: const Duration(seconds: 1),
        totalDuration: const Duration(seconds: 1));
    await handler.stopForUser();
    player.speedGate = Completer<void>();
    final speed = handler.setPlaybackSpeed(1.5);
    await player.speedStarted.future;
    final play = handler.play();
    await Future<void>.delayed(Duration.zero);
    expect(player.playSpeeds, [1.0]);
    player.speedGate!.complete();
    await Future.wait([speed, play]);
    expect(player.playSpeeds, [1.0, 1.5]);
  });

  test('replacement inherits a newer rate, but not stale setup work', () async {
    final player = _FakeAudioPlayerController();
    final handler = TtsAudioHandler(player: player);
    player.sourceGate = Completer<void>();
    final old = handler.playFileQueue(File('/tmp/old.wav'),
        duration: const Duration(seconds: 1),
        totalDuration: const Duration(seconds: 1));
    await player.sourceStarted.future;
    await handler.setPlaybackSpeed(1.5);
    final replacement = handler.playFileQueue(File('/tmp/replacement.wav'),
        duration: const Duration(seconds: 1),
        totalDuration: const Duration(seconds: 1),
        speed: 1.0);
    player.sourceGate!.complete();
    await Future.wait([old, replacement]);
    expect(player.playSpeeds, [1.5]);
    expect(handler.mediaItem.value!.id,
        File('/tmp/replacement.wav').uri.toString());
  });

  test('an in-flight old rate cannot override a new session', () async {
    final player = _FakeAudioPlayerController();
    final handler = TtsAudioHandler(player: player);
    await handler.playFileQueue(File('/tmp/old-session.wav'),
        duration: const Duration(seconds: 1),
        totalDuration: const Duration(seconds: 1));
    player.speedGate = Completer<void>();
    final oldSpeed = handler.setPlaybackSpeed(1.5);
    await player.speedStarted.future;
    handler.invalidatePendingSource();
    handler.setPlaybackDesired(true);
    final replacement = handler.playFileQueue(File('/tmp/new-session.wav'),
        duration: const Duration(seconds: 1),
        totalDuration: const Duration(seconds: 1),
        speed: 0.75);
    await Future<void>.delayed(Duration.zero);
    expect(player.playSpeeds, [1.0]);
    player.speedGate!.complete();
    await Future.wait([oldSpeed, replacement]);
    expect(player.playSpeeds, [1.0, 0.75]);
    expect(player.speed, 0.75);
  });

  test('hard stop invalidates a blocked setup and its rate override', () async {
    final player = _FakeAudioPlayerController();
    final handler = TtsAudioHandler(player: player);
    player.sourceGate = Completer<void>();
    final old = handler.playFileQueue(File('/tmp/stopped.wav'),
        duration: const Duration(seconds: 1),
        totalDuration: const Duration(seconds: 1));
    await player.sourceStarted.future;
    await handler.setPlaybackSpeed(1.5);
    await handler.hardStop();
    player.sourceGate!.complete();
    await old;
    expect(player.playCalls, 0);
    handler.setPlaybackDesired(true);
    await handler.playFileQueue(File('/tmp/new.wav'),
        duration: const Duration(seconds: 1),
        totalDuration: const Duration(seconds: 1),
        speed: 0.75);
    expect(player.playSpeeds, [0.75]);
  });

  test('failed setup retains a newer rate for retry, not a new session',
      () async {
    final player = _FakeAudioPlayerController();
    final handler = TtsAudioHandler(player: player);
    player.sourceGate = Completer<void>();
    final start = handler.playFileQueue(File('/tmp/failure.wav'),
        duration: const Duration(seconds: 1),
        totalDuration: const Duration(seconds: 1));
    final failure = expectLater(start, throwsStateError);
    await player.sourceStarted.future;
    await handler.setPlaybackSpeed(1.5);
    player.sourceGate!.completeError(StateError('Source failed'));
    await failure;
    expect(player.playCalls, 0);
    await handler.playFileQueue(File('/tmp/retry.wav'),
        duration: const Duration(seconds: 1),
        totalDuration: const Duration(seconds: 1),
        speed: 1.0);
    expect(player.playSpeeds, [1.5]);
    handler.invalidatePendingSource();
    handler.setPlaybackDesired(true);
    await handler.playFileQueue(File('/tmp/new-session.wav'),
        duration: const Duration(seconds: 1),
        totalDuration: const Duration(seconds: 1),
        speed: 0.75);
    expect(player.playSpeeds, [1.5, 0.75]);
  });

  test('a failed native speed update does not poison later updates', () async {
    final player = _FakeAudioPlayerController();
    final handler = TtsAudioHandler(player: player);
    player.failNextSpeed = true;
    await expectLater(handler.setPlaybackSpeed(1.25), throwsStateError);
    await handler.setPlaybackSpeed(1.5);
    expect(player.speed, 1.5);
    expect(handler.playbackState.value.speed, 1.5);
  });

  test('normal source and live rates are applied and clamped', () async {
    final player = _FakeAudioPlayerController();
    final handler = TtsAudioHandler(player: player);
    await handler.playFileQueue(File('/tmp/normal.wav'),
        duration: const Duration(seconds: 1),
        totalDuration: const Duration(seconds: 1),
        speed: 1.25);
    expect(player.playSpeeds, [1.25]);
    await handler.setPlaybackSpeed(4.0);
    expect(player.speed, 3.0);
    expect(handler.playbackState.value.speed, 3.0);
    await handler.setPlaybackSpeed(0.1);
    expect(player.speed, 0.5);
  });

  test('source highlights use the current chunk clock, not stale events',
      () async {
    final player = _FakeAudioPlayerController();
    final handler =
        TtsAudioHandler(player: player, useNativeHighlightSnapshots: false);
    final container = ProviderContainer(overrides: [
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    addTearDown(container.dispose);
    final speech = container.read(ttsServiceProvider) as TtsService;
    speech.attachSourceTimelineForTesting(
      text: 'one --- two three',
      chunks: const ['one --- ', 'two three'],
      durations: const [Duration(seconds: 1), Duration(seconds: 1)],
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
              start: Duration(milliseconds: 400),
              end: Duration(milliseconds: 600)),
        ],
        [
          SpokenWordTiming(
              textStart: 0,
              textEnd: 9,
              start: Duration(milliseconds: 200),
              end: Duration(milliseconds: 800))
        ],
      ],
      handler: handler,
    );
    expect(container.read(wordCuesProvider), isEmpty);
    player.positionValue = const Duration(milliseconds: 150);
    player.positionEvents.add(player.positionValue);
    expect(container.read(currentSourceHighlightProvider),
        const TextRange(start: 0, end: 3));
    expect(container.read(currentWordIndexProvider), 0);

    player.positionValue = const Duration(milliseconds: 450);
    player.positionEvents.add(player.positionValue);
    expect(container.read(currentSourceHighlightProvider),
        const TextRange(start: 4, end: 7));
    expect(container.read(currentWordIndexProvider), 0,
        reason: 'Punctuation has no word anchor');

    player.currentIndexValue = 1;
    player.positionValue = const Duration(milliseconds: 50);
    player.positionEvents.add(const Duration(milliseconds: 450));
    expect(container.read(currentSourceHighlightProvider), isNull,
        reason:
            'A queued position from the old chunk must not highlight the new one');
    expect(container.read(currentWordIndexProvider), 0);
    player.positionValue = const Duration(milliseconds: 250);
    player.positionEvents.add(player.positionValue);
    expect(container.read(currentSourceHighlightProvider),
        const TextRange(start: 8, end: 17));
    expect(container.read(currentWordIndexProvider), 1);
    expect(container.read(wordCuesProvider), isEmpty,
        reason: 'Managed position updates must not build estimated cues');
    expect(container.read(wordTimelineFallbackDurationProvider), Duration.zero);

    container.read(ttsStopSignalProvider.notifier).state++;
    player.positionValue = const Duration(milliseconds: 50);
    player.positionEvents.add(player.positionValue);
    expect(container.read(currentSourceHighlightProvider),
        const TextRange(start: 8, end: 17),
        reason: 'A stale generation cannot update the new timeline');
  });

  test(
      'source highlight emits only changes across ticks, seeks and generations',
      () async {
    final player = _FakeAudioPlayerController();
    final handler =
        TtsAudioHandler(player: player, useNativeHighlightSnapshots: false);
    final container = ProviderContainer(overrides: [
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    addTearDown(container.dispose);
    final changes = <TextRange?>[];
    final subscription = container.listen<TextRange?>(
      currentSourceHighlightProvider,
      (_, next) => changes.add(next),
    );
    addTearDown(subscription.close);
    final speech = container.read(ttsServiceProvider) as TtsService;
    speech.attachSourceTimelineForTesting(
      text: 'one two three',
      chunks: const ['one two ', 'three'],
      durations: const [Duration(seconds: 1), Duration(seconds: 1)],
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
              start: Duration(milliseconds: 400),
              end: Duration(milliseconds: 700)),
        ],
        [
          SpokenWordTiming(
              textStart: 0,
              textEnd: 5,
              start: Duration(milliseconds: 200),
              end: Duration(milliseconds: 500))
        ],
      ],
      handler: handler,
    );

    void tick(int chunk, int milliseconds, int count) {
      player.currentIndexValue = chunk;
      for (var i = 0; i < count; i++) {
        player.positionValue = Duration(milliseconds: milliseconds + i);
        player.positionEvents.add(player.positionValue);
      }
    }

    tick(0, 0, 20);
    expect(changes, isEmpty);
    tick(0, 150, 20);
    expect(changes, [const TextRange(start: 0, end: 3)]);
    await speech.seekToWord(0);
    expect(changes, [const TextRange(start: 0, end: 3)]);
    tick(0, 450, 20);
    tick(0, 750, 20);
    tick(1, 250, 20);
    tick(1, 600, 20);
    expect(changes, [
      const TextRange(start: 0, end: 3),
      const TextRange(start: 4, end: 7),
      null,
      const TextRange(start: 8, end: 13),
      null,
    ]);
    expect(container.read(currentWordIndexProvider), 2);

    container.read(ttsStopSignalProvider.notifier).state++;
    tick(0, 150, 10);
    expect(changes, hasLength(5));
    speech.attachSourceTimelineForTesting(
      text: 'new',
      chunks: const ['new'],
      durations: const [Duration(seconds: 1)],
      timings: const [
        [
          SpokenWordTiming(
              textStart: 0,
              textEnd: 3,
              start: Duration(milliseconds: 100),
              end: Duration(milliseconds: 300))
        ]
      ],
      handler: handler,
    );
    tick(0, 150, 20);
    expect(changes, [
      const TextRange(start: 0, end: 3),
      const TextRange(start: 4, end: 7),
      null,
      const TextRange(start: 8, end: 13),
      null,
      const TextRange(start: 0, end: 3),
    ]);
    container.read(ttsStopSignalProvider.notifier).state++;
    speech.attachSourceTimelineForTesting(
      text: 'alt',
      chunks: const ['alt'],
      durations: const [Duration(seconds: 1)],
      timings: const [
        [
          SpokenWordTiming(
              textStart: 0,
              textEnd: 3,
              start: Duration(milliseconds: 100),
              end: Duration(milliseconds: 300)),
        ],
      ],
      handler: handler,
    );
    tick(0, 150, 20);
    expect(changes.skip(6), [null, const TextRange(start: 0, end: 3)]);
  });

  test('invalidated old source cannot highlight a new source timeline',
      () async {
    final player = _FakeAudioPlayerController();
    final handler =
        TtsAudioHandler(player: player, useNativeHighlightSnapshots: false);
    handler.invalidatePendingSource();
    player.positionValue = const Duration(milliseconds: 200);
    final container = ProviderContainer(overrides: [
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    addTearDown(container.dispose);
    final speech = container.read(ttsServiceProvider) as TtsService;
    speech.attachSourceTimelineForTesting(
      text: 'new',
      chunks: const ['new'],
      durations: const [Duration(seconds: 1)],
      timings: const [
        [
          SpokenWordTiming(
              textStart: 0,
              textEnd: 3,
              start: Duration(milliseconds: 100),
              end: Duration(milliseconds: 300))
        ],
      ],
      handler: handler,
    );
    player.positionEvents.add(player.positionValue);
    expect(container.read(currentSourceHighlightProvider), isNull);
    await handler.playFileQueue(File('/tmp/new-source.wav'),
        duration: const Duration(seconds: 1),
        totalDuration: const Duration(seconds: 1));
    player.positionValue = const Duration(milliseconds: 200);
    player.positionEvents.add(player.positionValue);
    expect(container.read(currentSourceHighlightProvider),
        const TextRange(start: 0, end: 3));
  });

  testWidgets('paused fractional seek highlights using the native snapshot',
      (tester) async {
    final player = _FakeAudioPlayerController()..snapshotTracksSeek = true;
    final handler = TtsAudioHandler(
      player: player,
      sourceSeekUsesMillisecondPrecision: true,
      monotonicNow: () => Duration.zero,
    );
    final container = ProviderContainer(overrides: [
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    final speech = container.read(ttsServiceProvider) as TtsService;
    speech.attachSourceTimelineForTesting(
      text: 'one',
      chunks: const ['one'],
      durations: const [Duration(seconds: 1)],
      timings: const [
        [
          SpokenWordTiming(
            textStart: 0,
            textEnd: 3,
            start: Duration(microseconds: 100500),
            end: Duration(microseconds: 102000),
          ),
        ],
      ],
      handler: handler,
    );
    await tester.pump();
    unawaited(speech.seekToWord(0));
    await tester.pump();
    expect(player.seekCalls.last.position, const Duration(milliseconds: 101));
    expect(container.read(currentSourceHighlightProvider),
        const TextRange(start: 0, end: 3));
    final calls = player.snapshotCalls;
    await tester.pump(const Duration(seconds: 1));
    expect(player.snapshotCalls, calls);
    container.dispose();
    await tester.pump();
  });

  testWidgets('seek diagnostics report errors and do not cross trace sessions',
      (tester) async {
    final player = _FakeAudioPlayerController()..failSeek = true;
    final handler =
        TtsAudioHandler(player: player, monotonicNow: () => Duration.zero)
          ..enableHighlightTrace();
    final failed = expectLater(
        handler.seekToWordTarget(const Duration(milliseconds: 100)),
        throwsStateError);
    await tester.pump();
    await failed;
    expect(
        handler.highlightTrace.entries
            .where((entry) => entry.stage.startsWith('word_seek_'))
            .map((entry) => (entry.stage, entry.reason)),
        [('word_seek_start', null), ('word_seek_end', 'error')]);

    player.failSeek = false;
    player.seekGate = Completer<void>();
    final pending = handler.seekToWordTarget(const Duration(milliseconds: 200));
    await tester.pump();
    handler.disableHighlightTrace();
    handler.enableHighlightTrace();
    player.seekGate!.complete();
    await tester.pump();
    expect(await pending, isTrue);
    expect(
        handler.highlightTrace.entries.where((entry) =>
            entry.stage == 'word_seek_start' || entry.stage == 'word_seek_end'),
        isEmpty);
  });

  testWidgets('active backward seek does not fence later native queue samples',
      (tester) async {
    final player = _FakeAudioPlayerController();
    final handler =
        TtsAudioHandler(player: player, monotonicNow: () => Duration.zero);
    await handler.playFileQueue(File('/tmp/jri-regression0.wav'),
        duration: const Duration(seconds: 1), totalDuration: null);
    await handler.appendFileToQueue(File('/tmp/jri-regression1.wav'));
    await handler.appendFileToQueue(File('/tmp/jri-regression2.wav'));
    player.snapshotValue =
        (position: const Duration(milliseconds: 20), index: 2);
    final ticks = StreamController<bool>.broadcast(sync: true);
    final events = <SourcePositionSnapshot?>[];
    final subscription = handler
        .sourcePositionEvents(frameTicks: ticks.stream)
        .map((event) => event.snapshot)
        .listen(events.add);
    await tester.pump();
    final seek = handler.seekToWordTarget(const Duration(milliseconds: 100),
        chunkIndex: 0);
    await tester.pump();
    expect(await seek, isTrue);
    expect(player.seekCalls.last.index, 0);
    expect(events.last, player.snapshotValue,
        reason: 'A fresh actual sample is not blocked by seek direction');
    for (var index = 0; index < 3; index++) {
      player.snapshotValue =
          (position: const Duration(milliseconds: 150), index: index);
      ticks.add(false);
      await tester.pump();
      expect(events.last, player.snapshotValue);
    }
    unawaited(subscription.cancel());
    await tester.pump();
    await ticks.close();
  });

  testWidgets('paused cancellation rejects stale callbacks and resamples',
      (tester) async {
    final player = _FakeAudioPlayerController()
      ..snapshotValue = (position: const Duration(milliseconds: 100), index: 0);
    final handler =
        TtsAudioHandler(player: player, monotonicNow: () => Duration.zero)
          ..enableHighlightTrace();
    final events = <SourcePositionSnapshot?>[];
    final subscription = handler.sourcePositionSnapshots().listen(events.add);
    await tester.pump();
    final stale = Completer<SourcePositionSnapshot?>();
    player.snapshotQueue.add(stale);
    final speed = handler.setPlaybackSpeed(1.5);
    await tester.pump();
    await speed;
    player.seekGate = Completer<void>();
    var cancelled = false;
    final seek = handler.seekToWordTarget(const Duration(milliseconds: 500),
        chunkIndex: 0, isCancelled: () => cancelled);
    await tester.pump();
    expect(events.last, isNull);
    cancelled = true;
    player.seekGate!.complete();
    await tester.pump();
    expect(await seek, isFalse);
    player.snapshotValue =
        (position: const Duration(milliseconds: 250), index: 0);
    stale.complete((position: const Duration(milliseconds: 100), index: 0));
    await tester.pump();
    expect(events.last, player.snapshotValue);
    expect(
        handler.highlightTrace.entries.any((entry) =>
            entry.stage == 'word_seek_end' && entry.reason == 'rejected'),
        isTrue);
    unawaited(subscription.cancel());
    await tester.pump();
  });

  testWidgets('appending during a seek keeps later native samples available',
      (tester) async {
    final player = _FakeAudioPlayerController();
    final handler =
        TtsAudioHandler(player: player, monotonicNow: () => Duration.zero);
    await handler.playFileQueue(File('/tmp/jri-append-regression0.wav'),
        duration: const Duration(seconds: 1), totalDuration: null);
    player.snapshotValue = (position: Duration.zero, index: 0);
    final ticks = StreamController<bool>.broadcast(sync: true);
    final events = <SourcePositionSnapshot?>[];
    final subscription = handler
        .sourcePositionEvents(frameTicks: ticks.stream)
        .map((event) => event.snapshot)
        .listen(events.add);
    await tester.pump();
    player.seekGate = Completer<void>();
    final seek = handler.seekToWordTarget(const Duration(milliseconds: 100),
        chunkIndex: 0);
    await tester.pump();
    final append =
        handler.appendFileToQueue(File('/tmp/jri-append-regression1.wav'));
    await tester.pump();
    player.seekGate!.complete();
    await tester.pump();
    expect(await seek, isTrue);
    await append;
    player.snapshotValue =
        (position: const Duration(milliseconds: 10), index: 1);
    ticks.add(false);
    await tester.pump();
    expect(events.last, player.snapshotValue);
    unawaited(subscription.cancel());
    await tester.pump();
    await ticks.close();
  });

  testWidgets('paused native onset-only seek highlights after a fresh sample',
      (tester) async {
    final player = _FakeAudioPlayerController()
      ..snapshotValue = (position: Duration.zero, index: 0);
    final handler = TtsAudioHandler(
      player: player,
      sourceSeekUsesMillisecondPrecision: true,
      monotonicNow: () => Duration.zero,
    );
    final container = ProviderContainer(overrides: [
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    final speech = container.read(ttsServiceProvider) as TtsService;
    speech.attachSourceTimelineForTesting(
      text: 'First. Second',
      chunks: const ['First. Second'],
      durations: const [Duration(seconds: 1)],
      timings: const [
        [
          SpokenWordTiming(
            textStart: 0,
            textEnd: 6,
            start: Duration.zero,
            end: Duration(milliseconds: 100),
          ),
          SpokenWordTiming(
            textStart: 7,
            textEnd: 13,
            start: Duration(microseconds: 100500),
            end: Duration(milliseconds: 300),
            hasReliableEnd: false,
          ),
        ],
      ],
      handler: handler,
    );
    await tester.pump();
    expect(container.read(currentWordIndexProvider), 0);
    expect(container.read(currentSourceHighlightProvider),
        const TextRange(start: 0, end: 6));
    player.snapshotValue = null;
    unawaited(speech.seekToWord(1));
    await tester.pump();
    expect(player.seekCalls.last.position, const Duration(milliseconds: 101));
    expect(container.read(currentWordIndexProvider), 1);
    expect(container.read(currentSourceHighlightProvider), isNull);
    player.snapshotValue =
        (position: const Duration(milliseconds: 101), index: 0);
    await tester.pump(const Duration(seconds: 1));
    expect(container.read(currentWordIndexProvider), 1);
    expect(container.read(currentSourceHighlightProvider),
        const TextRange(start: 7, end: 13),
        reason: 'A fresh source onset selects the whole reported range');
    container.dispose();
    await tester.pump();
  });

  test('source replacement during seek does not update navigation anchor',
      () async {
    final player = _FakeAudioPlayerController();
    final handler = TtsAudioHandler(player: player);
    final container = ProviderContainer(overrides: [
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    addTearDown(container.dispose);
    final speech = container.read(ttsServiceProvider) as TtsService;
    speech.attachSourceTimelineForTesting(
      text: 'one two',
      chunks: const ['one two'],
      durations: const [Duration(seconds: 1)],
      timings: const [
        [
          SpokenWordTiming(
              textStart: 0,
              textEnd: 3,
              start: Duration.zero,
              end: Duration(milliseconds: 100)),
          SpokenWordTiming(
              textStart: 4,
              textEnd: 7,
              start: Duration(milliseconds: 100),
              end: Duration(milliseconds: 300),
              hasReliableEnd: false),
        ],
      ],
      handler: handler,
    );
    player.processingStateValue = ProcessingState.loading;
    await speech.seekToWord(1);
    expect(player.seekCalls, isEmpty);
    expect(container.read(currentWordIndexProvider), 0);
    player.processingStateValue = ProcessingState.ready;
    player.seekGate = Completer<void>();
    final seek = speech.seekToWord(1);
    await player.seekStarted.future;
    handler.invalidatePendingSource();
    player.seekGate!.complete();
    await seek;
    expect(container.read(currentWordIndexProvider), 0);
    expect(container.read(currentSourceHighlightProvider), isNull);
    final seekCount = player.seekCalls.length;
    await speech.seekToWord(1);
    expect(player.seekCalls.length, seekCount,
        reason: 'An invalidated source must not accept a new seek');
    expect(container.read(currentWordIndexProvider), 0);
  });

  test('source seek with unknown end remains seekable without a highlight',
      () async {
    final player = _FakeAudioPlayerController();
    final handler = TtsAudioHandler(
      player: player,
      useNativeHighlightSnapshots: false,
      sourceSeekUsesMillisecondPrecision: true,
    );
    handler.setPlaybackDesired(false);
    await handler.playFileQueue(File('/tmp/source-onset-only.wav'),
        duration: const Duration(seconds: 1), totalDuration: null);
    final container = ProviderContainer(overrides: [
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    addTearDown(container.dispose);
    final speech = container.read(ttsServiceProvider) as TtsService;
    speech.attachSourceTimelineForTesting(
      text: 'one two',
      chunks: const ['one two'],
      durations: const [Duration(seconds: 1)],
      timings: const [
        [
          SpokenWordTiming(
              textStart: 0,
              textEnd: 3,
              start: Duration.zero,
              end: Duration(milliseconds: 100)),
          SpokenWordTiming(
              textStart: 4,
              textEnd: 7,
              start: Duration(microseconds: 100500),
              end: Duration(milliseconds: 300),
              hasReliableEnd: false),
        ],
      ],
      handler: handler,
    );
    expect(container.read(currentSourceHighlightProvider),
        const TextRange(start: 0, end: 3));
    await speech.seekToWord(1);
    expect(player.seekCalls.last.position, const Duration(milliseconds: 101));
    expect(container.read(currentWordIndexProvider), 1);
    expect(container.read(currentSourceHighlightProvider), isNull);
    final timing =
        container.read(sourceTimingChunksProvider).single.timings.last;
    expect(timing.hasReliableEnd, isFalse);
    expect(timing.end, const Duration(milliseconds: 300));
  });

  test('source-timed seek rounds up without changing the source interval',
      () async {
    final player = _FakeAudioPlayerController();
    final handler = TtsAudioHandler(
      player: player,
      sourceSeekUsesMillisecondPrecision: true,
      useNativeHighlightSnapshots: false,
    );
    handler.setPlaybackDesired(false);
    await handler.playFileQueue(File('/tmp/source-fractional.wav'),
        duration: const Duration(seconds: 1), totalDuration: null);
    final container = ProviderContainer(overrides: [
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    addTearDown(container.dispose);
    final speech = container.read(ttsServiceProvider) as TtsService;
    speech.attachSourceTimelineForTesting(
      text: 'one two',
      chunks: const ['one two'],
      durations: const [Duration(seconds: 1)],
      timings: const [
        [
          SpokenWordTiming(
            textStart: 0,
            textEnd: 3,
            start: Duration(microseconds: 100500),
            end: Duration(microseconds: 102000),
          ),
          SpokenWordTiming(
            textStart: 4,
            textEnd: 7,
            start: Duration(microseconds: 200100),
            end: Duration(microseconds: 201000),
          ),
        ],
      ],
      handler: handler,
    );
    await speech.seekToWord(0);
    expect(player.seekCalls.last.position, const Duration(milliseconds: 101));
    final chunk = container.read(sourceTimingChunksProvider).single;
    expect(chunk.timings.first.start, const Duration(microseconds: 100500));
    expect(sourceRangeAtPosition(chunk, player.seekCalls.last.position),
        const TextRange(start: 0, end: 3));
    expect(
        handler.sourceSeekPosition(const Duration(milliseconds: 100),
            const Duration(milliseconds: 101)),
        const Duration(milliseconds: 100));
    final count = player.seekCalls.length;
    await expectLater(speech.seekToWord(1), throwsStateError);
    expect(player.seekCalls.length, count);
  });

  test('source seeks use group start and reject missing word timing', () async {
    final player = _FakeAudioPlayerController();
    final handler =
        TtsAudioHandler(player: player, useNativeHighlightSnapshots: false);
    await handler.playFileQueue(File('/tmp/source-seek.wav'),
        duration: const Duration(seconds: 2),
        totalDuration: const Duration(seconds: 2));
    final container = ProviderContainer(overrides: [
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    addTearDown(container.dispose);
    final speech = container.read(ttsServiceProvider) as TtsService;
    speech.attachSourceTimelineForTesting(
      text: 'one two three missing',
      chunks: const ['one two three missing'],
      durations: const [Duration(seconds: 2)],
      timings: const [
        [
          SpokenWordTiming(
              textStart: 0,
              textEnd: 3,
              start: Duration(milliseconds: 100),
              end: Duration(milliseconds: 300)),
          SpokenWordTiming(
              textStart: 4,
              textEnd: 13,
              start: Duration(milliseconds: 500),
              end: Duration(seconds: 1)),
        ]
      ],
      handler: handler,
    );
    player.seekCalls.clear();
    await speech.seekToWord(2);
    expect(player.seekCalls.single.position, const Duration(milliseconds: 500));
    expect(player.seekCalls.single.index, 0);
    expect(container.read(currentSourceHighlightProvider),
        const TextRange(start: 4, end: 13));
    expect(container.read(currentWordIndexProvider), 1);
    await expectLater(
        speech.seekToWord(3),
        throwsA(isA<StateError>().having((error) => error.message, 'message',
            contains('Precise timing unavailable'))));
    expect(player.seekCalls, hasLength(1));
    expect(container.read(currentWordIndexProvider), 1);
  });

  test('source seek waits for exact later chunk and stop cancels waiting',
      () async {
    final player = _FakeAudioPlayerController();
    final handler =
        TtsAudioHandler(player: player, useNativeHighlightSnapshots: false);
    await handler.playFileQueue(File('/tmp/source-first.wav'),
        duration: const Duration(seconds: 1),
        totalDuration: const Duration(seconds: 1));
    final container = ProviderContainer(overrides: [
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    addTearDown(container.dispose);
    final speech = container.read(ttsServiceProvider) as TtsService;
    final chunks = List.filled(20, 'word ');
    speech.attachSourceTimelineForTesting(
        text: chunks.join(),
        chunks: chunks,
        durations: const [Duration(seconds: 1)],
        timings: const [[]],
        handler: handler);
    player.seekCalls.clear();
    final cancelled = speech.seekToWord(19);
    await Future<void>.delayed(Duration.zero);
    expect(container.read(ttsStatusProvider), 'Buffering selected word...');
    container.read(ttsCancelSeekSignalProvider.notifier).state++;
    await cancelled;
    expect(player.seekCalls, isEmpty);

    final pending = speech.seekToWord(19);
    await Future<void>.delayed(Duration.zero);
    final source =
        List<SourceTimingChunk>.of(container.read(sourceTimingChunksProvider));
    source[19] =
        SourceTimingChunk(textStart: 95, textLength: 5, timings: const [
      SpokenWordTiming(
          textStart: 0,
          textEnd: 4,
          start: Duration(milliseconds: 375),
          end: Duration(milliseconds: 700)),
    ]);
    container.read(sourceTimingChunksProvider.notifier).state = source;
    for (var i = 1; i < 20; i++) {
      await handler.appendFileToQueue(File('/tmp/source-$i.wav'));
    }
    await pending;
    expect(player.seekCalls.last.index, 19);
    expect(player.seekCalls.last.position, const Duration(milliseconds: 375));
    expect(container.read(currentWordIndexProvider), 19);
  });

  test('seekToWordTarget seeks to queued chunk index', () async {
    final player = _FakeAudioPlayerController();
    final handler = TtsAudioHandler(player: player);
    final tempDir = await Directory.systemTemp.createTemp('jri_audio_seek_');
    addTearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });
    final first = File('${tempDir.path}/first.wav')..writeAsBytesSync([0]);
    final second = File('${tempDir.path}/second.wav')..writeAsBytesSync([0]);

    await handler.playFileQueue(
      first,
      duration: const Duration(seconds: 1),
      totalDuration: const Duration(seconds: 2),
    );
    await handler.appendFileToQueue(second);
    player.seekCalls.clear();

    await handler.seekToWordTarget(
      const Duration(milliseconds: 750),
      chunkIndex: 1,
    );

    expect(player.seekCalls, hasLength(1));
    expect(player.seekCalls.single.position, const Duration(milliseconds: 750));
    expect(player.seekCalls.single.index, 1);
  });

  test('failed word seek leaves the current highlight unchanged', () async {
    final player = _FakeAudioPlayerController();
    final handler = TtsAudioHandler(player: player);
    final tempDir = await Directory.systemTemp.createTemp('jri_failed_seek_');
    addTearDown(() => tempDir.delete(recursive: true));
    final file = File('${tempDir.path}/first.wav')..writeAsBytesSync([0]);
    await handler.playFileQueue(
      file,
      duration: const Duration(seconds: 1),
      totalDuration: const Duration(seconds: 2),
    );
    final container = ProviderContainer(overrides: [
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    addTearDown(container.dispose);
    container.read(wordBoundariesProvider.notifier).state =
        computeWordBoundaries('one two');
    container.read(wordCuesProvider.notifier).state =
        buildWordCues(2, const Duration(seconds: 2));
    player.failSeek = true;
    await expectLater(
      container.read(ttsServiceProvider).seekToWord(1),
      throwsStateError,
    );
    expect(container.read(currentWordIndexProvider), 0);
  });

  test('pending seek waits for audio and uses the measured target', () async {
    final player = _FakeAudioPlayerController();
    final handler = TtsAudioHandler(player: player);
    final tempDir = await Directory.systemTemp.createTemp('jri_pending_seek_');
    addTearDown(() => tempDir.delete(recursive: true));
    final first = File('${tempDir.path}/first.wav')..writeAsBytesSync([0]);
    final second = File('${tempDir.path}/second.wav')..writeAsBytesSync([0]);
    await handler.playFileQueue(first,
        duration: const Duration(seconds: 1),
        totalDuration: const Duration(seconds: 3));
    final container = ProviderContainer(overrides: [
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    addTearDown(container.dispose);
    container.read(wordBoundariesProvider.notifier).state =
        computeWordBoundaries('one two three');
    container.read(wordCuesProvider.notifier).state = buildChunkedWordCues(
      chunkWordCounts: [1, 2],
      chunkDurations: [const Duration(seconds: 1)],
      fallbackTotalDuration: const Duration(seconds: 3),
    );
    final pending = container.read(ttsServiceProvider).seekToWord(2);
    await Future<void>.delayed(Duration.zero);
    expect(container.read(ttsStatusProvider), 'Buffering selected word...');
    expect(container.read(currentWordIndexProvider), 0);
    container.read(wordCuesProvider.notifier).state = buildChunkedWordCues(
      chunkWordCounts: [1, 2],
      chunkDurations: [const Duration(seconds: 1), const Duration(seconds: 4)],
      fallbackTotalDuration: const Duration(seconds: 5),
    );
    await handler.appendFileToQueue(second);
    await pending;
    expect(player.seekCalls.last.index, 1);
    expect(player.seekCalls.last.position, const Duration(seconds: 2));
    expect(container.read(currentWordIndexProvider), 2);
  });

  test('a later tap cancels a pending unbuffered seek', () async {
    final player = _FakeAudioPlayerController();
    final handler = TtsAudioHandler(player: player);
    final tempDir = await Directory.systemTemp.createTemp('jri_cancel_seek_');
    addTearDown(() => tempDir.delete(recursive: true));
    final first = File('${tempDir.path}/first.wav')..writeAsBytesSync([0]);
    final second = File('${tempDir.path}/second.wav')..writeAsBytesSync([0]);
    await handler.playFileQueue(first,
        duration: const Duration(seconds: 1),
        totalDuration: const Duration(seconds: 2));
    final container = ProviderContainer(overrides: [
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    addTearDown(container.dispose);
    container.read(wordBoundariesProvider.notifier).state =
        computeWordBoundaries('one two');
    container.read(wordCuesProvider.notifier).state = buildChunkedWordCues(
      chunkWordCounts: [1, 1],
      chunkDurations: [const Duration(seconds: 1), const Duration(seconds: 1)],
      fallbackTotalDuration: const Duration(seconds: 2),
    );
    final speech = container.read(ttsServiceProvider);
    final pending = speech.seekToWord(1);
    await Future<void>.delayed(Duration.zero);
    await speech.seekToWord(0);
    await pending;
    await handler.appendFileToQueue(second);
    expect(player.seekCalls.map((call) => call.index), [0]);
    expect(container.read(currentWordIndexProvider), 0);
  });

  test('stopping cancels a pending seek', () async {
    final player = _FakeAudioPlayerController();
    final handler = TtsAudioHandler(player: player);
    final tempDir = await Directory.systemTemp.createTemp('jri_stop_seek_');
    addTearDown(() => tempDir.delete(recursive: true));
    final file = File('${tempDir.path}/first.wav')..writeAsBytesSync([0]);
    await handler.playFileQueue(file,
        duration: const Duration(seconds: 1),
        totalDuration: const Duration(seconds: 2));
    final container = ProviderContainer(overrides: [
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    addTearDown(container.dispose);
    container.read(wordBoundariesProvider.notifier).state =
        computeWordBoundaries('one two');
    container.read(wordCuesProvider.notifier).state = buildChunkedWordCues(
      chunkWordCounts: [1, 1],
      chunkDurations: [const Duration(seconds: 1), const Duration(seconds: 1)],
      fallbackTotalDuration: const Duration(seconds: 2),
    );
    final pending = container.read(ttsServiceProvider).seekToWord(1);
    await Future<void>.delayed(Duration.zero);
    container.read(ttsStopSignalProvider.notifier).state++;
    await pending;
    expect(player.seekCalls, isEmpty);
    expect(container.read(currentWordIndexProvider), 0);
  });

  test('block Stop cancels a pending seek without stopping synthesis',
      () async {
    final player = _FakeAudioPlayerController();
    final handler = TtsAudioHandler(player: player);
    final dir = await Directory.systemTemp.createTemp('jri_cancel_block_seek_');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/first.wav')..writeAsBytesSync([0]);
    await handler.playFileQueue(file,
        duration: const Duration(seconds: 1),
        totalDuration: const Duration(seconds: 2));
    final container = ProviderContainer(overrides: [
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    addTearDown(container.dispose);
    container.read(wordBoundariesProvider.notifier).state =
        computeWordBoundaries('one two');
    container.read(wordCuesProvider.notifier).state = buildChunkedWordCues(
      chunkWordCounts: [1, 1],
      chunkDurations: [const Duration(seconds: 1), const Duration(seconds: 1)],
      fallbackTotalDuration: const Duration(seconds: 2),
    );
    final pending = container.read(ttsServiceProvider).seekToWord(1);
    await Future<void>.delayed(Duration.zero);
    container.read(ttsCancelSeekSignalProvider.notifier).state++;
    await pending;
    expect(container.read(ttsStopSignalProvider), 0);
    expect(player.seekCalls, isEmpty);
  });

  test('native Stop cancels a pending word seek', () async {
    final player = _FakeAudioPlayerController();
    final handler = TtsAudioHandler(player: player);
    final dir = await Directory.systemTemp.createTemp('jri_remote_stop_');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/first.wav')..writeAsBytesSync([0]);
    await handler.playFileQueue(file,
        duration: const Duration(seconds: 1),
        totalDuration: const Duration(seconds: 2));
    final container = ProviderContainer(overrides: [
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    addTearDown(container.dispose);
    container.read(wordBoundariesProvider.notifier).state =
        computeWordBoundaries('one two');
    container.read(wordCuesProvider.notifier).state = buildChunkedWordCues(
      chunkWordCounts: [1, 1],
      chunkDurations: [const Duration(seconds: 1), const Duration(seconds: 1)],
      fallbackTotalDuration: const Duration(seconds: 2),
    );
    final pending = container.read(ttsServiceProvider).seekToWord(1);
    await Future<void>.delayed(Duration.zero);
    await handler.stop();
    await pending;
    expect(player.seekCalls.last.index, 0);
    expect(container.read(playbackDesiredProvider), isFalse);
  });

  test('block rewind keeps the queue and supports a second reset', () async {
    final player = _FakeAudioPlayerController();
    final handler = TtsAudioHandler(player: player);
    final dir = await Directory.systemTemp.createTemp('jri_block_stop_');
    addTearDown(() => dir.delete(recursive: true));
    final first = File('${dir.path}/first.wav')..writeAsBytesSync([0]);
    final second = File('${dir.path}/second.wav')..writeAsBytesSync([0]);
    await handler.playFileQueue(first,
        duration: const Duration(seconds: 1),
        totalDuration: const Duration(seconds: 2));
    await handler.appendFileToQueue(second);
    player.currentIndexValue = 1;
    expect(await handler.stopForUser(), 1);
    expect(player.seekCalls.last.index, 1);
    expect(await handler.stopForUser(), 0);
    expect(player.seekCalls.last.index, 0);
    expect(player.stopCalls, 1,
        reason: 'Only source replacement should hard-stop');
    await handler.seekToWordTarget(const Duration(milliseconds: 500),
        chunkIndex: 1);
    expect(player.seekCalls.last.index, 1,
        reason: 'The queue remains seekable');
  });

  test('an ignored native rewind is reported instead of claiming success',
      () async {
    final player = _FakeAudioPlayerController();
    final handler = TtsAudioHandler(player: player);
    final dir = await Directory.systemTemp.createTemp('jri_ignored_stop_');
    addTearDown(() => dir.delete(recursive: true));
    final first = File('${dir.path}/first.wav')..writeAsBytesSync([0]);
    final second = File('${dir.path}/second.wav')..writeAsBytesSync([0]);
    await handler.playFileQueue(first,
        duration: const Duration(seconds: 1),
        totalDuration: const Duration(seconds: 2));
    await handler.appendFileToQueue(second);
    player.currentIndexValue = 1;
    player.positionValue = const Duration(seconds: 2);
    player.ignoreSeek = true;
    await expectLater(handler.stopForUser(), throwsStateError);
  });

  test('stopping during source loading prevents autoplay', () async {
    final player = _FakeAudioPlayerController();
    final handler = TtsAudioHandler(player: player);
    final dir = await Directory.systemTemp.createTemp('jri_stop_loading_');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/first.wav')..writeAsBytesSync([0]);
    player.sourceGate = Completer<void>();
    final started = handler.playFileQueue(file,
        duration: const Duration(seconds: 1),
        totalDuration: const Duration(seconds: 1));
    await player.sourceStarted.future;
    handler.setPlaybackDesired(false);
    player.sourceGate!.complete();
    await started.timeout(const Duration(seconds: 2));
    expect(player.playCalls, 0);
    expect(player.playing, isFalse);
    await handler.stopForUser();
    await handler.play();
    expect(player.playCalls, 1);
  });

  test('a later Stop cancels a completed-state Play before it starts',
      () async {
    final player = _FakeAudioPlayerController();
    final handler = TtsAudioHandler(player: player);
    player.processingStateValue = ProcessingState.completed;
    player.seekGate = Completer<void>();
    final play = handler.play();
    await player.seekStarted.future;
    handler.setPlaybackDesired(false);
    final stop = handler.stopForUser();
    player.seekGate!.complete();
    await play;
    await stop;
    expect(player.playCalls, 0);
    expect(player.playing, isFalse);
  });

  test('Stop wins over an in-flight buffer-gap resume', () async {
    final player = _FakeAudioPlayerController();
    final handler = TtsAudioHandler(player: player);
    final dir = await Directory.systemTemp.createTemp('jri_stop_gap_');
    addTearDown(() => dir.delete(recursive: true));
    final first = File('${dir.path}/first.wav')..writeAsBytesSync([0]);
    final second = File('${dir.path}/second.wav')..writeAsBytesSync([0]);
    await handler.playFileQueue(first,
        duration: const Duration(seconds: 1),
        totalDuration: const Duration(seconds: 2));
    player.processingStateValue = ProcessingState.completed;
    player.seekGate = Completer<void>();
    final append = handler.appendFileToQueue(second);
    await player.seekStarted.future;
    handler.setPlaybackDesired(false);
    final stop = handler.stopForUser();
    player.seekGate!.complete();
    await append;
    expect(await stop, 0);
    expect(player.currentIndexValue, 0);
    expect(player.playCalls, 1, reason: 'The append must not restart playback');
  });

  test('a newer source cannot be replaced by a delayed older source', () async {
    final player = _FakeAudioPlayerController();
    final handler = TtsAudioHandler(player: player);
    final dir = await Directory.systemTemp.createTemp('jri_replace_source_');
    addTearDown(() => dir.delete(recursive: true));
    final first = File('${dir.path}/first.wav')..writeAsBytesSync([0]);
    final second = File('${dir.path}/second.wav')..writeAsBytesSync([0]);
    player.sourceGate = Completer<void>();
    final old = handler.playFileQueue(first,
        duration: const Duration(seconds: 1),
        totalDuration: const Duration(seconds: 1));
    await player.sourceStarted.future;
    final next = handler.playFileQueue(second,
        duration: const Duration(seconds: 1),
        totalDuration: const Duration(seconds: 1));
    player.sourceGate!.complete();
    await old;
    await next;
    expect(handler.mediaItem.value!.id, second.uri.toString());
    expect(player.playCalls, 1);
  });

  test('native Stop follows the same two-press and Play reset rules', () async {
    final player = _FakeAudioPlayerController();
    final handler = TtsAudioHandler(player: player);
    final dir = await Directory.systemTemp.createTemp('jri_native_stop_');
    addTearDown(() => dir.delete(recursive: true));
    final first = File('${dir.path}/first.wav')..writeAsBytesSync([0]);
    final second = File('${dir.path}/second.wav')..writeAsBytesSync([0]);
    await handler.playFileQueue(first,
        duration: const Duration(seconds: 1),
        totalDuration: const Duration(seconds: 2));
    await handler.appendFileToQueue(second);
    player.currentIndexValue = 1;
    await handler.stop();
    expect(player.currentIndexValue, 1);
    await handler.play();
    await handler.stop();
    expect(player.currentIndexValue, 1);
    await handler.stop();
    expect(player.currentIndexValue, 0);
  });

  test('a new session invalidates an old source before it starts', () async {
    final player = _FakeAudioPlayerController();
    final handler = TtsAudioHandler(player: player);
    final dir = await Directory.systemTemp.createTemp('jri_invalidate_source_');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/first.wav')..writeAsBytesSync([0]);
    player.sourceGate = Completer<void>();
    final old = handler.playFileQueue(file,
        duration: const Duration(seconds: 1),
        totalDuration: const Duration(seconds: 1));
    await player.sourceStarted.future;
    handler.invalidatePendingSource();
    player.sourceGate!.complete();
    await old;
    expect(player.playCalls, 0);
    expect(handler.isPlaying, isFalse);
  });

  test(
      'native Play waits for a replacement source instead of playing the old one',
      () async {
    final player = _FakeAudioPlayerController();
    final handler = TtsAudioHandler(player: player);
    final dir = await Directory.systemTemp.createTemp('jri_invalidated_play_');
    addTearDown(() => dir.delete(recursive: true));
    final first = File('${dir.path}/first.wav')..writeAsBytesSync([0]);
    final second = File('${dir.path}/second.wav')..writeAsBytesSync([0]);
    await handler.playFileQueue(first,
        duration: const Duration(seconds: 1),
        totalDuration: const Duration(seconds: 1));
    handler.invalidatePendingSource();
    await handler.play();
    expect(player.playCalls, 1,
        reason: 'The invalidated audio must not restart');
    await handler.playFileQueue(second,
        duration: const Duration(seconds: 1),
        totalDuration: const Duration(seconds: 1));
    expect(player.playCalls, 2);
    expect(handler.mediaItem.value!.id, second.uri.toString());
  });

  test('a queued old word seek cannot move a replacement source', () async {
    final player = _FakeAudioPlayerController();
    final handler = TtsAudioHandler(player: player);
    final dir = await Directory.systemTemp.createTemp('jri_stale_seek_');
    addTearDown(() => dir.delete(recursive: true));
    final first = File('${dir.path}/first.wav')..writeAsBytesSync([0]);
    final second = File('${dir.path}/second.wav')..writeAsBytesSync([0]);
    await handler.playFileQueue(first,
        duration: const Duration(seconds: 1),
        totalDuration: const Duration(seconds: 1));
    player.seekGate = Completer<void>();
    final blocker = handler.seekToWordTarget(Duration.zero, chunkIndex: 0);
    await player.seekStarted.future;
    final stale =
        handler.seekToWordTarget(const Duration(seconds: 9), chunkIndex: 0);
    handler.invalidatePendingSource();
    handler.setPlaybackDesired(true);
    final replacement = handler.playFileQueue(second,
        duration: const Duration(seconds: 1),
        totalDuration: const Duration(seconds: 1));
    player.seekGate!.complete();
    expect(await blocker, isFalse);
    expect(await stale, isFalse);
    await replacement;
    expect(player.seekCalls.map((call) => call.position),
        isNot(contains(const Duration(seconds: 9))));
    expect(handler.mediaItem.value!.id, second.uri.toString());
  });

  test('native Play resets the Stop sequence in transport order', () async {
    final player = _FakeAudioPlayerController();
    final handler = TtsAudioHandler(player: player);
    final dir = await Directory.systemTemp.createTemp('jri_ordered_stop_');
    addTearDown(() => dir.delete(recursive: true));
    final first = File('${dir.path}/first.wav')..writeAsBytesSync([0]);
    final second = File('${dir.path}/second.wav')..writeAsBytesSync([0]);
    await handler.playFileQueue(first,
        duration: const Duration(seconds: 1),
        totalDuration: const Duration(seconds: 2));
    await handler.appendFileToQueue(second);
    player.currentIndexValue = 1;
    player.seekGate = Completer<void>();
    final firstStop = handler.stop();
    await player.seekStarted.future;
    final play = handler.play();
    player.seekGate!.complete();
    await firstStop;
    await play;
    await handler.stop();
    expect(player.currentIndexValue, 1,
        reason: 'Play between Stops should retain the current block');
  });

  test('native Stop then Play does not lose the Play intent', () async {
    final player = _FakeAudioPlayerController();
    final handler = TtsAudioHandler(player: player);
    final dir = await Directory.systemTemp.createTemp('jri_native_intent_');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/first.wav')..writeAsBytesSync([0]);
    await handler.playFileQueue(file,
        duration: const Duration(seconds: 1),
        totalDuration: const Duration(seconds: 1));
    final container = ProviderContainer(overrides: [
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    addTearDown(container.dispose);
    container.read(ttsServiceProvider);
    await Future<void>.delayed(Duration.zero);
    player.seekGate = Completer<void>();
    final stop = handler.stop();
    await player.seekStarted.future;
    final play = handler.play();
    expect(container.read(playbackDesiredProvider), isTrue);
    handler.setPlaybackDesired(container.read(playbackDesiredProvider));
    player.seekGate!.complete();
    await stop;
    await play;
    expect(handler.playbackDesired, isTrue);
    expect(player.playing, isTrue);
  });

  test('stop rewinds queued playback to the first chunk before stopping',
      () async {
    final player = _FakeAudioPlayerController();
    final handler = TtsAudioHandler(player: player);
    final tempDir = await Directory.systemTemp.createTemp('jri_audio_handler_');
    addTearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });
    final file = File('${tempDir.path}/chunk.wav')..writeAsBytesSync([0]);

    await handler.playFileQueue(
      file,
      duration: const Duration(seconds: 1),
      totalDuration: const Duration(seconds: 3),
    );
    player.currentIndexValue = 1;
    player.stopCalls = 0;

    await handler.hardStop();

    expect(player.seekCalls, hasLength(1));
    expect(player.seekCalls.single.position, Duration.zero);
    expect(player.seekCalls.single.index, 0);
    expect(player.pauseCalls, 1);
    expect(player.stopCalls, 1);
  });
}

class _NoNativePositionPlayer implements AudioPlayerController {
  final positionEvents = StreamController<Duration>.broadcast(sync: true);
  int positionReads = 0;

  @override
  Stream<PlaybackEvent> get playbackEventStream => const Stream.empty();

  @override
  Stream<Duration> get positionStream => positionEvents.stream;

  @override
  Duration get position {
    positionReads++;
    return const Duration(milliseconds: 200);
  }

  @override
  int? get currentIndex => 0;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeAudioPlayerController
    implements
        AudioPlayerController,
        NativePositionSnapshotProvider,
        NativePlaybackSignalProvider {
  SourcePositionSnapshot? snapshotValue;
  final snapshotQueue = <Completer<SourcePositionSnapshot?>>[];
  int snapshotCalls = 0;
  bool snapshotTracksSeek = false;
  bool? nativePlayingOverride;
  final nativeSignals = StreamController<void>.broadcast(sync: true);

  @override
  Stream<void> get nativePlaybackChanges => nativeSignals.stream;

  @override
  Future<NativePositionSnapshot?> nativePositionSnapshot() async {
    snapshotCalls++;
    final value = snapshotQueue.isNotEmpty
        ? await snapshotQueue.removeAt(0).future
        : snapshotValue;
    if (value == null) return null;
    return (
      position: value.position,
      index: value.index,
      isPlaying: nativePlayingOverride ?? playingValue,
    );
  }

  final seekCalls = <_SeekCall>[];
  final positionEvents = StreamController<Duration>.broadcast(sync: true);
  final playingEvents = StreamController<bool>.broadcast(sync: true);
  final playbackEvents = StreamController<PlaybackEvent>.broadcast(sync: true);
  final playSpeeds = <double>[];

  var pauseCalls = 0;
  var failSeek = false;
  var failNextSpeed = false;
  var ignoreSeek = false;
  var stopCalls = 0;
  var playCalls = 0;
  Completer<void>? sourceGate;
  Completer<void> sourceStarted = Completer<void>();
  Completer<void>? stopGate;
  Completer<void> stopStarted = Completer<void>();
  Completer<void>? speedGate;
  Completer<void> speedStarted = Completer<void>();
  Completer<void>? seekGate;
  Completer<void> seekStarted = Completer<void>();
  var playingValue = false;
  var positionValue = Duration.zero;
  var playedPosition = const Duration(seconds: 1);
  var currentIndexValue = 0;
  var speedValue = 1.0;
  var processingStateValue = ProcessingState.ready;

  @override
  Stream<PlaybackEvent> get playbackEventStream => playbackEvents.stream;

  @override
  Stream<Duration> get positionStream => positionEvents.stream;

  @override
  Stream<int?> get currentIndexStream => const Stream<int?>.empty();

  @override
  Stream<bool> get playingStream => playingEvents.stream;

  @override
  Duration get position => positionValue;

  @override
  Duration get bufferedPosition => positionValue;

  @override
  int? get currentIndex => currentIndexValue;

  @override
  bool get playing => playingValue;

  @override
  double get speed => speedValue;

  @override
  ProcessingState get processingState => processingStateValue;

  @override
  Future<void> play() async {
    playCalls += 1;
    playSpeeds.add(speedValue);
    playingValue = true;
    playingEvents.add(true);
    positionValue = playedPosition;
  }

  @override
  Future<void> pause() async {
    pauseCalls += 1;
    playingValue = false;
    playingEvents.add(false);
  }

  @override
  Future<void> stop() async {
    stopCalls += 1;
    final gate = stopGate;
    if (gate != null) {
      if (!stopStarted.isCompleted) stopStarted.complete();
      await gate.future;
      stopGate = null;
    }
    processingStateValue = ProcessingState.idle;
  }

  @override
  Future<void> setSpeed(double speed) async {
    if (failNextSpeed) {
      failNextSpeed = false;
      throw StateError('Native speed update failed');
    }
    final gate = speedGate;
    if (gate != null) {
      if (!speedStarted.isCompleted) speedStarted.complete();
      await gate.future;
      speedGate = null;
    }
    speedValue = speed;
  }

  @override
  Future<void> setAudioSource(AudioSource source) async {
    if (!sourceStarted.isCompleted) sourceStarted.complete();
    final gate = sourceGate;
    if (gate != null) {
      try {
        await gate.future;
      } finally {
        sourceGate = null;
      }
    }
    processingStateValue = ProcessingState.ready;
  }

  @override
  Future<void> seek(Duration position, {int? index}) async {
    if (failSeek) throw StateError('Native seek failed');
    if (ignoreSeek) return;
    final gate = seekGate;
    if (gate != null) {
      if (!seekStarted.isCompleted) seekStarted.complete();
      await gate.future;
      seekGate = null;
    }
    seekCalls.add(_SeekCall(position, index));
    positionValue = position;
    if (index != null) {
      currentIndexValue = index;
    }
    if (snapshotTracksSeek) {
      snapshotValue = (position: position, index: currentIndexValue);
    }
  }
}

class _SeekCall {
  const _SeekCall(this.position, this.index);

  final Duration position;
  final int? index;
}
