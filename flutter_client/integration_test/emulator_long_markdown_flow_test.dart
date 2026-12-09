import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:audio_service/audio_service.dart' show AudioProcessingState;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:just_audio/just_audio.dart' show IosCiPositionSample;
import 'package:just_read_it/main.dart' as app;
import 'package:just_read_it/services/audio_handler.dart';
import 'package:just_read_it/services/tts_service.dart'
    show wordChunkDurationsProvider;
import 'package:just_read_it/ui/player_screen.dart';
import 'package:path_provider/path_provider.dart';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('long markdown import starts real playback quickly',
      (tester) async {
    final tempDir = await getTemporaryDirectory();
    final longMarkdownFile = File('${tempDir.path}/long_markdown_fixture.md');
    const fixtureRepeats = int.fromEnvironment(
      'JRI_LONG_DOC_FIXTURE_REPEATS',
      defaultValue: 1,
    );
    final fixtureText =
        await rootBundle.loadString('test/fixtures/long_markdown_fixture.md');
    await longMarkdownFile.writeAsString(
      List.filled(fixtureRepeats.clamp(1, 4), fixtureText).join('\n\n'),
      flush: true,
    );

    await app.main();
    await tester.pump(const Duration(seconds: 2));
    await _dismissSystemSettling(tester);

    await _importPath(tester, longMarkdownFile.path,
        contains('Tier 7: Synthetic Reading Stress Layer'));
    final importedText = _editorText(tester);
    expect(importedText, contains('long-form markdown fixture verifies'));
    expect(importedText, contains('See you at the end'));

    expect(find.byKey(const Key('voice.current')), findsOneWidget);
    const expectedVoiceLabel = String.fromEnvironment(
      'JRI_EXPECTED_LONG_DOC_VOICE_LABEL',
      defaultValue: 'Android Default Voice',
    );
    expect(
      tester.widget<Text>(find.byKey(const Key('voice.current'))).data,
      expectedVoiceLabel,
    );
    // Keep the long-document guard focused on import/playback proof. The
    // speed slider has its own widget coverage; dragging it here can be flaky
    // on slow emulators after theme/layout changes because the scrollable
    // editor may settle with another control under the pointer.
    final launchTimer = Stopwatch()..start();
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(home: PlayerScreen(text: importedText)),
      ),
    );
    final container = ProviderScope.containerOf(
      tester.element(find.byType(PlayerScreen)),
    );
    final handler = await container.read(audioHandlerProvider);
    const startupTimeout = Duration(seconds: 60);
    final startupWatch = Stopwatch()..start();
    await _pumpUntil(
        tester,
        () =>
            handler.isSourceReady &&
            handler.isPlaying &&
            handler.currentIndex == 0,
        timeout: startupTimeout);
    final startupRemaining = startupTimeout - startupWatch.elapsed;
    if (startupRemaining <= Duration.zero) {
      throw TimeoutException('Initial playback startup deadline expired');
    }
    final initial = await tester.runAsync(
        () => captureInitialNativePlayback(handler, timeout: startupRemaining));
    if (initial == null) {
      throw StateError('Initial native playback was not observed');
    }
    final playbackStartMs = launchTimer.elapsedMilliseconds;
    debugPrint('JRI_LONG_DOC_PLAYBACK_STARTED_AFTER_MS=$playbackStartMs '
        'source=first-native-playing-observation index=0');
    await _pumpUntilFound(tester, find.byKey(const Key('player.seekbar')),
        timeout: const Duration(seconds: 60));
    await _pumpUntilFound(tester, find.byKey(const Key('player.status')),
        timeout: const Duration(seconds: 10));
    await _pumpUntil(
      tester,
      () {
        final status =
            tester.widget<Text>(find.byKey(const Key('player.status'))).data ??
                '';
        return status.contains('Preparing instant playback') ||
            status.contains('Preparing audio chunk') ||
            status.contains('Starting media player') ||
            status.contains('Playing');
      },
      timeout: const Duration(seconds: 30),
    );
    const wavTimeoutMinutes = int.fromEnvironment(
      'JRI_LONG_DOC_WAV_TIMEOUT_MINUTES',
      defaultValue: 2,
    );
    final played = await _capturePlayedLongQueueWav(
      tester,
      handler,
      timeout: Duration(minutes: wavTimeoutMinutes.clamp(2, 12)),
    );
    if (played.generation != initial.generation) {
      throw StateError('Playback queue changed after initial observation');
    }
    final highlightFinder = find.byKey(const Key('player.highlight.rich_text'));
    expect(highlightFinder, findsOneWidget);
    final highlightedText =
        tester.widget<RichText>(highlightFinder).text.toPlainText();
    expect(highlightedText, contains('long-form markdown fixture'));
    expect(highlightedText, contains('See you at the end'));

    debugPrint(
      'JRI_LONG_DOC_PLAYBACK_PROOF_MS=${launchTimer.elapsedMilliseconds} '
      'index=${played.index} generation=${played.generation}',
    );
    await tester.tap(find.byKey(const Key('player.pause')));
    await _pumpUntilFound(tester, find.text('Play'),
        timeout: const Duration(seconds: 10));
    final pausedProgress = _playerProgress(tester);
    await tester.pump(const Duration(seconds: 2));
    expect(
      _playerProgress(tester).current,
      lessThanOrEqualTo(pausedProgress.current + 2),
    );

    await tester.tap(find.byKey(const Key('player.pause')));
    await _pumpUntilFound(tester, find.text('Pause'),
        timeout: const Duration(seconds: 10));
    final resumedProgress = _playerProgress(tester);
    expect(resumedProgress.total, greaterThan(0));
    debugPrint(
      'JRI_LONG_DOC_MEDIA_CONTROLS_VALIDATED word=${resumedProgress.current} total=${resumedProgress.total}',
    );

    const validateBackgroundMedia = bool.fromEnvironment(
      'JRI_VALIDATE_BACKGROUND_MEDIA',
    );
    if (validateBackgroundMedia) {
      await _validateBackgroundPlaybackAndControls(tester, binding,
          selectedIndex: played.index, generation: played.generation);
    }

    final bytes = played.wav.bytes;
    _validateWav(bytes);
    binding.reportData ??= <String, dynamic>{};
    binding.reportData!['playbackWavBase64'] = base64Encode(bytes);
    binding.reportData!['playbackWavName'] =
        'long_markdown_playback_sample_from_emulator.wav';
    binding.reportData!['validatedPlaybackSource'] = true;
    binding.reportData!['longMarkdownFullTextLength'] = importedText.length;
    binding.reportData!['longMarkdownPlaybackStartMs'] = playbackStartMs;
    binding.reportData!['longMarkdownInitialPlayback'] = {
      'generation': initial.generation,
      'index': 0,
      'positionUs': initial.position.inMicroseconds,
      'observation': 'first-native-playing-observation',
    };
    binding.reportData!['longMarkdownPlaybackProof'] = {
      'generation': played.generation,
      'index': played.index,
      'startUs': played.start.inMicroseconds,
      'endUs': played.end.inMicroseconds,
      'wavBytes': played.wav.bytes.length,
    };
    debugPrint(
        'JRI_LONG_DOC_FULL_TEXT_PLAYBACK_VALIDATED bytes=${bytes.length}');

    await tester.tap(find.byKey(const Key('player.stop')));
    await tester.pump(const Duration(milliseconds: 500));
  });
}

