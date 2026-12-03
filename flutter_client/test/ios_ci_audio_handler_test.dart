import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:just_read_it/services/audio_handler.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const token = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';

  test('CI rewind is explicit and waits for native confirmation', () async {
    final player = _Player()
      ..playingValue = false
      ..ciSeekDelay = Completer<void>();
    final handler = TtsAudioHandler(player: player);
    final pending = handler.seekIosCiFirstItem(token);
    await Future<void>.delayed(Duration.zero);
    expect(player.ciSeekCalls, 1);
    expect(player.lastCiSeekToken, token);
    expect(player.positionReads, 0);
    player.ciSeekDelay!.complete();
    expect(await pending, isTrue);
  });

  test('CI rewind refuses active playback and honors late cancellation',
      () async {
    final player = _Player();
    final handler = TtsAudioHandler(player: player);
    expect(await handler.seekIosCiFirstItem(token), isFalse);
    expect(player.ciSeekCalls, 0);
    player.playingValue = false;
    player.ciSeekDelay = Completer<void>();
    var cancelled = false;
    final pending =
        handler.seekIosCiFirstItem(token, isCancelled: () => cancelled);
    await Future<void>.delayed(Duration.zero);
    expect(player.ciSeekCalls, 1);
    cancelled = true;
    player.ciSeekDelay!.complete();
    expect(await pending, isFalse);
    expect(player.positionReads, 0);
  });

  test('CI rewind accepts playback events while still invalidating snapshots',
      () async {
    final events = StreamController<PlaybackEvent>.broadcast(sync: true);
    addTearDown(events.close);
    final player = _Player()
      ..playingValue = false
      ..playbackUpdates = events.stream
      ..ciSeekDelay = Completer<void>();
    final handler = TtsAudioHandler(player: player)
      ..enableSnapshotDiagnostics(true);
    final pending = handler.seekIosCiFirstItem(token);
    await Future<void>.delayed(Duration.zero);
    final before = handler.snapshotDiagnostics['invalidations'] ?? 0;
    events.add(PlaybackEvent(processingState: ProcessingState.buffering));
    events.add(PlaybackEvent(processingState: ProcessingState.ready));
    expect(handler.snapshotDiagnostics['invalidations'], greaterThan(before));
    player.ciSeekDelay!.complete();
    expect(await pending, isTrue);
  });

  test('CI rewind rejects a completed direct seek during native seek',
      () async {
    final player = _Player()
      ..playingValue = false
      ..ciSeekDelay = Completer<void>();
    final handler = TtsAudioHandler(player: player);
    final pending = handler.seekIosCiFirstItem(token);
    await Future<void>.delayed(Duration.zero);
    await handler.seek(const Duration(seconds: 7));
    player.ciSeekDelay!.complete();
    expect(await pending, isFalse);
  });

  test('CI rewind rejects a competing queued seek before it executes',
      () async {
    final player = _Player()
      ..playingValue = false
      ..ciSeekDelay = Completer<void>();
    final handler = TtsAudioHandler(player: player);
    final pending = handler.seekIosCiFirstItem(token);
    await Future<void>.delayed(Duration.zero);
    final competing = handler.seekToWordTarget(const Duration(seconds: 7));
    player.ciSeekDelay!.complete();
    expect(await pending, isFalse);
    expect(await competing, isTrue);
  });

  test('CI rewind rejects playback starting and stopping during native seek',
      () async {
    final playing = StreamController<bool>.broadcast(sync: true);
    addTearDown(playing.close);
    final player = _Player()
      ..playingValue = false
      ..playingUpdates = playing.stream
      ..ciSeekDelay = Completer<void>();
    final handler = TtsAudioHandler(player: player);
    final pending = handler.seekIosCiFirstItem(token);
    await Future<void>.delayed(Duration.zero);
    player.playingValue = true;
    playing.add(true);
    player.playingValue = false;
    playing.add(false);
    player.ciSeekDelay!.complete();
    expect(await pending, isFalse);
  });

  test('CI rewind rechecks conflicts after playing listener cleanup', () async {
    final cancelling = Completer<void>();
    final cancelStarted = Completer<void>();
    final playing = StreamController<bool>(
        sync: true,
        onCancel: () {
          cancelStarted.complete();
          return cancelling.future;
        });
    final player = _Player()
      ..playingValue = false
      ..playingUpdates = playing.stream
      ..ciSeekDelay = Completer<void>();
    final handler = TtsAudioHandler(player: player);
    final pending = handler.seekIosCiFirstItem(token);
    await Future<void>.delayed(Duration.zero);
    player.ciSeekDelay!.complete();
    await cancelStarted.future;
    await handler.setPlaybackSpeed(1.5);
    cancelling.complete();
    expect(await pending, isFalse);
    await playing.close();
  });

  test('CI rewind refuses a speed operation already in flight', () async {
    final player = _Player()
      ..playingValue = false
      ..speedDelay = Completer<void>();
    final handler = TtsAudioHandler(player: player);
    final speed = handler.setPlaybackSpeed(1.5);
    await Future<void>.delayed(Duration.zero);
    expect(await handler.seekIosCiFirstItem(token), isFalse);
    expect(player.ciSeekCalls, 0);
    player.speedDelay!.complete();
    await speed;
  });

  test('CI rewind rejects a completed speed change during native seek',
      () async {
    final player = _Player()
      ..playingValue = false
      ..ciSeekDelay = Completer<void>();
    final handler = TtsAudioHandler(player: player);
    final pending = handler.seekIosCiFirstItem(token);
    await Future<void>.delayed(Duration.zero);
    await handler.setPlaybackSpeed(1.5);
    player.ciSeekDelay!.complete();
    expect(await pending, isFalse);
  });

  test('CI rewind rejects a source replacement before native response',
      () async {
    final player = _Player()
      ..playingValue = false
      ..ciSeekDelay = Completer<void>();
    final handler = TtsAudioHandler(player: player);
    final pending = handler.seekIosCiFirstItem(token);
    await Future<void>.delayed(Duration.zero);
    handler.invalidatePendingSource();
    player.ciSeekDelay!.complete();
    expect(await pending, isFalse);
  });

  test('CI cancellation rejects a racing successful native response', () async {
    final player = _Player()
      ..playingValue = false
      ..ciSeekDelay = Completer<void>();
    final handler = TtsAudioHandler(player: player);
    final pending = handler.seekIosCiFirstItem(token);
    await Future<void>.delayed(Duration.zero);
    expect(await handler.cancelIosCiFirstItem(token), isTrue);
    player.ciSeekDelay!.complete();
    expect(await pending, isFalse);
  });

  test('CI rewind cancellation bypasses the in-flight seek queue', () async {
    final player = _Player()
      ..playingValue = false
      ..ciSeekDelay = Completer<void>();
    final handler = TtsAudioHandler(player: player);
    final pending = handler.seekIosCiFirstItem(token);
    final failed = expectLater(pending, throwsStateError);
    await Future<void>.delayed(Duration.zero);
    expect(player.ciSeekCalls, 1);
    expect(await handler.cancelIosCiFirstItem(token), isTrue);
    expect(player.ciCancelCalls, 1);
    player.ciSeekDelay!.completeError(StateError('native rewind cancelled'));
    await failed;
  });

  test('CI reads use explicit native capability and reject invalidated source',
      () async {
    final player = _Player();
    final handler = TtsAudioHandler(player: player);
    final arm = await handler.armIosCiPositionRecorder(token);
    expect(arm.position, const Duration(seconds: 1));
    expect((await handler.readIosCiPosition(token)).position,
        const Duration(seconds: 2));
    expect((await handler.readIosCiLifecycle(token)).length, 3);
    expect(player.positionReads, 0);
    await expectLater(handler.readIosCiPosition('wrong'), throwsStateError);
    handler.invalidatePendingSource();
    await expectLater(handler.readIosCiPosition(token), throwsStateError);
    await expectLater(handler.readIosCiLifecycle(token), throwsStateError);
    await handler.disarmIosCiPositionRecorder(token);
    expect(player.disarmed, isTrue);
    expect(player.positionReads, 0);
  });

  for (final operation in ['seek', 'speed']) {
    Future<void> change(TtsAudioHandler handler) async {
      if (operation == 'seek') {
        expect(
            await handler.seekToWordTarget(const Duration(seconds: 3)), isTrue);
      } else {
        await handler.setPlaybackSpeed(1.5);
      }
    }

    test('completed $operation rejects an in-flight arm', () async {
      final player = _Player()..armDelay = Completer<IosCiPositionSample>();
      final handler = TtsAudioHandler(player: player);
      final pending = handler.armIosCiPositionRecorder(token);
      await change(handler);
      player.armDelay!.complete(_sample('arm', 0, 1));
      await expectLater(pending, throwsStateError);
      expect(player.disarmed, isTrue);
    });

    test('completed $operation rejects an in-flight position read', () async {
      final player = _Player();
      final handler = TtsAudioHandler(player: player);
      await handler.armIosCiPositionRecorder(token);
      player.snapshotDelay = Completer<IosCiPositionSample>();
      final pending = handler.readIosCiPosition(token);
      await change(handler);
      player.snapshotDelay!.complete(_sample('snapshot', 4, 2));
      await expectLater(pending, throwsStateError);
      await handler.disarmIosCiPositionRecorder(token);
    });

    test('completed $operation rejects an in-flight lifecycle read', () async {
      final player = _Player();
      final handler = TtsAudioHandler(player: player);
      await handler.armIosCiPositionRecorder(token);
      player.lifecycleDelay = Completer<List<IosCiPositionSample>>();
      final pending = handler.readIosCiLifecycle(token);
      await change(handler);
      player.lifecycleDelay!.complete([
        _sample('background', 1, 1),
        _sample('foreground', 2, 2),
        _sample('active', 3, 2),
      ]);
      await expectLater(pending, throwsStateError);
      await handler.disarmIosCiPositionRecorder(token);
    });
  }

  test('arm result is rejected and cleaned up if source changes in flight',
      () async {
    final player = _Player()..armDelay = Completer<IosCiPositionSample>();
    final handler = TtsAudioHandler(player: player);
    final future = handler.armIosCiPositionRecorder(token);
    handler.invalidatePendingSource();
    player.armDelay!.complete(_sample('arm', 0, 1));
    await expectLater(future, throwsStateError);
    expect(player.disarmed, isTrue);
  });
}

