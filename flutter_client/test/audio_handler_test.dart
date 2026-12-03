import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:just_audio/just_audio.dart';
import 'package:just_read_it/services/audio_handler.dart';
import 'package:just_read_it/services/text_analysis.dart';
import 'package:just_read_it/services/tts_service.dart';

void main() {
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
    await blocker;
    await stale;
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

class _FakeAudioPlayerController implements AudioPlayerController {
  final seekCalls = <_SeekCall>[];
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
    playCalls += 1;
    playSpeeds.add(speedValue);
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
  }
}

class _SeekCall {
  const _SeekCall(this.position, this.index);

  final Duration position;
  final int? index;
}