Future<({int generation, Duration position})> captureInitialNativePlayback(
    TtsAudioHandler handler,
    {Duration timeout = const Duration(seconds: 60),
    Future<NativePositionSnapshot?> Function(int generation)?
        readForTesting}) async {
  final generation = handler.queueGeneration;
  final revision = handler.queuePositionRevisionForCi;
  bool current() =>
      handler.isCurrentQueueGeneration(generation) &&
      handler.queuePositionRevisionForCi == revision &&
      handler.currentIndex == 0 &&
      handler.isPlaying;
  if (!current()) throw StateError('Initial playback item is not current');
  final watch = Stopwatch()..start();
  Duration remaining() {
    final value = timeout - watch.elapsed;
    if (value <= Duration.zero) {
      throw TimeoutException('No fresh initial native playing sample', timeout);
    }
    return value;
  }

  Duration position;
  if (Platform.isIOS) {
    const configured = String.fromEnvironment('JRI_IOS_BACKGROUND_TOKEN');
    final token = configured.isEmpty
        ? 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
        : '${configured.startsWith('a') ? 'b' : 'a'}${configured.substring(1)}';
    position = await waitForInitialIosPlayback(
      isCurrent: current,
      timeout: remaining(),
      arm: () => armSelectedIosRecorder(
          handler: handler,
          generation: generation,
          index: 0,
          arm: () => handler.armIosCiPositionRecorder(token),
          disarm: () => handler.disarmIosCiPositionRecorder(token)),
      read: () => handler.readIosCiPosition(token),
      disarm: () => handler.disarmIosCiPositionRecorder(token),
    );
  } else {
    while (true) {
      if (!current()) {
        throw StateError('Initial playback changed during native observation');
      }
      final readTimeout = remaining();
      final sample = await (readForTesting == null
              ? handler.readNativePlaybackSnapshotForCi()
              : readForTesting(generation))
          .timeout(readTimeout);
      remaining();
      if (!current()) {
        throw StateError('Initial playback changed during native observation');
      }
      if (sample != null) {
        if (sample.index != 0 || sample.position.isNegative) {
          throw StateError('Initial native playback sample is invalid');
        }
        if (sample.isPlaying) {
          position = sample.position;
          break;
        }
      }
      final left = remaining();
      await Future<void>.delayed(left < const Duration(milliseconds: 20)
          ? left
          : const Duration(milliseconds: 20));
    }
  }
  remaining();
  if (!current()) {
    throw StateError('Initial playback changed during native observation');
  }
  return (generation: generation, position: position);
}

Future<Duration> waitForInitialIosPlayback({
  required bool Function() isCurrent,
  required Duration timeout,
  required Future<IosCiPositionSample> Function() arm,
  required Future<IosCiPositionSample> Function() read,
  required Future<void> Function() disarm,
}) async {
  final watch = Stopwatch()..start();
  Duration remaining() {
    final left = timeout - watch.elapsed;
    if (left <= Duration.zero) {
      throw TimeoutException('No fresh initial iOS playing sample', timeout);
    }
    return left;
  }

  if (!isCurrent()) throw StateError('Initial iOS playback is not current');
  final request = Stopwatch()..start();
  final pendingArm = arm();
  IosCiPositionSample sample;
  try {
    sample = await pendingArm.timeout(remaining());
  } on TimeoutException {
    unawaited(pendingArm.then((_) => disarm()).catchError((Object _) {}));
    rethrow;
  }
  try {
    IosCiPositionSample? previous;
    while (true) {
      remaining();
      if (!isCurrent()) throw StateError('Initial iOS playback changed');
      if (sample.event != (previous == null ? 'arm' : 'snapshot') ||
          sample.index != 0 ||
          sample.position.isNegative ||
          sample.sequence < 0 ||
          sample.beforeTicks < 0 ||
          sample.afterTicks < sample.beforeTicks ||
          sample.timebaseNumer <= 0 ||
          sample.timebaseDenom <= 0 ||
          !sample.rate.isFinite ||
          sample.rate < 0 ||
          sample.rate > 3 ||
          sample.timeControlStatus < 0 ||
          sample.timeControlStatus > 2 ||
          (previous != null &&
              (sample.sequence <= previous.sequence ||
                  sample.beforeTicks < previous.afterTicks ||
                  sample.timebaseNumer != previous.timebaseNumer ||
                  sample.timebaseDenom != previous.timebaseDenom))) {
        throw StateError('Invalid or stale initial iOS native sample');
      }
      if (request.elapsed <= TtsAudioHandler.snapshotFreshnessBudget &&
          sample.timeControlStatus == 2 &&
          sample.rate > 0) {
        return sample.position;
      }
      previous = sample;
      final left = remaining();
      await Future<void>.delayed(left < const Duration(milliseconds: 20)
          ? left
          : const Duration(milliseconds: 20));
      if (!isCurrent()) throw StateError('Initial iOS playback changed');
      final readTimeout = remaining();
      request
        ..reset()
        ..start();
      sample = await read().timeout(readTimeout);
    }
  } finally {
    await disarm();
  }
}

class _PlayedLongQueueWav {
  const _PlayedLongQueueWav(
      this.generation, this.index, this.wav, this.start, this.end);
  final int generation;
  final int index;
  final LongPlaybackWav wav;
  final Duration start;
  final Duration end;
}

Future<_PlayedLongQueueWav> _capturePlayedLongQueueWav(
    WidgetTester tester, TtsAudioHandler handler,
    {required Duration timeout}) async {
  final watch = Stopwatch()..start();
  int? generation;
  final skipped = <int>{};
  while (watch.elapsed < timeout) {
    await tester.pump(const Duration(milliseconds: 200));
    if (!handler.isSourceReady) continue;
    if (generation == null) {
      final candidate = handler.queueGeneration;
      if (!handler.isCurrentQueueGeneration(candidate)) continue;
      generation = candidate;
    }
    if (!handler.isCurrentQueueGeneration(generation)) {
      throw StateError('Playback queue changed during long WAV selection');
    }
    final index = handler.currentIndex;
    if (!handler.isPlaying ||
        index == null ||
        index < 1 ||
        skipped.contains(index) ||
        !handler.isWordChunkAvailable(index)) {
      continue;
    }
    final bytes = await tester.runAsync(
        () => handler.readQueueWavForCi(generation: generation!, index: index));
    if (bytes == null) throw StateError('Queue WAV read did not complete');
    if (bytes.length <= 100000) {
      skipped.add(index);
      debugPrint(
          'JRI_LONG_DOC_SKIPPED_SHORT_ITEM index=$index bytes=${bytes.length}');
      continue;
    }
    final wav = validateLongPlaybackWav(bytes);
    if (Platform.isIOS && wav.frameCount < wav.sampleRate * 20) {
      skipped.add(index);
      debugPrint('JRI_LONG_DOC_SKIPPED_SHORT_DURATION index=$index');
      continue;
    }
    if (handler.currentIndex != index ||
        !handler.isCurrentQueueGeneration(generation)) {
      throw StateError('Playback item changed while selecting the WAV');
    }
    final positionRevision = handler.queuePositionRevisionForCi;
    final interval = await tester.runAsync(
        () => _proveCurrentQueuePlayback(handler, generation!, index));
    if (interval == null) {
      throw StateError('Native playback proof did not complete');
    }
    wav.expectPlayedAudio(interval.start, interval.end);
    final reread = await tester.runAsync(
        () => handler.readQueueWavForCi(generation: generation!, index: index));
    if (reread == null ||
        !listEquals(reread, wav.bytes) ||
        !handler.isCurrentQueueGeneration(generation) ||
        handler.queuePositionRevisionForCi != positionRevision ||
        handler.currentIndex != index) {
      throw StateError('Playback WAV or item changed during proof');
    }
    return _PlayedLongQueueWav(
        generation, index, wav, interval.start, interval.end);
  }
  throw TimeoutException('No played long WAV became available', timeout);
}