IosCiPositionSample _sample(String event, int sequence, int seconds) =>
    IosCiPositionSample(
        event: event,
        sequence: sequence,
        position: Duration(seconds: seconds),
        index: 0,
        beforeTicks: sequence * 2,
        afterTicks: sequence * 2 + 1,
        timebaseNumer: 1,
        timebaseDenom: 1,
        rate: 1,
        timeControlStatus: 2);

class _Player implements AudioPlayerController, IosCiPositionProvider {
  Completer<IosCiPositionSample>? armDelay;
  Completer<void>? ciSeekDelay;
  Completer<void>? speedDelay;
  int ciSeekCalls = 0;
  int ciCancelCalls = 0;
  String? lastCiSeekToken;
  bool playingValue = true;
  Stream<bool> playingUpdates = const Stream.empty();
  Stream<PlaybackEvent> playbackUpdates = const Stream.empty();
  Completer<IosCiPositionSample>? snapshotDelay;
  Completer<List<IosCiPositionSample>>? lifecycleDelay;
  int positionReads = 0;
  bool disarmed = false;
  @override
  Duration get position {
    positionReads++;
    return const Duration(days: 1);
  }

  @override
  Duration get bufferedPosition => Duration.zero;
  @override
  int? get currentIndex => 0;
  @override
  bool get playing => playingValue;
  @override
  double get speed => 1;
  @override
  ProcessingState get processingState => ProcessingState.ready;
  @override
  Stream<PlaybackEvent> get playbackEventStream => playbackUpdates;
  @override
  Stream<Duration> get positionStream => const Stream.empty();
  @override
  Stream<int?> get currentIndexStream => const Stream.empty();
  @override
  Stream<bool> get playingStream => playingUpdates;
  @override
  Future<void> iosCiSeekFirst(String token) {
    ciSeekCalls++;
    lastCiSeekToken = token;
    return ciSeekDelay?.future ?? Future.value();
  }

  @override
  Future<bool> iosCiCancelSeekFirst(String token) async {
    ciCancelCalls++;
    return true;
  }

  @override
  Future<IosCiPositionSample> iosCiArm(String token, int index) =>
      armDelay?.future ?? Future.value(_sample('arm', 0, 1));
  @override
  Future<IosCiPositionSample> iosCiSnapshot(String token) =>
      snapshotDelay?.future ?? Future.value(_sample('snapshot', 4, 2));
  @override
  Future<List<IosCiPositionSample>> iosCiLifecycle(String token) =>
      lifecycleDelay?.future ??
      Future.value([
        _sample('background', 1, 1),
        _sample('foreground', 2, 2),
        _sample('active', 3, 2),
      ]);
  @override
  Future<void> iosCiDisarm(String token) async {
    disarmed = true;
  }

  @override
  Future<void> play() async {}
  @override
  Future<void> pause() async {}
  @override
  Future<void> stop() async {}
  @override
  Future<void> setSpeed(double speed) => speedDelay?.future ?? Future.value();
  @override
  Future<void> setAudioSource(AudioSource source) async {}
  @override
  Future<void> seek(Duration position, {int? index}) async {}
}
