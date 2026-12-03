import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart' show IosCiPositionSample;

import '../integration_test/emulator_long_markdown_flow_test.dart' as flow;

flow.IosBackgroundLifecycleObserver armedObserver(Duration Function() read) =>
    flow.IosBackgroundLifecycleObserver(read,
        backgroundRequested: () => true,
        foregroundRequested: () => true,
        onBackground: () {});

IosCiPositionSample nativeSample(
    String event, int seq, int seconds, int positionUs,
    {int index = 0, bool playing = true, int? callback, int extraDelay = 0}) {
  final ticks = seconds * 1000000000;
  return IosCiPositionSample(
    event: event,
    sequence: seq,
    position: Duration(microseconds: positionUs),
    index: index,
    beforeTicks: ticks + 10 + extraDelay,
    afterTicks: ticks + 20 + extraDelay,
    timebaseNumer: 1,
    timebaseDenom: 1,
    callbackTicks:
        event == 'background' || event == 'foreground' || event == 'active'
            ? callback ?? ticks
            : null,
    rate: playing ? 1 : 0,
    timeControlStatus: playing ? 2 : 0,
  );
}

void main() {
  test('rewind awaits seek, native playback, and probe disarm before returning',
      () async {
    final events = <String>[];
    final seek = Completer<bool>();
    var reads = 0;
    final future = flow.prepareIosPlaybackForRecording(
      pause: () async {
        events.add('pause');
      },
      seekFirst: (_) {
        events.add('seek');
        return seek.future;
      },
      cancelSeek: () async {
        events.add('cancel');
        return true;
      },
      play: () async {
        events.add('play');
      },
      playingFirstItem: () => true,
      armProbe: () async {
        events.add('arm');
        return nativeSample('arm', 0, 1, 100000);
      },
      readProbe: () async {
        events.add('read');
        return ++reads == 1
            ? nativeSample('snapshot', 1, 2, 200000)
            : nativeSample('snapshot', 2, 3, 500001);
      },
      disarmProbe: () async {
        events.add('disarm');
      },
      delay: (_) async {},
    );
    await Future<void>.delayed(Duration.zero);
    expect(events, ['pause', 'seek']);
    seek.complete(true);
    final sample = await future;
    expect(sample.position.inMicroseconds, 500001);
    expect(events, ['pause', 'seek', 'play', 'arm', 'read', 'read', 'disarm']);
  });

  test('cancelled or failed rewind never starts playback or arms recorder',
      () async {
    for (final throws in [false, true]) {
      final events = <String>[];
      await expectLater(
        flow.prepareIosPlaybackForRecording(
          pause: () async {
            events.add('pause');
          },
          seekFirst: (_) async {
            events.add('seek');
            if (throws) throw StateError('seek failed');
            return false;
          },
          cancelSeek: () async {
            events.add('cancel');
            return true;
          },
          play: () async {
            events.add('play');
          },
          playingFirstItem: () => true,
          armProbe: () async {
            events.add('arm');
            return nativeSample('arm', 0, 1, 0);
          },
          readProbe: () async => nativeSample('snapshot', 1, 2, 0),
          disarmProbe: () async {
            events.add('disarm');
          },
          delay: (_) async {},
        ),
        throwsStateError,
      );
      expect(events, ['pause', 'seek', 'cancel']);
    }
  });

  test('timed-out rewind marks pending seek cancelled and does not play',
      () async {
    final seek = Completer<bool>();
    final cancel = Completer<bool>();
    bool Function()? isCancelled;
    var played = false;
    var cancelCalled = false;
    var completed = false;
    final result = flow.prepareIosPlaybackForRecording(
      pause: () async {},
      seekFirst: (cancelled) {
        isCancelled = cancelled;
        return seek.future;
      },
      cancelSeek: () {
        expect(isCancelled!(), isTrue);
        cancelCalled = true;
        return cancel.future;
      },
      play: () async {
        played = true;
      },
      playingFirstItem: () => true,
      armProbe: () async => nativeSample('arm', 0, 1, 0),
      readProbe: () async => nativeSample('snapshot', 1, 2, 0),
      disarmProbe: () async {},
      timeout: const Duration(milliseconds: 20),
    );
    final expectation = expectLater(result, throwsA(isA<TimeoutException>()))
        .then((_) => completed = true);
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(isCancelled!(), isTrue);
    expect(cancelCalled, isTrue);
    expect(completed, isFalse);
    cancel.complete(true);
    await expectation;
    seek.complete(true);
    await Future<void>.delayed(Duration.zero);
    expect(played, isFalse);
  });

  test('failed native cancellation fails closed without playback', () async {
    var played = false;
    bool Function()? cancelled;
    await expectLater(
      flow.prepareIosPlaybackForRecording(
        pause: () async {},
        seekFirst: (check) async {
          cancelled = check;
          return false;
        },
        cancelSeek: () async {
          expect(cancelled!(), isTrue);
          throw StateError('native cancellation failed');
        },
        play: () async {
          played = true;
        },
        playingFirstItem: () => true,
        armProbe: () async => nativeSample('arm', 0, 1, 0),
        readProbe: () async => nativeSample('snapshot', 1, 2, 0),
        disarmProbe: () async {},
      ),
      throwsA(isA<StateError>().having(
          (error) => error.message, 'message', 'native cancellation failed')),
    );
    expect(played, isFalse);
  });

  test('bad native probe disarms and fails closed', () async {
    for (final wrongItem in [true, false]) {
      var disarmed = false;
      await expectLater(
        flow.prepareIosPlaybackForRecording(
          pause: () async {},
          seekFirst: (_) async => true,
          cancelSeek: () async => true,
          play: () async {},
          playingFirstItem: () => true,
          armProbe: () async =>
              nativeSample('arm', 0, 1, 100000, index: wrongItem ? 1 : 0),
          readProbe: () async => nativeSample('snapshot', 1, 2, 200000),
          disarmProbe: () async {
            disarmed = true;
          },
          delay: (_) async {},
        ),
        throwsStateError,
      );
      expect(disarmed, isTrue);
    }
  });

  test('native read errors still disarm probe and stop preparation', () async {
    var disarmed = false;
    await expectLater(
      flow.prepareIosPlaybackForRecording(
        pause: () async {},
        seekFirst: (_) async => true,
        cancelSeek: () async => true,
        play: () async {},
        playingFirstItem: () => true,
        armProbe: () async => nativeSample('arm', 0, 1, 100000),
        readProbe: () async => throw StateError('native read failed'),
        disarmProbe: () async {
          disarmed = true;
        },
      ),
      throwsStateError,
    );
    expect(disarmed, isTrue);
  });

  test('native proof requires ordered same-item progress and stable pause', () {
    final arm = nativeSample('arm', 0, 1, 1000000);
    final bg = nativeSample('background', 1, 2, 2000000);
    final fg = nativeSample('foreground', 2, 11, 11000000);
    final active = nativeSample('active', 3, 12, 12000000);
    final paused = nativeSample('snapshot', 4, 13, 13000000, playing: false);
    final still = nativeSample('snapshot', 5, 16, 13000000, playing: false);
    final resumed = nativeSample('snapshot', 6, 17, 13000000);
    final progressed = nativeSample('snapshot', 7, 18, 14000000);
    Map<String, Object?> validate(
            {List<IosCiPositionSample>? lifecycle,
            IosCiPositionSample? p,
            IosCiPositionSample? s,
            IosCiPositionSample? r,
            IosCiPositionSample? next}) =>
        flow.validateIosNativeProof(
            arm: arm,
            lifecycle: lifecycle ?? [bg, fg, active],
            paused: p ?? paused,
            stillPaused: s ?? still,
            resumed: r ?? resumed,
            resumedProgress: next ?? progressed);
    expect(
        () => validate(lifecycle: [
              bg,
              nativeSample('foreground', 2, 10, 10000000,
                  callback: bg.afterTicks + 7999999999, extraDelay: 20),
              active
            ]),
        throwsStateError);
    expect(
        validate(lifecycle: [
          bg,
          nativeSample('foreground', 2, 10, 10000000,
              callback: bg.afterTicks + 8000000000, extraDelay: 20),
          active
        ])['lifecycle'],
        hasLength(3));
    expect(validate()['lifecycle'], hasLength(3));
    expect(
        () => validate(lifecycle: [
              bg,
              nativeSample('foreground', 2, 10, 10000000, index: 1),
              active
            ]),
        throwsStateError);
    expect(
        () => validate(
            p: nativeSample('snapshot', 3, 12, 12000000, playing: false)),
        throwsStateError);
    expect(
        () => validate(lifecycle: [
              bg,
              nativeSample('foreground', 2, 10, 4000000),
              active
            ]),
        throwsStateError);
    expect(
        () => validate(lifecycle: [
              bg,
              nativeSample('foreground', 2, 10, 10000000,
                  extraDelay: 300000000),
              active
            ]),
        throwsStateError);
    expect(
        () => validate(lifecycle: [
              bg,
              nativeSample('foreground', 2, 10, 4100000, extraDelay: 100000000),
              active
            ]),
        throwsStateError);
    expect(() => validate(p: nativeSample('snapshot', 4, 12, 12000000)),
        throwsStateError);
    expect(
        () => validate(
            s: nativeSample('snapshot', 5, 15, 12100001, playing: false)),
        throwsStateError);
    expect(() => validate(next: nativeSample('snapshot', 7, 17, 12200000)),
        throwsStateError);
  });
  test('lifecycle pair before host requests is ignored', () {
    var backgroundRequested = false;
    var foregroundRequested = false;
    var observed = 0;
    var position = const Duration(seconds: 1);
    final observer = flow.IosBackgroundLifecycleObserver(() => position,
        backgroundRequested: () => backgroundRequested,
        foregroundRequested: () => foregroundRequested,
        onBackground: () => observed++);
    observer.didChangeAppLifecycleState(AppLifecycleState.paused);
    observer.didChangeAppLifecycleState(AppLifecycleState.resumed);
    expect(observer.backgroundPosition, isNull);
    expect(observer.foregroundPosition, isNull);
    expect(observed, 0);

    backgroundRequested = true;
    position = const Duration(seconds: 10);
    observer.didChangeAppLifecycleState(AppLifecycleState.paused);
    observer.didChangeAppLifecycleState(AppLifecycleState.resumed);
    expect(observer.backgroundPosition, const Duration(seconds: 10));
    expect(observer.foregroundPosition, isNull);
    expect(observed, 1);
    foregroundRequested = true;
    position = const Duration(seconds: 13);
    observer.didChangeAppLifecycleState(AppLifecycleState.resumed);
    expect(observer.foregroundPosition, const Duration(seconds: 13));
  });

  test('background request is acknowledged only while foreground', () async {
    var acknowledged = false;
    await expectLater(
      flow.acknowledgeIosBackgroundRequest(
        () async => true,
        () => false,
        () async {
          acknowledged = true;
        },
        timeout: const Duration(milliseconds: 20),
      ),
      throwsStateError,
    );
    expect(acknowledged, isFalse);
    await expectLater(
      flow.acknowledgeIosBackgroundRequest(
        () async => false,
        () => true,
        () async {
          acknowledged = true;
        },
        timeout: const Duration(milliseconds: 20),
      ),
      throwsStateError,
    );
    expect(acknowledged, isFalse);
    await flow.acknowledgeIosBackgroundRequest(
      () async => true,
      () => true,
      () async {
        acknowledged = true;
      },
      timeout: const Duration(seconds: 1),
    );
    expect(acknowledged, isTrue);
  });

  test('immediate pause after acknowledgement is captured', () async {
    var armed = false;
    var observed = false;
    final observer = flow.IosBackgroundLifecycleObserver(() => Duration.zero,
        backgroundRequested: () => armed,
        foregroundRequested: () => false,
        onBackground: () => observed = true);
    await flow.acknowledgeIosBackgroundRequest(
      () async => true,
      () => true,
      () async {
        armed = true;
      },
    );
    observer.didChangeAppLifecycleState(AppLifecycleState.paused);
    expect(observed, isTrue);
    expect(observer.backgroundPosition, Duration.zero);
  });

  test('resume payload records the actual distinct resume value', () {
    final values = flow.iosResumePositions(
      stillPaused: const Duration(milliseconds: 1000),
      resumed: const Duration(milliseconds: 1100),
      resumedProgress: const Duration(milliseconds: 1500),
    );
    expect(values['stillPausedMs'], 1000);
    expect(values['resumedMs'], 1100);
    expect(values['resumedProgressMs'], 1500);
  });
  test('positions are sampled at pause and resume, not earlier or later', () {
    var position = const Duration(seconds: 1);
    final observer = armedObserver(() => position);
    observer.didChangeAppLifecycleState(AppLifecycleState.resumed);
    observer.didChangeAppLifecycleState(AppLifecycleState.inactive);
    expect(observer.backgroundPosition, isNull);
    expect(observer.foregroundPosition, isNull);

    position = const Duration(seconds: 9);
    observer.didChangeAppLifecycleState(AppLifecycleState.paused);
    position = const Duration(seconds: 12);
    observer.didChangeAppLifecycleState(AppLifecycleState.resumed);
    position = const Duration(seconds: 20);
    expect(observer.backgroundPosition, const Duration(seconds: 9));
    expect(observer.foregroundPosition, const Duration(seconds: 12));
  });

  test('host acknowledgement cannot replace foreground lifecycle', () async {
    final observer = armedObserver(() => Duration.zero);
    observer.didChangeAppLifecycleState(AppLifecycleState.paused);
    await expectLater(
      flow.waitForIosForeground(observer, () async => true,
          timeout: const Duration(milliseconds: 20)),
      throwsStateError,
    );
  });

  test('host read is bounded even when it never completes', () async {
    final observer = armedObserver(() => Duration.zero);
    observer.didChangeAppLifecycleState(AppLifecycleState.paused);
    observer.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await expectLater(
      flow.waitForIosForeground(observer, () => Completer<bool>().future,
          timeout: const Duration(milliseconds: 20)),
      throwsA(isA<TimeoutException>()),
    );
  });

  test('foreground without host acknowledgement is bounded', () async {
    final observer = armedObserver(() => Duration.zero);
    observer.didChangeAppLifecycleState(AppLifecycleState.paused);
    observer.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await expectLater(
      flow.waitForIosForeground(observer, () async => false,
          timeout: const Duration(milliseconds: 20)),
      throwsStateError,
    );
    await flow.waitForIosForeground(observer, () async => true,
        timeout: const Duration(seconds: 1));
  });
}