Future<NativePositionSnapshot> _freshPlayingSnapshot(
    TtsAudioHandler handler, int generation,
    {int? expectedIndex}) async {
  final deadline = Stopwatch()..start();
  while (deadline.elapsed < const Duration(seconds: 3)) {
    final sample = await handler.readNativePlaybackSnapshotForCi();
    if (sample != null) {
      if ((expectedIndex != null && sample.index != expectedIndex) ||
          !sample.isPlaying ||
          !handler.isCurrentQueueGeneration(generation)) {
        throw StateError('Native playback item changed during proof');
      }
      return sample;
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  throw StateError('No fresh native playback snapshot');
}

Duration nativeQueuePosition(
    NativePositionSnapshot snapshot, List<Duration> durations) {
  if (snapshot.index < 0 ||
      snapshot.index >= durations.length ||
      snapshot.position.isNegative ||
      !snapshot.isPlaying) {
    throw StateError('Invalid native queue position');
  }
  var result = snapshot.position;
  for (var i = 0; i <= snapshot.index; i++) {
    if (durations[i] <= Duration.zero) {
      throw StateError('Missing measured queue duration');
    }
    if (i < snapshot.index) result += durations[i];
  }
  if (snapshot.position > durations[snapshot.index]) {
    throw StateError('Native position exceeds its measured item duration');
  }
  return result;
}

({Duration start, Duration end}) validateIosSelectedPlayback(
    IosCiPositionSample first, IosCiPositionSample second, int index) {
  if (first.event != 'arm' ||
      second.event != 'snapshot' ||
      first.index != index ||
      second.index != index ||
      first.position.isNegative ||
      first.sequence < 0 ||
      first.beforeTicks < 0 ||
      first.timeControlStatus != 2 ||
      second.timeControlStatus != 2 ||
      !first.rate.isFinite ||
      !second.rate.isFinite ||
      first.rate <= 0 ||
      second.rate <= 0 ||
      first.rate > 3 ||
      second.rate > 3 ||
      first.timebaseNumer <= 0 ||
      first.timebaseDenom <= 0 ||
      second.timebaseNumer != first.timebaseNumer ||
      second.timebaseDenom != first.timebaseDenom ||
      first.afterTicks < first.beforeTicks ||
      second.beforeTicks < first.afterTicks ||
      second.afterTicks < second.beforeTicks ||
      second.sequence <= first.sequence ||
      second.position <= first.position + const Duration(milliseconds: 600)) {
    throw StateError(
        'Native iOS playback did not advance in the selected item');
  }
  return (start: first.position, end: second.position);
}

Future<({Duration start, Duration end})> _proveCurrentQueuePlayback(
    TtsAudioHandler handler, int generation, int index) async {
  if (!handler.isCurrentQueueGeneration(generation) ||
      handler.currentIndex != index ||
      !handler.isPlaying) {
    throw StateError('Playback item is not current');
  }
  if (Platform.isIOS) {
    const configured = String.fromEnvironment('JRI_IOS_BACKGROUND_TOKEN');
    final token = configured.isEmpty
        ? 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
        : '${configured.startsWith('a') ? 'b' : 'a'}${configured.substring(1)}';
    final first = await handler.armIosCiPositionRecorder(token);
    try {
      await Future<void>.delayed(const Duration(milliseconds: 1400));
      final second = await handler.readIosCiPosition(token);
      final interval = validateIosSelectedPlayback(first, second, index);
      if (!handler.isCurrentQueueGeneration(generation) ||
          handler.currentIndex != index) {
        throw StateError('Playback queue changed during native proof');
      }
      return interval;
    } finally {
      await handler.disarmIosCiPositionRecorder(token);
    }
  }
  final first =
      await _freshPlayingSnapshot(handler, generation, expectedIndex: index);
  await Future<void>.delayed(const Duration(milliseconds: 1400));
  final second =
      await _freshPlayingSnapshot(handler, generation, expectedIndex: index);
  if (second.position <= first.position + const Duration(milliseconds: 600) ||
      handler.currentIndex != index ||
      !handler.isCurrentQueueGeneration(generation)) {
    throw StateError('Native playback did not advance in the selected item');
  }
  return (start: first.position, end: second.position);
}

Future<void> _dismissSystemSettling(WidgetTester tester) async {
  await tester.runAsync(() => Future<void>.delayed(const Duration(seconds: 2)));
  await tester.pump(const Duration(milliseconds: 500));
}

Future<void> _importPath(
  WidgetTester tester,
  String path,
  Matcher expectedText,
) async {
  await _openImportDialog(tester);
  await tester.enterText(find.byKey(const Key('import.path')), path);
  await tester.pump(const Duration(milliseconds: 300));
  await tester.testTextInput.receiveAction(TextInputAction.done);
  await tester.pump(const Duration(milliseconds: 300));
  if (find.byKey(const Key('import.path')).evaluate().isNotEmpty) {
    await tester.tap(find.byKey(const Key('import.confirm')),
        warnIfMissed: false);
  }
  await _pumpUntil(
    tester,
    () => _editorText(tester).contains(_expectedNeedle(expectedText)),
    timeout: const Duration(seconds: 30),
  );
}

Future<void> _openImportDialog(WidgetTester tester) async {
  final importPath = find.byKey(const Key('import.path'));
  final importButton = find.byKey(const Key('document.import'));
  for (var attempt = 0; attempt < 4; attempt++) {
    await tester.ensureVisible(importButton);
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(importButton, warnIfMissed: false);
    await tester.pump(const Duration(seconds: 1));
    if (importPath.evaluate().isNotEmpty) return;
  }
  await _pumpUntilFound(tester, importPath,
      timeout: const Duration(seconds: 15));
}

String _editorText(WidgetTester tester) {
  final field = tester.widget<TextField>(find.byKey(const Key('editor.text')));
  return field.controller!.text;
}

_PlayerProgress _playerProgress(WidgetTester tester) {
  final seekbar = find.byKey(const Key('player.seekbar'));
  if (seekbar.evaluate().isEmpty) return const _PlayerProgress(0, 0);
  final slider = tester.widget<Slider>(seekbar);
  return _PlayerProgress(slider.value.round() + 1, slider.max.round() + 1);
}

class _PlayerProgress {
  const _PlayerProgress(this.current, this.total);

  final int current;
  final int total;
}

class IosBackgroundLifecycleObserver with WidgetsBindingObserver {
  IosBackgroundLifecycleObserver(
    this.readPosition, {
    required this.backgroundRequested,
    required this.foregroundRequested,
    required this.onBackground,
    int? Function()? readIndex,
  }) : readIndex = readIndex ?? (() => null);

  final Duration Function() readPosition;
  final bool Function() backgroundRequested;
  final bool Function() foregroundRequested;
  final void Function() onBackground;
  // Positions are within the current queue item, so the item index is kept.
  final int? Function() readIndex;
  Duration? backgroundPosition;
  Duration? foregroundPosition;
  int? backgroundIndex;
  int? foregroundIndex;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused &&
        backgroundPosition == null &&
        backgroundRequested()) {
      backgroundPosition = readPosition();
      backgroundIndex = readIndex();
      onBackground();
    }
    if (state == AppLifecycleState.resumed &&
        backgroundPosition != null &&
        foregroundPosition == null &&
        foregroundRequested()) {
      foregroundPosition = readPosition();
      foregroundIndex = readIndex();
    }
  }
}

