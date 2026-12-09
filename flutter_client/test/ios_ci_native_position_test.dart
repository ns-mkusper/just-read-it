import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const token = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
  const codec = StandardMethodCodec();
  const root = MethodChannel('com.ryanheise.just_audio.methods');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late AudioPlayer player;
  String? id;
  late Map<String, Object?> response;
  late Map<String, Object?> snapshot;
  Completer<Map<String, Object?>>? snapshotDelay;
  String? armError;
  String? seekError;
  Object? seekResponse;
  Completer<Object?>? seekDelay;
  final calls = <MethodCall>[];

  Map<String, Object> sample(String event, int sequence, int ticks,
          {int index = 0, int position = 0}) =>
      {
        'event': event,
        'sequence': sequence,
        'positionUs': position,
        'index': index,
        'beforeTicks': ticks,
        'afterTicks': ticks + 1,
        'timebaseNumer': 1,
        'timebaseDenom': 1,
        if (event != 'arm' && event != 'snapshot') 'callbackTicks': ticks - 1,
        'rate': 1.0,
        'timeControlStatus': 2
      };

  setUp(() async {
    calls.clear();
    id = null;
    snapshotDelay = null;
    armError = null;
    seekError = null;
    seekDelay = null;
    seekResponse = {'token': token, 'confirmed': true};
    snapshot = sample('snapshot', 4, 50, position: 4000000);
    response = {
      'token': token,
      'events': [
        sample('background', 1, 20, position: 1000000),
        sample('foreground', 2, 30, position: 4000000),
        sample('active', 3, 40, position: 4100000),
      ]
    };
    messenger.setMockMethodCallHandler(root, (call) async {
      if (call.method == 'init') {
        id = (call.arguments as Map)['id'] as String;
        final method = MethodChannel('com.ryanheise.just_audio.methods.$id');
        messenger.setMockMethodCallHandler(method, (call) async {
          calls.add(call);
          if (call.method == 'load') {
            await messenger.handlePlatformMessage(
                'com.ryanheise.just_audio.events.$id',
                codec.encodeSuccessEnvelope({
                  'processingState': 3,
                  'updateTime': 123456,
                  'updatePosition': 0,
                  'bufferedPosition': 0,
                  'duration': 10000000,
                  'icyMetadata': null,
                  'currentIndex': 0,
                  'androidAudioSessionId': null,
                }),
                null);
            return {'duration': 10000000};
          }
          if (call.method == 'jriCiSeekFirst' ||
              call.method == 'jriCiSeekItem') {
            if (seekError != null) {
              throw PlatformException(
                  code: 'jri_ci_unavailable', message: seekError);
            }
            if (seekDelay != null) return await seekDelay!.future;
            final response = Map<Object?, Object?>.from(seekResponse as Map);
            response.putIfAbsent(
                'requestId', () => (call.arguments as Map)['requestId']);
            if (call.method == 'jriCiSeekItem') {
              response.putIfAbsent(
                  'index', () => (call.arguments as Map)['index']);
            }
            return response;
          }
          if (call.method == 'jriCiCancelSeekFirst' ||
              call.method == 'jriCiCancelSeekItem') {
            final args = call.arguments as Map;
            if (seekDelay != null && !seekDelay!.isCompleted) {
              seekDelay!.completeError(PlatformException(
                  code: 'jri_ci_unavailable', message: 'ci_seek_invalidated'));
            }
            return {
              'token': args['token'],
              'requestId': args['requestId'],
              'cancelled': true
            };
          }
          if (call.method == 'jriCiArm') {
            if (armError != null) {
              throw PlatformException(
                  code: 'jri_ci_unavailable', message: armError);
            }
            return sample('arm', 0, 10);
          }
          if (call.method == 'jriCiLifecycle') return response;
          if (call.method == 'jriCiSnapshot') {
            final delayed = snapshotDelay;
            return delayed == null ? snapshot : await delayed.future;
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
    player = AudioPlayer(
        handleInterruptions: false,
        handleAudioSessionActivation: false,
        androidApplyAudioAttributes: false);
    await player
        .setAudioSource(AudioSource.uri(Uri.parse('file:///tmp/ci.wav')));
  });

  tearDown(() async {
    await player.dispose();
    messenger.setMockMethodCallHandler(root, null);
    if (id != null) {
      for (final suffix in ['methods', 'events', 'data']) {
        messenger.setMockMethodCallHandler(
            MethodChannel('com.ryanheise.just_audio.$suffix.$id'), null);
      }
    }
  });

  test('ordinary seek never opts in to the CI rewind', () async {
    await player.seek(Duration.zero, index: 0);
    expect(calls.where((call) => call.method == 'seek'), hasLength(1));
    expect(calls.where((call) => call.method == 'jriCiSeekFirst'), isEmpty);
    await player.iosCiSeekFirst(token);
    expect(
        calls.where((call) => call.method == 'jriCiSeekFirst'), hasLength(1));
  });

  test('CI rewind requires matching confirmation and propagates native failure',
      () async {
    for (final reason in [
      'ci_seek_target_not_ready',
      'ci_seek_timeout',
      'ci_seek_cancelled'
    ]) {
      seekError = reason;
      await expectLater(
        player.iosCiSeekFirst(token),
        throwsA(isA<PlatformException>()
            .having((error) => error.code, 'code', 'jri_ci_unavailable')
            .having((error) => error.message, 'message', reason)),
      );
    }
    seekError = null;
    seekResponse = {'token': token, 'confirmed': false};
    await expectLater(player.iosCiSeekFirst(token), throwsStateError);
    seekResponse = {'token': 'wrong', 'confirmed': true};
    await expectLater(player.iosCiSeekFirst(token), throwsStateError);
    seekResponse = {'token': token, 'requestId': -1, 'confirmed': true};
    await expectLater(player.iosCiSeekFirst(token), throwsStateError);
    seekResponse = {'token': token, 'confirmed': true};
    await player.iosCiSeekFirst(token);
  });

  test('CI rewind cannot overlap another rewind or recorder arm', () async {
    seekDelay = Completer<Object?>();
    final pending = player.iosCiSeekFirst(token);
    await Future<void>.delayed(Duration.zero);
    await expectLater(player.iosCiSeekFirst(token), throwsStateError);
    await expectLater(player.iosCiArm(token, 0), throwsStateError);
    final request = (calls
        .lastWhere((call) => call.method == 'jriCiSeekFirst')
        .arguments as Map)['requestId'];
    seekDelay!
        .complete({'token': token, 'requestId': request, 'confirmed': true});
    await pending;
    expect((await player.iosCiArm(token, 0)).event, 'arm');
    await player.iosCiDisarm(token);
  });

  test('late CI confirmation is rejected after player deactivation', () async {
    seekDelay = Completer<Object?>();
    final pending = player.iosCiSeekFirst(token);
    final failed = expectLater(pending, throwsStateError);
    await Future<void>.delayed(Duration.zero);
    final request = (calls
        .lastWhere((call) => call.method == 'jriCiSeekFirst')
        .arguments as Map)['requestId'];
    await player.stop();
    seekDelay!
        .complete({'token': token, 'requestId': request, 'confirmed': true});
    await failed;
  });

  test('CI cancellation is token and request scoped and cannot repeat',
      () async {
    expect(await player.iosCiCancelSeekFirst(token), isFalse);
    seekDelay = Completer<Object?>();
    final pending = player.iosCiSeekFirst(token);
    final failed = expectLater(
        pending,
        throwsA(isA<PlatformException>().having(
            (error) => error.message, 'message', 'ci_seek_invalidated')));
    await Future<void>.delayed(Duration.zero);
    await expectLater(
        player.iosCiCancelSeekFirst('bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'),
        throwsStateError);
    expect(await player.iosCiCancelSeekFirst(token), isTrue);
    await failed;
    final seek = calls.lastWhere((call) => call.method == 'jriCiSeekFirst');
    final cancel =
        calls.lastWhere((call) => call.method == 'jriCiCancelSeekFirst');
    expect((cancel.arguments as Map)['requestId'],
        (seek.arguments as Map)['requestId']);
    expect(await player.iosCiCancelSeekFirst(token), isFalse);
  });

  test('indexed CI rewind sends and validates the requested item', () async {
    await player.iosCiSeekItem(token, 4);
    final seek = calls.lastWhere((call) => call.method == 'jriCiSeekItem');
    expect((seek.arguments as Map)['index'], 4);
    expect((seek.arguments as Map)['token'], token);
    expect((seek.arguments as Map)['requestId'], isA<int>());
    seekResponse = {'token': token, 'index': 0, 'confirmed': true};
    await expectLater(player.iosCiSeekItem(token, 4), throwsStateError);
    seekResponse = {'token': token, 'index': 4, 'confirmed': false};
    await expectLater(player.iosCiSeekItem(token, 4), throwsStateError);
    seekResponse = {'token': 'wrong', 'index': 4, 'confirmed': true};
    await expectLater(player.iosCiSeekItem(token, 4), throwsStateError);
    seekResponse = {
      'token': token,
      'requestId': -1,
      'index': 4,
      'confirmed': true
    };
    await expectLater(player.iosCiSeekItem(token, 4), throwsStateError);
    final previousCalls = calls.length;
    await expectLater(player.iosCiSeekItem(token, -1), throwsStateError);
    await expectLater(
        player.iosCiSeekItem(token, 0x80000000), throwsStateError);
    expect(calls.length, previousCalls);
  });

  test('indexed rewind propagates native readiness and identity failures',
      () async {
    for (final reason in [
      'ci_seek_not_ready',
      'ci_seek_target_not_ready',
      'ci_seek_unsupported_source',
      'ci_seek_item_changed',
      'ci_seek_invalidated',
      'ci_seek_timeout'
    ]) {
      seekError = reason;
      await expectLater(
          player.iosCiSeekItem(token, 3),
          throwsA(isA<PlatformException>()
              .having((error) => error.message, 'message', reason)));
    }
  });

  test('indexed and first rewinds share the overlap and arm fence', () async {
    seekDelay = Completer<Object?>();
    final pending = player.iosCiSeekItem(token, 3);
    await Future<void>.delayed(Duration.zero);
    await expectLater(player.iosCiSeekFirst(token), throwsStateError);
    await expectLater(player.iosCiSeekItem(token, 4), throwsStateError);
    await expectLater(player.iosCiArm(token, 3), throwsStateError);
    final seek = calls.lastWhere((call) => call.method == 'jriCiSeekItem');
    seekDelay!.complete({
      'token': token,
      'requestId': (seek.arguments as Map)['requestId'],
      'index': 3,
      'confirmed': true
    });
    await pending;
  });

  test('indexed cancellation is token and request scoped', () async {
    expect(await player.iosCiCancelSeekItem(token), isFalse);
    seekDelay = Completer<Object?>();
    final pending = player.iosCiSeekItem(token, 3);
    final failed = expectLater(pending, throwsA(isA<PlatformException>()));
    await Future<void>.delayed(Duration.zero);
    await expectLater(
        player.iosCiCancelSeekItem('bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'),
        throwsStateError);
    expect(await player.iosCiCancelSeekItem(token), isTrue);
    await failed;
    final seek = calls.lastWhere((call) => call.method == 'jriCiSeekItem');
    final cancel =
        calls.lastWhere((call) => call.method == 'jriCiCancelSeekItem');
    expect((cancel.arguments as Map)['requestId'],
        (seek.arguments as Map)['requestId']);
    expect((cancel.arguments as Map)['token'], token);
    expect(await player.iosCiCancelSeekItem(token), isFalse);
  });

  test('indexed late confirmation fails after player deactivation', () async {
    seekDelay = Completer<Object?>();
    final pending = player.iosCiSeekItem(token, 3);
    final failed = expectLater(pending, throwsStateError);
    await Future<void>.delayed(Duration.zero);
    final seek = calls.lastWhere((call) => call.method == 'jriCiSeekItem');
    await player.stop();
    seekDelay!.complete({
      'token': token,
      'requestId': (seek.arguments as Map)['requestId'],
      'index': 3,
      'confirmed': true
    });
    await failed;
  });

  test('returns native records without reading extrapolated position',
      () async {
    final arm = await player.iosCiArm(token, 0);
    expect(arm.event, 'arm');
    final lifecycle = await player.iosCiLifecycle(token);
    expect(
        lifecycle.map((s) => s.event), ['background', 'foreground', 'active']);
    expect(lifecycle[1].position, const Duration(seconds: 4));
    expect((await player.iosCiSnapshot(token)).position,
        const Duration(seconds: 4));
    await player.iosCiDisarm(token);
    expect(
        calls.where((c) => c.method.startsWith('jriCi')).map((c) => c.method),
        ['jriCiArm', 'jriCiLifecycle', 'jriCiSnapshot', 'jriCiDisarm']);
    await expectLater(player.iosCiSnapshot(token), throwsStateError);
  });

  test('rejects missing, stale, mismatched and malformed lifecycle samples',
      () async {
    await player.iosCiArm(token, 0);
    final valid = List<Object>.from(response['events'] as List);
    for (final events in [
      valid.take(2).toList(),
      [valid[1], valid[0], valid[2]],
      [valid[0], sample('foreground', 2, 30, index: 1), valid[2]],
      [valid[0], sample('foreground', 2, 20), valid[2]],
      [valid[0], sample('foreground', 2, 30, position: -1), valid[2]],
      [
        valid[0],
        {...sample('foreground', 2, 30), 'callbackTicks': 31},
        valid[2]
      ],
      [
        valid[0],
        {...sample('foreground', 2, 30), 'timebaseNumer': 2},
        valid[2]
      ],
    ]) {
      response = {'token': token, 'events': events};
      await expectLater(player.iosCiLifecycle(token), throwsStateError);
    }
    response = {'token': 'wrong', 'events': valid};
    await expectLater(player.iosCiLifecycle(token), throwsStateError);
    snapshot = sample('snapshot', 0, 50);
    await expectLater(player.iosCiSnapshot(token), throwsStateError);
    snapshot = sample('snapshot', 5, 50, index: 1);
    await expectLater(player.iosCiSnapshot(token), throwsStateError);
    await expectLater(player.iosCiSnapshot('wrong'), throwsStateError);
    await player.iosCiDisarm(token);
  });

  test('delayed prior-session and duplicate snapshots are rejected', () async {
    await player.iosCiArm(token, 0);
    snapshotDelay = Completer<Map<String, Object?>>();
    final oldRead = player.iosCiSnapshot(token);
    await Future<void>.delayed(Duration.zero);
    await player.iosCiDisarm(token);
    await player.iosCiArm(token, 0);
    final delayed = snapshotDelay!;
    snapshotDelay = null;
    expect((await player.iosCiSnapshot(token)).sequence, 4);
    await expectLater(player.iosCiSnapshot(token), throwsStateError);
    delayed.complete(sample('snapshot', 5, 60));
    await expectLater(oldRead, throwsStateError);
    await player.iosCiDisarm(token);
  });

  test('native seek guard errors cannot arm or fall back to Dart position',
      () async {
    for (final reason in [
      'seek_pending',
      'seek_cancelled',
      'seek_unconfirmed'
    ]) {
      armError = reason;
      await expectLater(
        player.iosCiArm(token, 0),
        throwsA(isA<PlatformException>()
            .having((error) => error.code, 'code', 'jri_ci_unavailable')
            .having((error) => error.message, 'message', reason)),
      );
      await expectLater(player.iosCiSnapshot(token), throwsStateError);
    }
    armError = null;
    expect((await player.iosCiArm(token, 0)).event, 'arm');
    await player.iosCiDisarm(token);
  });

  test('rejects invalid arm and a disposed player', () async {
    await expectLater(player.iosCiArm('wrong', 0), throwsStateError);
    await player.iosCiArm(token, 0);
    await player.dispose();
    await expectLater(player.iosCiLifecycle(token), throwsStateError);
  });
}
