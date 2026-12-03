import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:just_read_it/services/audio_handler.dart';

import '../integration_test/emulator_long_markdown_flow_test.dart' as flow;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const token = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';

  test('rewinds the current indexed item only after native confirmation',
      () async {
    final dir = await Directory.systemTemp.createTemp('jri_ci_indexed_');
    addTearDown(() => dir.delete(recursive: true));
    final player = _Player();
    addTearDown(player.close);
    final handler = TtsAudioHandler(player: player);
    await handler.playFileQueue(File('${dir.path}/0.wav'),
        duration: const Duration(seconds: 2), totalDuration: null);
    await handler.appendFileToQueue(File('${dir.path}/1.wav'));
    player.setIndex(1);
    await handler.pause();
    final generation = handler.queueGeneration;
    player.seekDelay = Completer<void>();
    final pending = handler.seekIosCiItem(token, 1, generation: generation);
    await Future<void>.delayed(Duration.zero);
    expect(player.seekCalls, [1]);
    player.seekDelay!.complete();
    expect(await pending, isTrue);
    expect(
        await handler.seekIosCiItem(token, 0, generation: generation), isFalse);
    expect(await handler.seekIosCiItem(token, 1, generation: generation + 1),
        isFalse);
    await handler.hardStop();
  });

  test('rejects an indexed seek if the item changes and changes back',
      () async {
    final dir = await Directory.systemTemp.createTemp('jri_ci_index_race_');
    addTearDown(() => dir.delete(recursive: true));
    final player = _Player();
    addTearDown(player.close);
    final handler = TtsAudioHandler(player: player);
    await handler.playFileQueue(File('${dir.path}/0.wav'),
        duration: const Duration(seconds: 2), totalDuration: null);
    await handler.appendFileToQueue(File('${dir.path}/1.wav'));
    player.setIndex(1);
    await handler.pause();
    player.seekDelay = Completer<void>();
    final pending =
        handler.seekIosCiItem(token, 1, generation: handler.queueGeneration);
    await Future<void>.delayed(Duration.zero);
    player.setIndex(0);
    player.setIndex(1);
    player.seekDelay!.complete();
    expect(await pending, isFalse);
    await handler.hardStop();
  });

  test('indexed seek cancellation invalidates even a successful late response',
      () async {
    final dir = await Directory.systemTemp.createTemp('jri_ci_index_cancel_');
    addTearDown(() => dir.delete(recursive: true));
    final player = _Player();
    addTearDown(player.close);
    final handler = TtsAudioHandler(player: player);
    await handler.playFileQueue(File('${dir.path}/0.wav'),
        duration: const Duration(seconds: 2), totalDuration: null);
    await handler.appendFileToQueue(File('${dir.path}/1.wav'));
    player.setIndex(1);
    await handler.pause();
    player.seekDelay = Completer<void>();
    final pending =
        handler.seekIosCiItem(token, 1, generation: handler.queueGeneration);
    await Future<void>.delayed(Duration.zero);
    expect(await handler.cancelIosCiItem(token), isTrue);
    expect(player.cancelCalls, 1);
    player.seekDelay!.complete();
    expect(await pending, isFalse);
    await handler.hardStop();
  });

  test('initial playback is observed on item zero before later selection',
      () async {
    final dir = await Directory.systemTemp.createTemp('jri_ci_initial_');
    addTearDown(() => dir.delete(recursive: true));
    final player = _Player();
    addTearDown(player.close);
    final handler = TtsAudioHandler(player: player);
    await handler.playFileQueue(File('${dir.path}/0.wav'),
        duration: const Duration(seconds: 2), totalDuration: null);
    await handler.play();
    final initial = await flow.captureInitialNativePlayback(handler,
        readForTesting: (_) async => (
              index: 0,
              position: const Duration(milliseconds: 50),
              isPlaying: true
            ));
    expect(initial.generation, handler.queueGeneration);
    expect(initial.position, const Duration(milliseconds: 50));
    await expectLater(
        flow.captureInitialNativePlayback(handler,
            readForTesting: (_) async =>
                (index: 1, position: Duration.zero, isPlaying: true)),
        throwsStateError);
    await expectLater(
        flow.captureInitialNativePlayback(handler, readForTesting: (_) async {
          await handler.playFileQueue(File('${dir.path}/replacement.wav'),
              duration: const Duration(seconds: 2), totalDuration: null);
          return (index: 0, position: Duration.zero, isPlaying: true);
        }),
        throwsStateError);
    await handler.hardStop();
  });

  test('initial Android sample waits for native playing and rejects timeout',
      () async {
    final dir = await Directory.systemTemp.createTemp('jri_ci_initial_wait_');
    addTearDown(() => dir.delete(recursive: true));
    final player = _Player();
    addTearDown(player.close);
    final handler = TtsAudioHandler(player: player);
    await handler.playFileQueue(File('${dir.path}/0.wav'),
        duration: const Duration(seconds: 2), totalDuration: null);
    await handler.play();
    var calls = 0;
    final result = await flow.captureInitialNativePlayback(handler,
        timeout: const Duration(seconds: 1), readForTesting: (_) async {
      calls++;
      if (calls == 1) return null; // Unavailable or expired native snapshot.
      if (calls == 2) {
        return (index: 0, position: Duration.zero, isPlaying: false);
      }
      return (
        index: 0,
        position: const Duration(milliseconds: 25),
        isPlaying: true
      );
    });
    expect(calls, 3);
    expect(result.position, const Duration(milliseconds: 25));
    var replacementReads = 0;
    await expectLater(
        flow.captureInitialNativePlayback(handler,
            timeout: const Duration(seconds: 1), readForTesting: (_) async {
          if (++replacementReads == 1) {
            return (index: 0, position: Duration.zero, isPlaying: false);
          }
          await handler.playFileQueue(File('${dir.path}/replacement.wav'),
              duration: const Duration(seconds: 2), totalDuration: null);
          return (index: 0, position: Duration.zero, isPlaying: true);
        }),
        throwsStateError);
    await handler.play();
    await expectLater(
        flow.captureInitialNativePlayback(handler,
            timeout: const Duration(milliseconds: 45),
            readForTesting: (_) async =>
                (index: 0, position: Duration.zero, isPlaying: false)),
        throwsA(isA<TimeoutException>()));
    await handler.hardStop();
  });

  test('initial iOS probe waits for fresh native playing and always disarms',
      () async {
    var reads = 0;
    var disarms = 0;
    final position = await flow.waitForInitialIosPlayback(
      isCurrent: () => true,
      timeout: const Duration(seconds: 1),
      arm: () async => _sample('arm', 0, 0, 0, playing: false, status: 1),
      read: () async {
        reads++;
        return _sample('snapshot', reads, 0, reads * 1000,
            playing: reads > 1, status: reads > 1 ? 2 : 1);
      },
      disarm: () async => disarms++,
    );
    expect(reads, 2);
    expect(position, const Duration(milliseconds: 2));
    expect(disarms, 1);

    reads = 0;
    final fresh = await flow.waitForInitialIosPlayback(
      isCurrent: () => true,
      timeout: const Duration(seconds: 1),
      arm: () async {
        await Future<void>.delayed(const Duration(milliseconds: 25));
        return _sample('arm', 0, 0, 1000);
      },
      read: () async {
        reads++;
        return _sample('snapshot', 1, 0, 2000);
      },
      disarm: () async => disarms++,
    );
    expect(reads, 1);
    expect(fresh, const Duration(milliseconds: 2));
    expect(disarms, 2);

    await expectLater(
      flow.waitForInitialIosPlayback(
        isCurrent: () => true,
        timeout: const Duration(milliseconds: 45),
        arm: () async => _sample('arm', 0, 0, 0, playing: false, status: 1),
        read: () async =>
            _sample('snapshot', ++reads, 0, 0, playing: false, status: 1),
        disarm: () async => disarms++,
      ),
      throwsA(isA<TimeoutException>()),
    );
    expect(disarms, 3);
    var current = true;
    await expectLater(
      flow.waitForInitialIosPlayback(
        isCurrent: () => current,
        timeout: const Duration(seconds: 1),
        arm: () async => _sample('arm', 0, 0, 0, playing: false, status: 1),
        read: () async {
          current = false;
          return _sample('snapshot', 1, 0, 1000);
        },
        disarm: () async => disarms++,
      ),
      throwsStateError,
    );
    expect(disarms, 4);
  });

  test('initial iOS probe rejects stale sequence and cleans up a late arm',
      () async {
    var disarms = 0;
    await expectLater(
      flow.waitForInitialIosPlayback(
        isCurrent: () => true,
        timeout: const Duration(seconds: 1),
        arm: () async => _sample('arm', 0, 0, 0, playing: false, status: 1),
        read: () async => _sample('snapshot', 0, 0, 1000),
        disarm: () async => disarms++,
      ),
      throwsStateError,
    );
    expect(disarms, 1);
    final pending = Completer<IosCiPositionSample>();
    await expectLater(
      flow.waitForInitialIosPlayback(
        isCurrent: () => true,
        timeout: const Duration(milliseconds: 25),
        arm: () => pending.future,
        read: () async => _sample('snapshot', 1, 0, 1000),
        disarm: () async => disarms++,
      ),
      throwsA(isA<TimeoutException>()),
    );
    expect(disarms, 1);
    pending.complete(_sample('arm', 0, 0, 0));
    await Future<void>.delayed(Duration.zero);
    expect(disarms, 2);
  });

  test('Android background bracket is invalidated on any foreground transition',
      () {
    final observer = flow.AndroidBackgroundObserver();
    observer.didChangeAppLifecycleState(AppLifecycleState.inactive);
    expect(observer.background.isCompleted, isFalse);
    observer.didChangeAppLifecycleState(AppLifecycleState.paused);
    expect(observer.isBackground, isTrue);
    expect(observer.background.isCompleted, isTrue);
    final revision = observer.revision;
    observer.didChangeAppLifecycleState(AppLifecycleState.hidden);
    expect(observer.isBackground, isFalse);
    expect(observer.foreground.isCompleted, isTrue);
    expect(observer.revision, greaterThan(revision));
    observer.didChangeAppLifecycleState(AppLifecycleState.paused);
    expect(observer.isBackground, isFalse);
  });

  test('Android proof needs eight background seconds and real queue progress',
      () {
    const durations = [
      Duration(seconds: 4),
      Duration(seconds: 20),
      Duration(seconds: 15)
    ];
    const start = (index: 1, position: Duration(seconds: 3), isPlaying: true);
    const end = (index: 2, position: Duration(seconds: 1), isPlaying: true);
    flow.validateAndroidBackgroundProgress(
        start: start,
        end: end,
        startDurations: durations,
        endDurations: durations,
        elapsed: const Duration(seconds: 8));
    expect(
        () => flow.validateAndroidBackgroundProgress(
            start: start,
            end: end,
            startDurations: durations,
            endDurations: durations,
            elapsed: const Duration(microseconds: 7999999)),
        throwsStateError);
    expect(
        () => flow.validateAndroidBackgroundProgress(
            start: start,
            end: start,
            startDurations: durations,
            endDurations: durations,
            elapsed: const Duration(seconds: 8)),
        throwsStateError);
    expect(
        () => flow.validateAndroidBackgroundProgress(
            start: start,
            end: (
              index: 1,
              position: const Duration(milliseconds: 4999),
              isPlaying: true
            ),
            startDurations: durations,
            endDurations: durations,
            elapsed: const Duration(seconds: 8)),
        throwsStateError);
    expect(
        () => flow.validateAndroidBackgroundProgress(
            start: start,
            end: end,
            startDurations: durations,
            endDurations: [const Duration(seconds: 5), ...durations.skip(1)],
            elapsed: const Duration(seconds: 8)),
        throwsStateError);
  });

  test('iOS final arm rejects queue replacement or transient item change',
      () async {
    final dir = await Directory.systemTemp.createTemp('jri_ci_arm_');
    addTearDown(() => dir.delete(recursive: true));
    final player = _Player();
    addTearDown(player.close);
    final handler = TtsAudioHandler(player: player);
    await handler.playFileQueue(File('${dir.path}/0.wav'),
        duration: const Duration(seconds: 2), totalDuration: null);
    await handler.appendFileToQueue(File('${dir.path}/1.wav'));
    player.setIndex(1);
    await handler.play();
    final generation = handler.queueGeneration;
    var disarms = 0;
    final pending = Completer<IosCiPositionSample>();
    final future = flow.armSelectedIosRecorder(
        handler: handler,
        generation: generation,
        index: 1,
        arm: () => pending.future,
        disarm: () async {
          disarms++;
        });
    player.setIndex(0);
    player.setIndex(1);
    pending.complete(_sample('arm', 0, 1, 100000));
    await expectLater(future, throwsStateError);
    expect(disarms, 1);
    final replacing = Completer<IosCiPositionSample>();
    final replacementArm = flow.armSelectedIosRecorder(
        handler: handler,
        generation: generation,
        index: 1,
        arm: () => replacing.future,
        disarm: () async {
          disarms++;
        });
    await handler.playFileQueue(File('${dir.path}/replacement.wav'),
        duration: const Duration(seconds: 2), totalDuration: null);
    replacing.complete(_sample('arm', 0, 1, 100000));
    await expectLater(replacementArm, throwsStateError);
    expect(disarms, 2);
    player.setIndex(1);
    await expectLater(
        flow.armSelectedIosRecorder(
            handler: handler,
            generation: generation,
            index: 1,
            arm: () async => _sample('arm', 0, 1, 100000),
            disarm: () async {
              disarms++;
            }),
        throwsStateError);
    expect(disarms, 2);
    await handler.hardStop();
  });

  test('native queue progress uses measured durations across item boundaries',
      () {
    const durations = [
      Duration(seconds: 4),
      Duration(seconds: 20),
      Duration(seconds: 15)
    ];
    final before = flow.nativeQueuePosition(
        (index: 1, position: const Duration(seconds: 3), isPlaying: true),
        durations);
    final after = flow.nativeQueuePosition(
        (index: 2, position: const Duration(seconds: 1), isPlaying: true),
        durations);
    expect(before, const Duration(seconds: 7));
    expect(after, const Duration(seconds: 25));
    expect(after, greaterThan(before));
    expect(
        () => flow.nativeQueuePosition(
            (index: 2, position: Duration.zero, isPlaying: true),
            durations.take(2).toList()),
        throwsStateError);
    expect(
        () => flow.nativeQueuePosition(
            (index: 1, position: const Duration(seconds: 21), isPlaying: true),
            durations),
        throwsStateError);
    expect(
        () => flow.nativeQueuePosition(
            (index: 1, position: Duration.zero, isPlaying: false), durations),
        throwsStateError);
  });

  test(
      'played WAV proof rejects wrong item, no progress and paused native state',
      () {
    final first = _sample('arm', 0, 1, 100000);
    final valid = _sample('snapshot', 1, 1, 900001);
    final interval = flow.validateIosSelectedPlayback(first, valid, 1);
    expect(interval.start, const Duration(milliseconds: 100));
    expect(interval.end, const Duration(microseconds: 900001));
    expect(
        () => flow.validateIosSelectedPlayback(
            first, _sample('snapshot', 1, 0, 900001), 1),
        throwsStateError);
    expect(
        () => flow.validateIosSelectedPlayback(
            first, _sample('snapshot', 1, 1, 700000), 1),
        throwsStateError);
    expect(
        () => flow.validateIosSelectedPlayback(
            first, _sample('snapshot', 1, 1, 900001, playing: false), 1),
        throwsStateError);
    expect(
        () => flow.validateIosSelectedPlayback(
            first, _sample('snapshot', 0, 1, 900001), 1),
        throwsStateError);
  });

  test('background preparation requires the selected native item', () async {
    var reads = 0;
    final result = await flow.prepareIosPlaybackForRecording(
      pause: () async {},
      seekFirst: (_) async => true,
      cancelSeek: () async => true,
      play: () async {},
      playingFirstItem: () => true,
      armProbe: () async => _sample('arm', 0, 1, 100000),
      readProbe: () async => ++reads == 1
          ? _sample('snapshot', 1, 1, 200000)
          : _sample('snapshot', 2, 1, 500001),
      disarmProbe: () async {},
      expectedIndex: 1,
      delay: (_) async {},
    );
    expect(result.index, 1);
    await expectLater(
        flow.prepareIosPlaybackForRecording(
          pause: () async {},
          seekFirst: (_) async => true,
          cancelSeek: () async => true,
          play: () async {},
          playingFirstItem: () => true,
          armProbe: () async => _sample('arm', 0, 0, 100000),
          readProbe: () async => _sample('snapshot', 1, 0, 200000),
          disarmProbe: () async {},
          expectedIndex: 1,
          delay: (_) async {},
        ),
        throwsStateError);
  });
}