Map<String, int> iosResumePositions({
  required Duration stillPaused,
  required Duration resumed,
  required Duration resumedProgress,
}) =>
    {
      'stillPausedMs': stillPaused.inMilliseconds,
      'resumedMs': resumed.inMilliseconds,
      'resumedProgressMs': resumedProgress.inMilliseconds,
    };

Map<String, Object?> iosNativeSampleJson(IosCiPositionSample sample) => {
      'event': sample.event,
      'sequence': sample.sequence,
      'positionUs': sample.position.inMicroseconds,
      'index': sample.index,
      'beforeTicks': sample.beforeTicks,
      'afterTicks': sample.afterTicks,
      'callbackTicks': sample.callbackTicks,
      'timebaseNumer': sample.timebaseNumer,
      'timebaseDenom': sample.timebaseDenom,
      'rate': sample.rate,
      'timeControlStatus': sample.timeControlStatus,
    };

Map<String, Object?> validateIosNativeProof({
  required IosCiPositionSample arm,
  required List<IosCiPositionSample> lifecycle,
  required IosCiPositionSample paused,
  required IosCiPositionSample stillPaused,
  required IosCiPositionSample resumed,
  required IosCiPositionSample resumedProgress,
}) {
  if (lifecycle.length != 3) throw StateError('Incomplete native lifecycle');
  final all = [
    arm,
    ...lifecycle,
    paused,
    stillPaused,
    resumed,
    resumedProgress
  ];
  const events = [
    'arm',
    'background',
    'foreground',
    'active',
    'snapshot',
    'snapshot',
    'snapshot',
    'snapshot'
  ];
  for (var i = 0; i < all.length; i++) {
    final s = all[i];
    if (s.event != events[i] ||
        s.sequence < 0 ||
        s.position.isNegative ||
        s.index != arm.index ||
        s.index < 0 ||
        s.beforeTicks < 0 ||
        s.afterTicks < s.beforeTicks ||
        s.timebaseNumer <= 0 ||
        s.timebaseDenom <= 0 ||
        s.timebaseNumer != arm.timebaseNumer ||
        s.timebaseDenom != arm.timebaseDenom ||
        !s.rate.isFinite ||
        s.rate < 0 ||
        s.rate > 3 ||
        s.timeControlStatus < 0 ||
        s.timeControlStatus > 2) {
      throw StateError('Invalid native sample $i');
    }
    if (i > 0 &&
        (s.sequence <= all[i - 1].sequence ||
            s.beforeTicks < all[i - 1].afterTicks)) {
      throw StateError('Stale native sample $i');
    }
    if (i >= 1 &&
        i <= 3 &&
        (s.callbackTicks == null ||
            s.callbackTicks! > s.beforeTicks ||
            s.callbackTicks! < all[i - 1].afterTicks)) {
      throw StateError('Invalid lifecycle callback $i');
    }
  }
  bool playing(IosCiPositionSample s) => s.timeControlStatus == 2 && s.rate > 0;
  bool stopped(IosCiPositionSample s) =>
      s.timeControlStatus == 0 && s.rate == 0;
  if (![arm, ...lifecycle, resumed, resumedProgress].every(playing) ||
      !stopped(paused) ||
      !stopped(stillPaused)) {
    throw StateError('Native player state does not prove playback and pause');
  }
  BigInt nanos(int ticks) =>
      BigInt.from(ticks) *
      BigInt.from(arm.timebaseNumer) ~/
      BigInt.from(arm.timebaseDenom);
  final background = lifecycle[0];
  final foreground = lifecycle[1];
  final foregroundDelayNs =
      nanos(foreground.afterTicks - foreground.callbackTicks!);
  if (foregroundDelayNs > BigInt.from(250000000)) {
    throw StateError('Native foreground sample is too late');
  }
  final elapsedBackgroundNs =
      nanos(foreground.callbackTicks! - background.afterTicks);
  // At the maximum supported 3x rate, discount all possible foreground time
  // between the native foreground callback and its completed time read.
  final foregroundAllowanceUs =
      ((foregroundDelayNs * BigInt.from(3) + BigInt.from(999)) ~/
              BigInt.from(1000))
          .toInt();
  if (elapsedBackgroundNs < BigInt.from(8000000000) ||
      foreground.position.inMicroseconds - background.position.inMicroseconds <=
          2000000 + foregroundAllowanceUs) {
    throw StateError('Native background progress was not proven');
  }
  final pausedNs = nanos(stillPaused.beforeTicks - paused.afterTicks);
  if (pausedNs < BigInt.from(2000000000) ||
      (stillPaused.position - paused.position).abs() >
          const Duration(milliseconds: 100)) {
    throw StateError('Native pause was not stable');
  }
  if (resumedProgress.position.inMicroseconds -
          resumed.position.inMicroseconds <=
      200000) {
    throw StateError('Native playback did not advance after resume');
  }
  return {
    'arm': iosNativeSampleJson(arm),
    'lifecycle': lifecycle.map(iosNativeSampleJson).toList(),
    'paused': iosNativeSampleJson(paused),
    'stillPaused': iosNativeSampleJson(stillPaused),
    'resumed': iosNativeSampleJson(resumed),
    'resumedProgress': iosNativeSampleJson(resumedProgress),
  };
}

