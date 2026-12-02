import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:just_audio/just_audio.dart';
import 'package:just_read_it/services/audio_handler.dart';
import 'package:just_read_it/services/text_analysis.dart';
import 'package:just_read_it/services/tts_service.dart';

void main() {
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

    await handler.stop();

    expect(player.seekCalls, hasLength(1));
    expect(player.seekCalls.single.position, Duration.zero);
    expect(player.seekCalls.single.index, 0);
    expect(player.pauseCalls, 1);
    expect(player.stopCalls, 1);
  });
}

class _FakeAudioPlayerController implements AudioPlayerController {
  final seekCalls = <_SeekCall>[];

  var pauseCalls = 0;
  var failSeek = false;
  var stopCalls = 0;
  var playingValue = false;
  var positionValue = Duration.zero;
  var currentIndexValue = 0;
  var speedValue = 1.0;
  var processingStateValue = ProcessingState.ready;

  @override
  Stream<PlaybackEvent> get playbackEventStream =>
      const Stream<PlaybackEvent>.empty();

  @override
  Stream<Duration> get positionStream => const Stream<Duration>.empty();

  @override
  Stream<int?> get currentIndexStream => const Stream<int?>.empty();

  @override
  Stream<bool> get playingStream => const Stream<bool>.empty();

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
    playingValue = true;
    positionValue = const Duration(seconds: 1);
  }

  @override
  Future<void> pause() async {
    pauseCalls += 1;
    playingValue = false;
  }

  @override
  Future<void> stop() async {
    stopCalls += 1;
    processingStateValue = ProcessingState.idle;
  }

  @override
  Future<void> setSpeed(double speed) async {
    speedValue = speed;
  }

  @override
  Future<void> setAudioSource(AudioSource source) async {}

  @override
  Future<void> seek(Duration position, {int? index}) async {
    if (failSeek) throw StateError('Native seek failed');
    seekCalls.add(_SeekCall(position, index));
    positionValue = position;
    if (index != null) {
      currentIndexValue = index;
    }
  }
}

class _SeekCall {
  const _SeekCall(this.position, this.index);

  final Duration position;
  final int? index;
}
