import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:just_read_it/services/audio_handler.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('CI queue backpressure releases on item advancement and stop', () async {
    final dir = await Directory.systemTemp.createTemp('jri_queue_bound_');
    addTearDown(() => dir.delete(recursive: true));
    final files = [for (var i = 0; i < 4; i++) File('${dir.path}/$i.wav')];
    for (final file in files) {
      await file.writeAsBytes([1, 2, 3]);
    }
    final player = _Player();
    addTearDown(player.close);
    final handler = TtsAudioHandler(player: player, ciMaxQueuedAhead: 1);
    await handler.playFileQueue(files[0],
        duration: const Duration(seconds: 2), totalDuration: null);
    await handler.appendFileToQueue(files[1]);
    var thirdCompleted = false;
    final third = handler.appendFileToQueue(files[2]).then((_) {
      thirdCompleted = true;
    });
    final fourth = handler.appendFileToQueue(files[3]);
    await Future<void>.delayed(Duration.zero);
    expect(thirdCompleted, isFalse);
    expect(handler.isWordChunkAvailable(2), isFalse);
    player.advanceTo(1);
    await third;
    expect(handler.isWordChunkAvailable(2), isTrue);
    expect(handler.isWordChunkAvailable(3), isFalse,
        reason: 'Concurrent appenders must not exceed the CI bound');
    handler.invalidatePendingSource();
    await fourth.timeout(const Duration(seconds: 1));
    await handler.hardStop();
  });

  test('CI queue wait is cancelled when the source is replaced', () async {
    final dir = await Directory.systemTemp.createTemp('jri_queue_cancel_');
    addTearDown(() => dir.delete(recursive: true));
    final files = [for (var i = 0; i < 4; i++) File('${dir.path}/$i.wav')];
    for (final file in files) {
      await file.writeAsBytes([1, 2, 3]);
    }
    final player = _Player();
    addTearDown(player.close);
    final handler = TtsAudioHandler(player: player, ciMaxQueuedAhead: 1);
    await handler.playFileQueue(files[0],
        duration: const Duration(seconds: 2), totalDuration: null);
    await handler.appendFileToQueue(files[1]);
    final blocked = handler.appendFileToQueue(files[2]);
    await Future<void>.delayed(Duration.zero);
    await handler.playFileQueue(files[3],
        duration: const Duration(seconds: 2), totalDuration: null);
    await blocked.timeout(const Duration(seconds: 1));
    expect(handler.isWordChunkAvailable(1), isFalse);
    await handler.hardStop();
  });

  test('reads the exact queued file and rejects stale or invalid indices',
      () async {
    final dir = await Directory.systemTemp.createTemp('jri_queue_wav_test_');
    addTearDown(() => dir.delete(recursive: true));
    final first = File('${dir.path}/first.wav');
    final second = File('${dir.path}/second.wav');
    await first.writeAsBytes([1, 2, 3]);
    await second.writeAsBytes([4, 5, 6]);
    final handler = TtsAudioHandler(player: _Player());
    await handler.playFileQueue(first,
        duration: const Duration(seconds: 2), totalDuration: null);
    final generation = handler.queueGeneration;
    await handler.appendFileToQueue(second);
    final result =
        await handler.readQueueWavForCi(generation: generation, index: 1);
    expect(result, [4, 5, 6]);
    expect(() => result[0] = 0, throwsUnsupportedError);
    await expectLater(
        handler.readQueueWavForCi(generation: generation, index: -1),
        throwsStateError);
    await expectLater(
        handler.readQueueWavForCi(generation: generation, index: 2),
        throwsStateError);
    handler.invalidatePendingSource();
    await expectLater(
        handler.readQueueWavForCi(generation: generation, index: 1),
        throwsStateError);
    await handler.hardStop();
  });

  test('rejects an actual source replacement during the file read', () async {
    final dir = await Directory.systemTemp.createTemp('jri_queue_replace_');
    addTearDown(() => dir.delete(recursive: true));
    final first = File('${dir.path}/first.wav');
    final replacement = File('${dir.path}/replacement.wav');
    await first.writeAsBytes([1, 2, 3]);
    await replacement.writeAsBytes([7, 8, 9]);
    final handler = TtsAudioHandler(player: _Player());
    await handler.playFileQueue(first,
        duration: const Duration(seconds: 2), totalDuration: null);
    final generation = handler.queueGeneration;
    final pendingBytes = Completer<Uint8List>();
    final pending = handler.readQueueWavForCi(
        generation: generation,
        index: 0,
        readForTesting: (_) => pendingBytes.future);
    final failure = expectLater(pending, throwsStateError);
    await handler.playFileQueue(replacement,
        duration: const Duration(seconds: 2), totalDuration: null);
    pendingBytes.complete(Uint8List.fromList([1, 2, 3]));
    await failure;
    expect(
        await handler.readQueueWavForCi(
            generation: handler.queueGeneration, index: 0),
        [7, 8, 9]);
    await handler.hardStop();
  });

  test('rejects a queue replaced while a file read is in flight', () async {
    final dir = await Directory.systemTemp.createTemp('jri_queue_wav_race_');
    addTearDown(() => dir.delete(recursive: true));
    final first = File('${dir.path}/first.wav');
    await first.writeAsBytes([1, 2, 3]);
    final handler = TtsAudioHandler(player: _Player());
    await handler.playFileQueue(first,
        duration: const Duration(seconds: 2), totalDuration: null);
    final generation = handler.queueGeneration;
    final pendingBytes = Completer<Uint8List>();
    final pending = handler.readQueueWavForCi(
        generation: generation,
        index: 0,
        readForTesting: (_) => pendingBytes.future);
    final failure = expectLater(pending, throwsStateError);
    handler.invalidatePendingSource();
    pendingBytes.complete(Uint8List.fromList([1, 2, 3]));
    await failure;
    await handler.hardStop();
  });
}

class _Player implements AudioPlayerController {
  var _playing = false;
  int _index = 0;
  final _indices = StreamController<int?>.broadcast(sync: true);
  void advanceTo(int index) {
    _index = index;
    _indices.add(index);
  }

  Future<void> close() => _indices.close();
  @override
  Stream<PlaybackEvent> get playbackEventStream => const Stream.empty();
  @override
  Stream<Duration> get positionStream => const Stream.empty();
  @override
  Stream<int?> get currentIndexStream => _indices.stream;
  @override
  Stream<bool> get playingStream => const Stream.empty();
  @override
  Duration get position => const Duration(seconds: 1);
  @override
  Duration get bufferedPosition => Duration.zero;
  @override
  int? get currentIndex => _index;
  @override
  bool get playing => _playing;
  @override
  double get speed => 1;
  @override
  ProcessingState get processingState => ProcessingState.ready;
  @override
  Future<void> play() async => _playing = true;
  @override
  Future<void> pause() async => _playing = false;
  @override
  Future<void> stop() async => _playing = false;
  @override
  Future<void> setSpeed(double speed) async {}
  @override
  Future<void> setAudioSource(AudioSource source) async {}
  @override
  Future<void> seek(Duration position, {int? index}) async {}
}