Future<void> acknowledgeIosBackgroundRequest(
  Future<bool> Function() hostRequested,
  bool Function() isForeground,
  Future<void> Function() acknowledge, {
  Duration timeout = const Duration(seconds: 30),
}) async {
  final watch = Stopwatch()..start();
  while (watch.elapsed < timeout) {
    if (isForeground() &&
        await hostRequested().timeout(timeout - watch.elapsed)) {
      await acknowledge().timeout(timeout - watch.elapsed);
      return;
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  throw StateError('Timed out waiting for a foreground background request');
}

Future<void> waitForIosForeground(
  IosBackgroundLifecycleObserver observer,
  Future<bool> Function() hostConfirmed, {
  Duration timeout = const Duration(minutes: 2),
}) async {
  final stopwatch = Stopwatch()..start();
  while (stopwatch.elapsed < timeout) {
    if (observer.foregroundPosition != null &&
        await hostConfirmed().timeout(timeout - stopwatch.elapsed)) {
      return;
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  throw StateError(
      'Timed out waiting for iOS foreground and host confirmation');
}

Future<IosCiPositionSample> readIosNativeState(
  WidgetTester tester,
  TtsAudioHandler audioHandler,
  String token, {
  required bool playing,
}) async {
  final result = await tester.runAsync(() async {
    final watch = Stopwatch()..start();
    while (watch.elapsed < const Duration(seconds: 10)) {
      final sample = await audioHandler
          .readIosCiPosition(token)
          .timeout(const Duration(seconds: 5));
      if (playing
          ? sample.timeControlStatus == 2 && sample.rate > 0
          : sample.timeControlStatus == 0 && sample.rate == 0) {
        return sample;
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    throw StateError('Native iOS player did not reach expected state');
  });
  return result ?? (throw StateError('Native iOS position unavailable'));
}

Future<IosCiPositionSample> prepareIosPlaybackForRecording({
  required Future<void> Function() pause,
  required Future<bool> Function(bool Function()) seekFirst,
  required Future<bool> Function() cancelSeek,
  required Future<void> Function() play,
  required bool Function() playingFirstItem,
  required Future<IosCiPositionSample> Function() armProbe,
  required Future<IosCiPositionSample> Function() readProbe,
  required Future<void> Function() disarmProbe,
  int expectedIndex = 0,
  Duration timeout = const Duration(seconds: 15),
  Future<void> Function(Duration)? delay,
}) async {
  var cancelled = false;
  final wait = delay ?? Future<void>.delayed;
  final watch = Stopwatch()..start();
  Future<T> bounded<T>(Future<T> future) => future.timeout(
        timeout - watch.elapsed,
        onTimeout: () {
          cancelled = true;
          throw TimeoutException('iOS pre-arm rewind timed out');
        },
      );
  try {
    await bounded(pause());
    try {
      if (!await bounded(seekFirst(() => cancelled))) {
        throw StateError('iOS pre-arm rewind was cancelled or invalidated');
      }
    } catch (_) {
      cancelled = true;
      await cancelSeek();
      rethrow;
    }
    await bounded(play());
    while (!playingFirstItem()) {
      if (watch.elapsed >= timeout) {
        throw TimeoutException('iOS playback did not resume after rewind');
      }
      await bounded(wait(const Duration(milliseconds: 100)));
    }
    // AVFoundation can post a time jump while playback starts after the
    // rewind. Re-arm after one; every attempt still needs a jump-free
    // second of playback before it returns.
    for (var attempt = 1;; attempt++) {
      try {
        // Arming itself is not timed out: a late native arm cannot be cancelled.
        // The host watchdog stops the process if the native channel never returns.
        final arm = await armProbe();
        try {
          if (arm.event != 'arm' ||
              arm.index != expectedIndex ||
              arm.position.isNegative ||
              arm.timebaseNumer <= 0 ||
              arm.timebaseDenom <= 0 ||
              arm.afterTicks < arm.beforeTicks ||
              arm.position > const Duration(seconds: 3)) {
            throw StateError(
                'iOS rewind did not reach the first item near its start');
          }
          IosCiPositionSample first;
          do {
            first = await bounded(readProbe());
            if (first.event != 'snapshot' ||
                first.index != expectedIndex ||
                first.position.isNegative ||
                first.position > const Duration(seconds: 3) ||
                first.sequence <= arm.sequence ||
                first.beforeTicks < arm.afterTicks ||
                first.afterTicks < first.beforeTicks ||
                first.timebaseNumer != arm.timebaseNumer ||
                first.timebaseDenom != arm.timebaseDenom ||
                !first.rate.isFinite) {
              throw StateError(
                  'iOS first item advanced before capture preparation');
            }
            if (first.timeControlStatus != 2 || first.rate <= 0) {
              await bounded(wait(const Duration(milliseconds: 100)));
            }
          } while (first.timeControlStatus != 2 || first.rate <= 0);
          await bounded(wait(const Duration(seconds: 1)));
          final next = await bounded(readProbe());
          if (!playingFirstItem() ||
              next.event != 'snapshot' ||
              next.index != expectedIndex ||
              next.afterTicks < next.beforeTicks ||
              !next.rate.isFinite ||
              next.timeControlStatus != 2 ||
              next.rate <= 0 ||
              next.position <= first.position + const Duration(milliseconds: 200) ||
              next.position > const Duration(seconds: 5) ||
              next.sequence <= first.sequence ||
              next.beforeTicks < first.afterTicks ||
              next.timebaseNumer != first.timebaseNumer ||
              next.timebaseDenom != first.timebaseDenom) {
            throw StateError('Native iOS playback did not advance after rewind');
          }
          return next;
        } finally {
          await disarmProbe();
        }
      } on PlatformException catch (error) {
        if (error.message != 'time_jump' || attempt >= 3) rethrow;
        debugPrint('JRI_IOS_PREPARE_TIME_JUMP attempt=$attempt');
      }
    }
  } finally {
    cancelled = true;
  }
}

class AndroidBackgroundObserver extends WidgetsBindingObserver {
  final background = Completer<void>();
  final foreground = Completer<void>();
  var isBackground = false;
  var revision = 0;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused && !background.isCompleted) {
      isBackground = true;
      background.complete();
    } else if (background.isCompleted && state != AppLifecycleState.paused) {
      isBackground = false;
      revision++;
      if (!foreground.isCompleted) foreground.complete();
    }
  }
}

({Duration before, Duration after}) validateAndroidBackgroundProgress({
  required NativePositionSnapshot start,
  required NativePositionSnapshot end,
  required List<Duration> startDurations,
  required List<Duration> endDurations,
  required Duration elapsed,
}) {
  if (elapsed < const Duration(seconds: 8) || end.index < start.index) {
    throw StateError('Insufficient native background interval');
  }
  for (var i = 0; i <= start.index; i++) {
    if (i >= startDurations.length ||
        i >= endDurations.length ||
        startDurations[i] != endDurations[i]) {
      throw StateError('Measured queue durations changed during backgrounding');
    }
  }
  final before = nativeQueuePosition(start, startDurations);
  final after = nativeQueuePosition(end, endDurations);
  if (after < before + const Duration(seconds: 2)) {
    throw StateError(
        'Native background playback advanced less than two seconds');
  }
  return (before: before, after: after);
}

Future<IosCiPositionSample> armSelectedIosRecorder({
  required TtsAudioHandler handler,
  required int generation,
  required int index,
  required Future<IosCiPositionSample> Function() arm,
  required Future<void> Function() disarm,
}) async {
  bool current() =>
      handler.isCurrentQueueGeneration(generation) &&
      handler.currentIndex == index &&
      handler.isPlaying;
  if (!current()) {
    throw StateError('Selected iOS queue item is no longer current');
  }
  var changed = false;
  final indices = handler.currentIndexStream().listen((value) {
    if (value != index) changed = true;
  }, onError: (Object _, StackTrace __) {
    changed = true;
  });
  final playing = handler.playingStream().listen((value) {
    if (!value) changed = true;
  }, onError: (Object _, StackTrace __) {
    changed = true;
  });
  try {
    final sample = await arm();
    if (changed || !current() || sample.index != index) {
      await disarm();
      throw StateError('Selected iOS queue item changed during recorder arm');
    }
    return sample;
  } finally {
    await indices.cancel();
    await playing.cancel();
  }
}

Future<void> _validateBackgroundPlaybackAndControls(
  WidgetTester tester,
  IntegrationTestWidgetsFlutterBinding binding, {
  required int selectedIndex,
  required int generation,
}) async {
  final container = ProviderScope.containerOf(
    tester.element(find.byType(PlayerScreen)),
  );
  final audioHandler = await container.read(audioHandlerProvider);
  await _pumpUntil(
    tester,
    () =>
        audioHandler.isPlaying &&
        audioHandler.position >= const Duration(milliseconds: 500),
    timeout: const Duration(seconds: 20),
  );

  const iosHandshakeToken = String.fromEnvironment('JRI_IOS_BACKGROUND_TOKEN');
  const shellValidatedBackgroundPlayback = bool.fromEnvironment(
    'JRI_SHELL_VALIDATED_BACKGROUND_PLAYBACK',
    defaultValue: false,
  );
  if (shellValidatedBackgroundPlayback) expect(Platform.isAndroid, isTrue);
  IosCiPositionSample? preparedPosition;
  if (iosHandshakeToken.isNotEmpty) {
    expect(Platform.isIOS, isTrue);
    expect(iosHandshakeToken, matches(RegExp(r'^[a-f0-9]{32}$')));
    final probeToken =
        '${iosHandshakeToken.startsWith('a') ? 'b' : 'a'}${iosHandshakeToken.substring(1)}';
    preparedPosition =
        await tester.runAsync(() => prepareIosPlaybackForRecording(
              pause: audioHandler.pause,
              seekFirst: (cancelled) => audioHandler.seekIosCiItem(
                  probeToken, selectedIndex,
                  generation: generation, isCancelled: cancelled),
              cancelSeek: () => audioHandler.cancelIosCiItem(probeToken),
              play: audioHandler.play,
              playingFirstItem: () =>
                  audioHandler.isSourceReady &&
                  audioHandler.isPlaying &&
                  audioHandler.isCurrentQueueGeneration(generation) &&
                  audioHandler.currentIndex == selectedIndex &&
                  audioHandler.playbackState.value.processingState ==
                      AudioProcessingState.ready,
              armProbe: () => audioHandler.armIosCiPositionRecorder(probeToken),
              readProbe: () => audioHandler.readIosCiPosition(probeToken),
              disarmProbe: () =>
                  audioHandler.disarmIosCiPositionRecorder(probeToken),
              expectedIndex: selectedIndex,
            ));
    if (preparedPosition == null) {
      throw StateError('Native iOS rewind preparation did not complete');
    }
  }

  final androidObserver =
      shellValidatedBackgroundPlayback ? AndroidBackgroundObserver() : null;
  if (androidObserver != null) binding.addObserver(androidObserver);
  final start = audioHandler.position;
  debugPrint(
    'JRI_BACKGROUND_VALIDATION_READY positionMs=${start.inMilliseconds}',
  );

  Duration? backgroundPosition;
  Duration? foregroundPosition;
  IosCiPositionSample? nativeArm;
  List<IosCiPositionSample>? nativeLifecycle;
  IosCiPositionSample? nativePaused;
  IosCiPositionSample? nativeStillPaused;
  var recorderArmed = false;
  try {
    if (iosHandshakeToken.isNotEmpty) {
      expect(Platform.isIOS, isTrue);
      expect(iosHandshakeToken, matches(RegExp(r'^[a-f0-9]{32}$')));
      nativeArm = await tester.runAsync(() => armSelectedIosRecorder(
            handler: audioHandler,
            generation: generation,
            index: selectedIndex,
            arm: () => audioHandler.armIosCiPositionRecorder(iosHandshakeToken),
            disarm: () =>
                audioHandler.disarmIosCiPositionRecorder(iosHandshakeToken),
          ));
      if (nativeArm == null) {
        throw StateError('Native iOS recorder did not arm');
      }
      recorderArmed = true;
      if (!audioHandler.isCurrentQueueGeneration(generation) ||
          audioHandler.currentIndex != selectedIndex ||
          !audioHandler.isPlaying ||
          nativeArm.index != selectedIndex ||
          nativeArm.position < preparedPosition!.position ||
          nativeArm.position > const Duration(seconds: 5) ||
          nativeArm.beforeTicks < preparedPosition.afterTicks ||
          nativeArm.timebaseNumer != preparedPosition.timebaseNumer ||
          nativeArm.timebaseDenom != preparedPosition.timebaseDenom ||
          nativeArm.timeControlStatus != 2 ||
          nativeArm.rate <= 0) {
        throw StateError(
            'Native iOS playback changed after rewind preparation');
      }
      final documents = await getApplicationDocumentsDirectory();
      final ready =
          File('${documents.path}/jri-background-$iosHandshakeToken.ready');
      final resumed =
          File('${documents.path}/jri-background-$iosHandshakeToken.resumed');
      final backgroundRequest = File(
          '${documents.path}/jri-background-$iosHandshakeToken.background-request');
      final backgroundArmed = File(
          '${documents.path}/jri-background-$iosHandshakeToken.background-armed');
      final backgroundObserved = File(
          '${documents.path}/jri-background-$iosHandshakeToken.background-observed');
      final foregroundRequest = File(
          '${documents.path}/jri-background-$iosHandshakeToken.foreground-request');
      bool matchesToken(File file) =>
          file.existsSync() && file.readAsStringSync() == iosHandshakeToken;
      final observer = IosBackgroundLifecycleObserver(
        () => audioHandler.position,
        readIndex: () => audioHandler.currentIndex,
        backgroundRequested: () =>
            matchesToken(backgroundRequest) && matchesToken(backgroundArmed),
        foregroundRequested: () => matchesToken(foregroundRequest),
        onBackground: () => backgroundObserved
            .writeAsStringSync(iosHandshakeToken, flush: true),
      );
      binding.addObserver(observer);
      try {
        if (!audioHandler.isCurrentQueueGeneration(generation) ||
            audioHandler.currentIndex != selectedIndex ||
            !audioHandler.isPlaying) {
          throw StateError('Selected iOS queue item changed before handshake');
        }
        await ready.writeAsString(iosHandshakeToken, flush: true);
        await tester.runAsync(() => acknowledgeIosBackgroundRequest(
              () async =>
                  await backgroundRequest.exists() &&
                  await backgroundRequest.readAsString() == iosHandshakeToken,
              () =>
                  binding.lifecycleState == AppLifecycleState.resumed &&
                  observer.backgroundPosition == null,
              () async {
                final temporary = File('${backgroundArmed.path}.tmp');
                await temporary.writeAsString(iosHandshakeToken, flush: true);
                await temporary.rename(backgroundArmed.path);
              },
            ));
        await tester.runAsync(() => waitForIosForeground(
              observer,
              () async =>
                  await resumed.exists() &&
                  await resumed.readAsString() == iosHandshakeToken,
            ));
        backgroundPosition = observer.backgroundPosition;
        foregroundPosition = observer.foregroundPosition;
        expect(backgroundPosition, isNotNull,
            reason: 'iOS must report a real paused lifecycle state');
        expect(foregroundPosition, isNotNull,
            reason: 'iOS must resume after backgrounding');
        nativeLifecycle = await tester.runAsync(() => audioHandler
            .readIosCiLifecycle(iosHandshakeToken)
            .timeout(const Duration(seconds: 10)));
        if (nativeLifecycle == null) {
          throw StateError('Native lifecycle unavailable');
        }
        // Print both clocks before asserting, so a failure shows which one
        // stopped: the Dart position or the native player time.
        debugPrint('JRI_IOS_BACKGROUND_POSITIONS '
            'dart=${observer.backgroundIndex}:${backgroundPosition?.inMilliseconds}'
            '->${observer.foregroundIndex}:${foregroundPosition?.inMilliseconds} '
            'native=${nativeLifecycle.map((s) => '${s.event}@${s.index}:${s.position.inMilliseconds}').join(',')}');
        final backgroundIndex = observer.backgroundIndex;
        final foregroundIndex = observer.foregroundIndex;
        expect(backgroundIndex, isNotNull);
        expect(foregroundIndex, isNotNull);
        // Reaching a later queue item is progress even though its position
        // restarts from zero.
        expect(
            foregroundIndex! > backgroundIndex! ||
                (foregroundIndex == backgroundIndex &&
                    foregroundPosition! >
                        backgroundPosition! + const Duration(seconds: 2)),
            isTrue,
            reason: 'Playback must advance between background and foreground: '
                'item $backgroundIndex at $backgroundPosition, then item '
                '$foregroundIndex at $foregroundPosition');
      } finally {
        binding.removeObserver(observer);
      }
    } else if (androidObserver != null) {
      await tester.runAsync(() async {
        await androidObserver.background.future
            .timeout(const Duration(seconds: 40));
        final revision = androidObserver.revision;
        final positionRevision = audioHandler.queuePositionRevisionForCi;
        void requireBackground() {
          if (!androidObserver.isBackground ||
              androidObserver.revision != revision ||
              !audioHandler.isCurrentQueueGeneration(generation) ||
              audioHandler.queuePositionRevisionForCi != positionRevision) {
            throw StateError(
                'Background lifecycle or playback identity changed');
          }
        }

        requireBackground();
        final first = await _freshPlayingSnapshot(audioHandler, generation);
        requireBackground();
        final firstDurations =
            List<Duration>.of(container.read(wordChunkDurationsProvider));
        final clock = Stopwatch()..start();
        await Future<void>.delayed(const Duration(seconds: 8));
        requireBackground();
        final second = await _freshPlayingSnapshot(audioHandler, generation);
        requireBackground();
        final progress = validateAndroidBackgroundProgress(
          start: first,
          end: second,
          startDurations: firstDurations,
          endDurations:
              List<Duration>.of(container.read(wordChunkDurationsProvider)),
          elapsed: clock.elapsed,
        );
        debugPrint('JRI_ANDROID_BACKGROUND_PROOF_VALIDATED '
            'generation=$generation fromIndex=${first.index} '
            'fromUs=${progress.before.inMicroseconds} toIndex=${second.index} '
            'toUs=${progress.after.inMicroseconds} elapsedUs=${clock.elapsedMicroseconds}');
        await androidObserver.foreground.future
            .timeout(const Duration(seconds: 40));
      });
    } else {
      const backgroundHoldSeconds = int.fromEnvironment(
        'JRI_BACKGROUND_MEDIA_HOLD_SECONDS',
        defaultValue: 8,
      );
      await tester.runAsync(
        () => Future<void>.delayed(
          Duration(seconds: backgroundHoldSeconds.clamp(8, 240)),
        ),
      );
    }
    const externalBackgroundControls = bool.fromEnvironment(
      'JRI_BACKGROUND_MEDIA_EXTERNAL_CONTROLS',
      defaultValue: true,
    );
    if (iosHandshakeToken.isNotEmpty) {
      expect(externalBackgroundControls, isFalse);
      expect(shellValidatedBackgroundPlayback, isFalse);
    }
    await tester.pump(const Duration(milliseconds: 500));
    final afterBackground = audioHandler.position;
    if (externalBackgroundControls) {
      // The shell harness validates platform media-session state and drives
      // media controls while this test is backgrounded, then writes the required
      // validation markers into the shared flutter-run.log. Avoid asserting here
      // because the harness intentionally pauses/resumes playback during the
      // hold window.
      return;
    }

    expect(audioHandler.isPlaying, isTrue);
    if (!shellValidatedBackgroundPlayback) {
      expect(
        afterBackground,
        greaterThan(start + const Duration(seconds: 2)),
      );
      debugPrint(
        'JRI_BACKGROUND_PLAYBACK_CONTINUED '
        'fromMs=${start.inMilliseconds} toMs=${afterBackground.inMilliseconds}',
      );
    }

    debugPrint(iosHandshakeToken.isNotEmpty
        ? 'JRI_IOS_DIRECT_PAUSE_READY'
        : 'JRI_BACKGROUND_REMOTE_PAUSE_READY');
    await audioHandler.pause();
    await _pumpUntil(
      tester,
      () => !audioHandler.isPlaying,
      timeout: const Duration(seconds: 30),
    );
    final paused = audioHandler.position;
    if (iosHandshakeToken.isNotEmpty) {
      nativePaused = await readIosNativeState(
          tester, audioHandler, iosHandshakeToken,
          playing: false);
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(seconds: 2)),
    );
    await tester.pump(const Duration(milliseconds: 500));
    final stillPaused = audioHandler.position;
    if (iosHandshakeToken.isNotEmpty) {
      nativeStillPaused = await readIosNativeState(
          tester, audioHandler, iosHandshakeToken,
          playing: false);
    }
    expect(stillPaused, lessThanOrEqualTo(paused + const Duration(seconds: 1)));
    debugPrint(iosHandshakeToken.isNotEmpty
        ? 'JRI_IOS_DIRECT_PAUSE_VALIDATED positionMs=${paused.inMilliseconds}'
        : 'JRI_BACKGROUND_REMOTE_PAUSE_VALIDATED positionMs=${paused.inMilliseconds}');

    debugPrint(iosHandshakeToken.isNotEmpty
        ? 'JRI_IOS_DIRECT_PLAY_READY'
        : 'JRI_BACKGROUND_REMOTE_PLAY_READY');
    await audioHandler.play();
    await _pumpUntil(
      tester,
      () => audioHandler.isPlaying,
      timeout: const Duration(seconds: 30),
    );
    final resumed = audioHandler.position;
    if (iosHandshakeToken.isNotEmpty) {
      final nativeResumed = await readIosNativeState(
          tester, audioHandler, iosHandshakeToken,
          playing: true);
      await tester
          .runAsync(() => Future<void>.delayed(const Duration(seconds: 1)));
      final nativeResumedProgress = await readIosNativeState(
          tester, audioHandler, iosHandshakeToken,
          playing: true);
      final nativeProof = validateIosNativeProof(
        arm: nativeArm!,
        lifecycle: nativeLifecycle!,
        paused: nativePaused!,
        stillPaused: nativeStillPaused!,
        resumed: nativeResumed,
        resumedProgress: nativeResumedProgress,
      );
      await _pumpUntil(
        tester,
        () =>
            audioHandler.isPlaying &&
            audioHandler.position >
                stillPaused + const Duration(milliseconds: 500),
        timeout: const Duration(seconds: 30),
      );
      // Pausing asks the native player to publish its current position rather
      // than relying only on just_audio's extrapolated playing position.
      await audioHandler.pause();
      await _pumpUntil(tester, () => !audioHandler.isPlaying,
          timeout: const Duration(seconds: 30));
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 500)));
      await tester.pump(const Duration(milliseconds: 500));
      final resumedProgress = audioHandler.position;
      expect(resumedProgress,
          greaterThan(stillPaused + const Duration(milliseconds: 200)));
      await audioHandler.play();
      await _pumpUntil(tester, () => audioHandler.isPlaying,
          timeout: const Duration(seconds: 30));
      binding.reportData ??= <String, dynamic>{};
      binding.reportData!['iosBackgroundValidation'] = {
        'token': iosHandshakeToken,
        'startMs': start.inMilliseconds,
        'afterBackgroundMs': afterBackground.inMilliseconds,
        'backgroundPositionMs': backgroundPosition!.inMilliseconds,
        'foregroundPositionMs': foregroundPosition!.inMilliseconds,
        'pausedMs': paused.inMilliseconds,
        ...iosResumePositions(
          stillPaused: stillPaused,
          resumed: resumed,
          resumedProgress: resumedProgress,
        ),
        'nativeProof': nativeProof,
        'lifecyclePausedAndResumed': true,
        'pauseAndResumeValidated': true,
      };
    }
    debugPrint(iosHandshakeToken.isNotEmpty
        ? 'JRI_IOS_DIRECT_PLAY_VALIDATED pausedMs=${paused.inMilliseconds} resumedMs=${resumed.inMilliseconds}'
        : 'JRI_BACKGROUND_REMOTE_PLAY_VALIDATED pausedMs=${paused.inMilliseconds} resumedMs=${resumed.inMilliseconds}');
  } finally {
    if (androidObserver != null) binding.removeObserver(androidObserver);
    if (recorderArmed) {
      await tester.runAsync(() => audioHandler
          .disarmIosCiPositionRecorder(iosHandshakeToken)
          .timeout(const Duration(seconds: 10)));
    }
  }
}