IosCiPositionSample _sample(String event, int sequence, int index, int position,
        {bool playing = true, int? status}) =>
    IosCiPositionSample(
        event: event,
        sequence: sequence,
        index: index,
        position: Duration(microseconds: position),
        beforeTicks: sequence * 2,
        afterTicks: sequence * 2 + 1,
        timebaseNumer: 1,
        timebaseDenom: 1,
        rate: playing ? 1 : 0,
        timeControlStatus: status ?? (playing ? 2 : 0));

class _Player implements AudioPlayerController, IosCiIndexedSeekProvider {
  bool playingValue = false;
  int index = 0;
  Completer<void>? seekDelay;
  final seekCalls = <int>[];
  int cancelCalls = 0;
  final indices = StreamController<int?>.broadcast(sync: true);
  final playEvents = StreamController<bool>.broadcast(sync: true);
  void setIndex(int value) {
    index = value;
    indices.add(value);
  }

  Future<void> close() async {
    await indices.close();
    await playEvents.close();
  }

  @override
  Future<void> iosCiSeekItem(String token, int index) {
    seekCalls.add(index);
    return seekDelay?.future ?? Future<void>.value();
  }

  @override
  Future<bool> iosCiCancelSeekItem(String token) async {
    cancelCalls++;
    return true;
  }

  @override
  Stream<PlaybackEvent> get playbackEventStream => const Stream.empty();
  @override
  Stream<Duration> get positionStream => const Stream.empty();
  @override
  Stream<int?> get currentIndexStream => indices.stream;
  @override
  Stream<bool> get playingStream => playEvents.stream;
  @override
  Duration get position => const Duration(seconds: 1);
  @override
  Duration get bufferedPosition => Duration.zero;
  @override
  int? get currentIndex => index;
  @override
  bool get playing => playingValue;
  @override
  double get speed => 1;
  @override
  ProcessingState get processingState => ProcessingState.ready;
  @override
  Future<void> play() async {
    playingValue = true;
    playEvents.add(true);
  }

  @override
  Future<void> pause() async {
    playingValue = false;
    playEvents.add(false);
  }

  @override
  Future<void> stop() async {
    playingValue = false;
  }

  @override
  Future<void> setSpeed(double speed) async {}
  @override
  Future<void> setAudioSource(AudioSource source) async {}
  @override
  Future<void> seek(Duration position, {int? index}) async {}
}
