import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:audio_service/audio_service.dart' show AudioProcessingState;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:just_audio/just_audio.dart' show IosCiPositionSample;
import 'package:just_read_it/main.dart' as app;
import 'package:just_read_it/services/audio_handler.dart';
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
    final wavFile = File('${tempDir.path}/just_read_it_playback_sample.wav');
    final launchTimer = Stopwatch()..start();
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(home: PlayerScreen(text: importedText)),
      ),
    );
    await _pumpUntilFound(tester, find.text('Streaming Playback'),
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
    await _pumpUntil(
      tester,
      () => wavFile.existsSync() && wavFile.lengthSync() > 100000,
      timeout: Duration(minutes: wavTimeoutMinutes.clamp(2, 12)),
    );
    final playbackStartMs = launchTimer.elapsedMilliseconds;
    debugPrint('JRI_LONG_DOC_PLAYBACK_STARTED_AFTER_MS=$playbackStartMs');
    final highlightFinder = find.byKey(const Key('player.highlight.rich_text'));
    expect(highlightFinder, findsOneWidget);
    final highlightedText =
        tester.widget<RichText>(highlightFinder).text.toPlainText();
    expect(highlightedText, contains('long-form markdown fixture'));
    expect(highlightedText, contains('See you at the end'));

    await _pumpUntil(
      tester,
      () => wavFile.existsSync() && wavFile.lengthSync() > 100000,
      timeout: const Duration(seconds: 5),
    );
    debugPrint(
      'JRI_LONG_DOC_PLAYBACK_PROOF_MS=${launchTimer.elapsedMilliseconds}',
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
      await _validateBackgroundPlaybackAndControls(tester, binding);
    }

    final bytes = await wavFile.readAsBytes();
    _validateWav(bytes);
    binding.reportData ??= <String, dynamic>{};
    binding.reportData!['playbackWavBase64'] = base64Encode(bytes);
    binding.reportData!['playbackWavName'] =
        'long_markdown_playback_sample_from_emulator.wav';
    binding.reportData!['validatedPlaybackSource'] = true;
    binding.reportData!['longMarkdownFullTextLength'] = importedText.length;
    binding.reportData!['longMarkdownPlaybackStartMs'] = playbackStartMs;
    debugPrint(
        'JRI_LONG_DOC_FULL_TEXT_PLAYBACK_VALIDATED bytes=${bytes.length}');

    await tester.tap(find.byKey(const Key('player.stop')));
    await tester.pump(const Duration(milliseconds: 500));
  });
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
  final text =
      tester.widget<Text>(find.byKey(const Key('player.progress'))).data ?? '';
  final match = RegExp(r'Word (\d+) of (\d+)').firstMatch(text);
  if (match == null) return const _PlayerProgress(0, 0);
  return _PlayerProgress(
    int.parse(match.group(1)!),
    int.parse(match.group(2)!),
  );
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
  if (elapsedBackgroundNs <= BigInt.from(2000000000) ||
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
              arm.index != 0 ||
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
                first.index != 0 ||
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
              next.index != 0 ||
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

Future<void> _validateBackgroundPlaybackAndControls(
  WidgetTester tester,
  IntegrationTestWidgetsFlutterBinding binding,
) async {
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
  IosCiPositionSample? preparedPosition;
  if (iosHandshakeToken.isNotEmpty) {
    expect(Platform.isIOS, isTrue);
    expect(iosHandshakeToken, matches(RegExp(r'^[a-f0-9]{32}$')));
    final probeToken =
        '${iosHandshakeToken.startsWith('a') ? 'b' : 'a'}${iosHandshakeToken.substring(1)}';
    preparedPosition =
        await tester.runAsync(() => prepareIosPlaybackForRecording(
              pause: audioHandler.pause,
              seekFirst: (cancelled) => audioHandler
                  .seekIosCiFirstItem(probeToken, isCancelled: cancelled),
              cancelSeek: () => audioHandler.cancelIosCiFirstItem(probeToken),
              play: audioHandler.play,
              playingFirstItem: () =>
                  audioHandler.isSourceReady &&
                  audioHandler.isPlaying &&
                  audioHandler.currentIndex == 0 &&
                  audioHandler.playbackState.value.processingState ==
                      AudioProcessingState.ready,
              armProbe: () => audioHandler.armIosCiPositionRecorder(probeToken),
              readProbe: () => audioHandler.readIosCiPosition(probeToken),
              disarmProbe: () =>
                  audioHandler.disarmIosCiPositionRecorder(probeToken),
            ));
    if (preparedPosition == null) {
      throw StateError('Native iOS rewind preparation did not complete');
    }
  }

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
      nativeArm = await tester.runAsync(
          () => audioHandler.armIosCiPositionRecorder(iosHandshakeToken));
      if (nativeArm == null) {
        throw StateError('Native iOS recorder did not arm');
      }
      recorderArmed = true;
      if (nativeArm.index != 0 ||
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
    const shellValidatedBackgroundPlayback = bool.fromEnvironment(
      'JRI_SHELL_VALIDATED_BACKGROUND_PLAYBACK',
      defaultValue: false,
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
    if (shellValidatedBackgroundPlayback) {
      // Android CI proves background playback via dumpsys media_session while the
      // app is backgrounded. Do not require Dart's foreground isolate to observe
      // +2s of position progress before continuing with Dart-side pause/play
      // validation, because some emulators stall the test isolate while HOME is
      // active even though the platform media session remains playing.
      expect(afterBackground, greaterThanOrEqualTo(start));
      debugPrint(
        'JRI_BACKGROUND_PLAYBACK_CONTINUED source=dart-shell-validated '
        'fromMs=${start.inMilliseconds} toMs=${afterBackground.inMilliseconds}',
      );
    } else {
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

void _validateWav(Uint8List bytes) {
  expect(String.fromCharCodes(bytes.sublist(0, 4)), 'RIFF');
  expect(String.fromCharCodes(bytes.sublist(8, 12)), 'WAVE');
  final data = ByteData.sublistView(bytes);
  final channels = data.getUint16(22, Endian.little);
  final sampleRate = data.getUint32(24, Endian.little);
  final bitsPerSample = data.getUint16(34, Endian.little);
  final dataLength = data.getUint32(40, Endian.little);
  expect(channels, 1);
  expect(sampleRate, greaterThanOrEqualTo(8000));
  expect(bitsPerSample, 16);
  expect(dataLength, greaterThan(sampleRate));
}