String _expectedNeedle(Matcher matcher) {
  final description = StringDescription();
  matcher.describe(description);
  final text = description.toString();
  final match = RegExp(r"contains '([^']+)'").firstMatch(text);
  return match?.group(1) ?? '';
}

Future<void> _pumpUntilFound(
  WidgetTester tester,
  Finder finder, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  await _pumpUntil(tester, () => finder.evaluate().isNotEmpty,
      timeout: timeout);
}

Future<void> _pumpUntil(
  WidgetTester tester,
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    await tester.pump(const Duration(milliseconds: 200));
    if (condition()) return;
  }
  fail('Timed out waiting for emulator UI condition');
}

class LongPlaybackWav {
  const LongPlaybackWav(
      this.bytes, this.sampleRate, this.dataOffset, this.frameCount);

  final Uint8List bytes;
  final int sampleRate;
  final int dataOffset;
  final int frameCount;

  void expectPlayedAudio(Duration from, Duration to) {
    if (from.isNegative || to <= from) {
      throw const FormatException('Invalid native playback interval');
    }
    final first = from.inMicroseconds * sampleRate ~/ 1000000;
    final end = to.inMicroseconds * sampleRate ~/ 1000000;
    if (first < 0 || end > frameCount || first >= end) {
      throw const FormatException('Native playback interval is outside WAV');
    }
    final pcm = ByteData.sublistView(bytes);
    final windowFrames = sampleRate ~/ 5;
    var peak = 0;
    var voicedWindows = 0;
    for (var start = first; start < end; start += windowFrames) {
      var windowPeak = 0;
      final windowEnd = (start + windowFrames).clamp(0, end);
      for (var i = start; i < windowEnd; i++) {
        final sample = pcm.getInt16(dataOffset + i * 2, Endian.little).abs();
        if (sample > windowPeak) windowPeak = sample;
      }
      if (windowPeak > peak) peak = windowPeak;
      if (windowPeak >= 500) voicedWindows++;
    }
    if (peak < 1000 || voicedWindows < 3) {
      throw const FormatException('Native playback interval lacks voiced PCM');
    }
  }
}

