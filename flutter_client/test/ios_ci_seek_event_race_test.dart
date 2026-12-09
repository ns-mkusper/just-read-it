import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:just_read_it/services/audio_handler.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('confirmed CI rewind survives its own native playback event', () async {
    final player = _Player();
    addTearDown(player.events.close);
    final handler = TtsAudioHandler(player: player);
    final result =
        handler.seekIosCiFirstItem('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa');
    await Future<void>.delayed(Duration.zero);
    player.events
        .add(PlaybackEvent(processingState: ProcessingState.buffering));
    player.seekCompletion.complete();
    expect(await result, isTrue);
  });
}

class _Player implements AudioPlayerController, IosCiPositionProvider {
  final events = StreamController<PlaybackEvent>.broadcast(sync: true);
  final seekCompletion = Completer<void>();
  @override
  Stream<PlaybackEvent> get playbackEventStream => events.stream;
  @override
  Stream<Duration> get positionStream => const Stream.empty();
  @override
  Stream<int?> get currentIndexStream => const Stream.empty();
  @override
  Stream<bool> get playingStream => const Stream.empty();
  @override
  Duration get position => Duration.zero;
  @override
  Duration get bufferedPosition => Duration.zero;
  @override
  int? get currentIndex => 0;
  @override
  bool get playing => false;
  @override
  double get speed => 1;
  @override
  ProcessingState get processingState => ProcessingState.ready;
  @override
  Future<void> iosCiSeekFirst(String token) => seekCompletion.future;
  @override
  Future<bool> iosCiCancelSeekFirst(String token) async => false;
  @override
  Future<IosCiPositionSample> iosCiArm(String token, int index) =>
      throw UnimplementedError();
  @override
  Future<IosCiPositionSample> iosCiSnapshot(String token) =>
      throw UnimplementedError();
  @override
  Future<List<IosCiPositionSample>> iosCiLifecycle(String token) =>
      throw UnimplementedError();
  @override
  Future<void> iosCiDisarm(String token) => throw UnimplementedError();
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