LongPlaybackWav validateLongPlaybackWav(Uint8List input) {
  final bytes = Uint8List.fromList(input).asUnmodifiableView();
  Never invalid(String message) => throw FormatException(message);
  if (bytes.length <= 100000 || bytes.length < 12) {
    invalid('Playback WAV must exceed 100000 bytes');
  }
  final data = ByteData.sublistView(bytes);
  String id(int offset) =>
      String.fromCharCodes(bytes.sublist(offset, offset + 4));
  if (id(0) != 'RIFF' ||
      id(8) != 'WAVE' ||
      data.getUint32(4, Endian.little) + 8 != bytes.length) {
    invalid('Invalid or incomplete RIFF/WAVE');
  }
  int? formatStart;
  int? formatLength;
  int? audioStart;
  int? audioLength;
  var offset = 12;
  while (offset < bytes.length) {
    if (bytes.length - offset < 8) invalid('Truncated WAV chunk header');
    final name = id(offset);
    final size = data.getUint32(offset + 4, Endian.little);
    final start = offset + 8;
    final next = start + size + (size & 1);
    if (next > bytes.length) invalid('Truncated WAV chunk or padding');
    if (name == 'fmt ') {
      if (formatStart != null) invalid('Duplicate WAV format');
      formatStart = start;
      formatLength = size;
    } else if (name == 'data') {
      if (audioStart != null) invalid('Duplicate WAV audio');
      audioStart = start;
      audioLength = size;
    }
    offset = next;
  }
  if (formatStart == null ||
      formatLength! < 16 ||
      audioStart == null ||
      audioLength == null) {
    invalid('Missing WAV format or audio');
  }
  final format = data.getUint16(formatStart, Endian.little);
  final channels = data.getUint16(formatStart + 2, Endian.little);
  final rate = data.getUint32(formatStart + 4, Endian.little);
  final byteRate = data.getUint32(formatStart + 8, Endian.little);
  final align = data.getUint16(formatStart + 12, Endian.little);
  final bits = data.getUint16(formatStart + 14, Endian.little);
  if (format != 1 ||
      channels != 1 ||
      rate < 8000 ||
      bits != 16 ||
      align != 2 ||
      byteRate != rate * align ||
      audioLength % align != 0) {
    invalid('Unsupported or malformed playback PCM');
  }
  final frames = audioLength ~/ align;
  if (frames < rate) invalid('Playback WAV is shorter than one second');
  var peak = 0;
  var voicedWindows = 0;
  final windowFrames = rate ~/ 5;
  for (var start = 0; start < frames; start += windowFrames) {
    var windowPeak = 0;
    final end = (start + windowFrames).clamp(0, frames);
    for (var i = start; i < end; i++) {
      final sample = data.getInt16(audioStart + i * align, Endian.little).abs();
      if (sample > windowPeak) windowPeak = sample;
    }
    if (windowPeak > peak) peak = windowPeak;
    if (windowPeak >= 500) voicedWindows++;
  }
  if (peak < 1000 || voicedWindows < 3) {
    invalid('Playback WAV lacks voiced audio');
  }
  return LongPlaybackWav(bytes, rate, audioStart, frames);
}

void _validateWav(Uint8List bytes) {
  validateLongPlaybackWav(bytes);
}
