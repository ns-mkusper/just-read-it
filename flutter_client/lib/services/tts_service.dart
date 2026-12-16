import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'package:just_read_it/api.dart' as bridge;

import '../services/model_repository.dart';
import '../services/text_analysis.dart';
import 'android_tts_timing.dart';
import 'audio_handler.dart';
import 'bridge_service.dart';
import 'markdown_document.dart';
import 'markdown_reading_preference.dart';
import 'tts_preferences_repository.dart';
import 'wav_silence.dart';

final ttsConfigProvider = StateNotifierProvider<TtsConfigNotifier, TtsConfig>((
  ref,
) {
  final repository = ref.watch(ttsPreferencesRepositoryProvider);
  final notifier = TtsConfigNotifier(repository);
  unawaited(notifier.loadPreferences());
  return notifier;
});

final currentWordIndexProvider = StateProvider<int>((ref) => 0);

/// Formatted document snapshot for the active playback session, if any.
final markdownSessionProvider = StateProvider<MarkdownDocument?>((ref) => null);
final currentMarkdownHighlightsProvider =
    StateProvider<List<TextRange>>((ref) => const []);

/// Document-global, half-open UTF-16 range reported by the synthesis source.
final currentSourceHighlightProvider = StateProvider<TextRange?>((ref) => null);

/// When true, a null source range means that no word should be highlighted.
final sourceHighlightManagedProvider = StateProvider<bool>((ref) => false);
final sourceTimingChunksProvider =
    StateProvider<List<SourceTimingChunk>>((ref) => const []);
final wordBoundariesProvider = StateProvider<List<TextWordBoundary>>(
  (ref) => const [],
);
final wordCuesProvider = StateProvider<List<WordCue>>((ref) => const []);
final wordTimingApproximateProvider = StateProvider<bool>((ref) => false);
final wordChunkOffsetsProvider = StateProvider<List<int>>((ref) => const []);
final wordChunkDurationsProvider = StateProvider<List<Duration>>(
  (ref) => const [],
);
final wordChunkWordCountsProvider = StateProvider<List<int>>((ref) => const []);
final wordTimelineFallbackDurationProvider =
    StateProvider<Duration>((ref) => Duration.zero);
final ttsStatusProvider = StateProvider<String>((ref) => 'Idle');
final ttsStopSignalProvider = StateProvider<int>((ref) => 0);
final ttsCancelSeekSignalProvider = StateProvider<int>((ref) => 0);
final playbackDesiredProvider = StateProvider<bool>((ref) => true);

class TtsConfig {
  const TtsConfig({required this.voice, this.rate = 1.0, this.pitch = 1.0});

  final VoiceSelection voice;
  final double rate;
  final double pitch;
  TtsConfig copyWith({VoiceSelection? voice, double? rate, double? pitch}) {
    return TtsConfig(
      voice: voice ?? this.voice,
      rate: rate ?? this.rate,
      pitch: pitch ?? this.pitch,
    );
  }
}

class TtsConfigNotifier extends StateNotifier<TtsConfig> {
  TtsConfigNotifier(this._preferencesRepository)
      : super(
          TtsConfig(
            voice: () {
              final preset = voiceModelPresets.firstWhere(
                (p) => p.id == defaultVoiceId,
              );
              return VoiceSelection(
                id: preset.id,
                displayName: preset.label,
                backend: preset.backend,
                androidEngine: preset.androidEngine,
              );
            }(),
          ),
        );

  final TtsPreferencesRepository _preferencesRepository;
  Map<String, VoicePlaybackPreference> _preferences = const {};
  var _hasLocalChanges = false;
  Future<void> _pendingPreferenceSave = Future<void>.value();

  Future<void> loadPreferences() async {
    final loaded = await _preferencesRepository.loadPreferences();
    if (!mounted) return;
    _preferences = _hasLocalChanges ? {...loaded, ..._preferences} : loaded;
    if (_hasLocalChanges) return;
    state = _configForVoice(state.voice);
  }

  void selectVoice(VoiceSelection selection) {
    state = _configForVoice(selection);
  }

  void hydrateVoice(VoiceSelection selection) {
    selectVoice(selection);
  }

  void updateRate(double value) {
    _hasLocalChanges = true;
    final clamped = value.clamp(0.5, 3.0).toDouble();
    state = state.copyWith(rate: clamped);
    _saveCurrentVoicePreference();
  }

  void updatePitch(double value) {
    _hasLocalChanges = true;
    final clamped = value.clamp(0.7, 1.4).toDouble();
    state = state.copyWith(pitch: clamped);
    _saveCurrentVoicePreference();
  }

  TtsConfig _configForVoice(VoiceSelection selection) {
    final preference =
        _preferences[selection.id] ?? const VoicePlaybackPreference();
    return TtsConfig(
      voice: selection,
      rate: preference.rate,
      pitch: preference.pitch,
    );
  }

  void _saveCurrentVoicePreference() {
    final preference = VoicePlaybackPreference(
      rate: state.rate,
      pitch: state.pitch,
    );
    _preferences = {..._preferences, state.voice.id: preference};
    final snapshot = Map<String, VoicePlaybackPreference>.from(_preferences);
    _pendingPreferenceSave = _pendingPreferenceSave.then(
      (_) => _preferencesRepository.savePreferences(snapshot),
    );
    unawaited(_pendingPreferenceSave);
  }
}

final ttsServiceProvider = Provider<SpeechService>((ref) {
  return TtsService(ref);
});

abstract class SpeechService {
  Future<void> speak(String rawText);
  Future<void> seekToWord(int wordIndex);
}

class _HighlightTraceCause {
  _HighlightTraceCause(this.event, this.previous, this.next);
  final SourcePositionEvent? event;
  final TextRange? previous;
  final TextRange? next;
  bool ambiguous = false;
  int matchingDeliveries = 0;
}

class TtsService with WidgetsBindingObserver implements SpeechService {
  TtsService(
    this._ref, {
    @visibleForTesting this.markdownSynthesisForTesting,
    @visibleForTesting this.markdownCacheForTesting,
    @visibleForTesting this.platformSystemSupportedForTesting = false,
    @visibleForTesting this.rustStreamForTesting,
  }) {
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    _sourceFramesForeground =
        lifecycle == null || lifecycle == AppLifecycleState.resumed;
    WidgetsBinding.instance.addObserver(this);
    _ref.onDispose(() {
      _disposed = true;
      _cancelPendingSeek();
      _positionSub?.cancel();
      _sourcePositionSub?.cancel();
      _disposeSourceFrameSampling();
      WidgetsBinding.instance.removeObserver(this);
      _highlightTraceHandler?.highlightTraceLifecycle
          .removeListener(_onHighlightTraceChanged);
      _highlightTraceSubscription?.close();
      _userStopSub?.cancel();
      _playbackIntentSub?.cancel();
    });
    _ref.listen<int>(ttsStopSignalProvider, (previous, next) {
      if (previous != next) {
        _cancelPendingSeek();
        if (_sourcePositionSub != null) {
          _sourcePositionSub?.cancel();
          _sourcePositionSub = null;
          _disposeSourceFrameSampling();
          if (!_disposed) _setCurrentSourceHighlight(null);
        }
      }
    });
    _ref.listen<int>(ttsCancelSeekSignalProvider, (previous, next) {
      if (previous != next) _cancelPendingSeek();
    });
    _ref.listen<String>(ttsStatusProvider, (previous, next) {
      if (_disposed || (next != 'Playing' && next != 'Paused')) return;
      if (_markdownQueueFailureMessage != null) {
        _ref.read(ttsStatusProvider.notifier).state =
            _markdownQueueFailureMessage!;
      } else if (_markdownPiperUntimed) {
        _ref.read(ttsStatusProvider.notifier).state =
            'No word seek/highlight ($next)';
      }
    });
    unawaited(_ref.read(audioHandlerProvider).then((handler) {
      if (!_disposed) {
        _audioHandler = handler;
        _forwardSourceOnsets(_ref.read(sourceTimingChunksProvider));
        _playbackIntentSub = handler.playbackIntentChanges.listen((desired) {
          if (!_disposed && _ref.read(playbackDesiredProvider) != desired) {
            _ref.read(playbackDesiredProvider.notifier).state = desired;
          }
        });
        _userStopSub = handler.userStopRequests.listen((_) {
          _cancelPendingSeek();
          if (!_disposed) {
            _ref.read(playbackDesiredProvider.notifier).state = false;
          }
        });
      }
    }).catchError((Object err) {
      debugPrint('Stop listener setup failed: $err');
    }));
    _ref.listen<List<SourceTimingChunk>>(
        sourceTimingChunksProvider, (_, next) => _forwardSourceOnsets(next));
    _ref.listen<bool>(playbackDesiredProvider, (previous, next) {
      final handler = _audioHandler;
      if (handler != null) {
        handler.setPlaybackDesired(next);
      } else {
        unawaited(_ref.read(audioHandlerProvider).then((handler) {
          if (!_disposed && _ref.read(playbackDesiredProvider) == next) {
            _audioHandler = handler;
            handler.setPlaybackDesired(next);
          }
        }).catchError((Object err) {
          debugPrint('Playback intent update failed: $err');
        }));
      }
    });
  }

  final Ref _ref;
  bool _disposed = false;

  /// The native player reports reaching these onsets, so word changes do not
  /// wait for the next position read.
  void _forwardSourceOnsets(List<SourceTimingChunk> chunks) {
    final handler = _audioHandler;
    if (_disposed || handler == null || !handler.usesNativeHighlightSnapshots) {
      return;
    }
    handler.updateSourceOnsets([
      for (final chunk in chunks)
        [for (final timing in chunk.timings) timing.start],
    ]);
  }

  TtsAudioHandler? _audioHandler;
  StreamSubscription<Duration>? _positionSub;
  StreamSubscription<SourcePositionEvent>? _sourcePositionSub;
  StreamController<bool>? _sourceFrameTicks;
  Ticker? _sourceFrameTicker;
  StreamSubscription<bool>? _sourceFramePlayingSub;
  StreamSubscription<dynamic>? _sourceFrameStateSub;
  TtsAudioHandler? _sourceFrameHandler;
  bool? _sourceFrameNativePlaying;
  bool _sourceFramesForeground = true;
  TtsAudioHandler? _highlightTraceHandler;
  ProviderSubscription<TextRange?>? _highlightTraceSubscription;
  int? _highlightTraceObservedSession;
  _HighlightTraceCause? _highlightTraceCause;
  StreamSubscription<void>? _userStopSub;
  StreamSubscription<bool>? _playbackIntentSub;
  Completer<void>? _pendingSeekCancellation;
  @visibleForTesting
  final Future<Uint8List> Function(
          String text, VoiceSelection voice, bridge.EngineBackend? backend)?
      markdownSynthesisForTesting;
  @visibleForTesting
  final Future<Directory> Function()? markdownCacheForTesting;
  @visibleForTesting
  final bool platformSystemSupportedForTesting;
  @visibleForTesting
  final Stream<bridge.AudioChunk> Function(String, bridge.EngineRequest)?
      rustStreamForTesting;

  Future<void> _androidSynthesisTail = Future<void>.value();
  Future<void> _platformSynthesisTail = Future<void>.value();
  bool _markdownPiperUntimed = false;
  String? _markdownQueueFailureMessage;
  // Speech bounds inside each Markdown chunk's WAV. A null [end] means no
  // pause follows the speech: the chunk's audio end is not silence, so the
  // held word must survive until the next chunk's first onset.
  List<({Duration start, Duration? end})?> _markdownSpeechWindows = const [];
  static const _androidTimingChannel =
      MethodChannel('just_read_it/android_tts_timing');

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final foreground = state == AppLifecycleState.resumed;
    if (_sourceFramesForeground == foreground) return;
    _sourceFramesForeground = foreground;
    if (foreground) _sourceFrameNativePlaying = null;
    _syncSourceFrameTicker();
    if (foreground) _sourceFrameTicks?.add(true);
  }

  void _syncSourceFrameTicker() {
    final ticker = _sourceFrameTicker;
    if (ticker == null) return;
    final shouldTick = !_disposed &&
        _sourceFramesForeground &&
        (_sourceFrameHandler?.canPollSourceOnFrame ?? false) &&
        _sourceFrameNativePlaying != false;
    if (shouldTick && !ticker.isActive) {
      ticker.start();
    } else if (!shouldTick && ticker.isActive) {
      ticker.stop();
    }
  }

  void _disposeSourceFrameSampling() {
    _sourceFrameTicker?.dispose();
    _sourceFrameTicker = null;
    unawaited(_sourceFramePlayingSub?.cancel());
    _sourceFramePlayingSub = null;
    unawaited(_sourceFrameStateSub?.cancel());
    _sourceFrameStateSub = null;
    unawaited(_sourceFrameTicks?.close());
    _sourceFrameTicks = null;
    _sourceFrameHandler = null;
    _sourceFrameNativePlaying = null;
  }

  void _onHighlightTraceChanged() {
    final handler = _highlightTraceHandler;
    if (_disposed || handler == null) return;
    if (handler.highlightTraceEnabled) {
      _ensureHighlightTraceObserver(handler);
    } else {
      _highlightTraceSubscription?.close();
      _highlightTraceSubscription = null;
      _highlightTraceObservedSession = null;
    }
  }

  void _ensureHighlightTraceObserver(TtsAudioHandler handler) {
    final session = handler.highlightTraceSession;
    if (session == null) return;
    if (_highlightTraceSubscription != null) {
      if (_highlightTraceObservedSession != session) {
        _highlightTraceObservedSession = session;
        handler.recordHighlightTrace(stage: 'observer_attached');
      }
      return;
    }
    _highlightTraceObservedSession = session;
    _highlightTraceSubscription = _ref.listen<TextRange?>(
      currentSourceHighlightProvider,
      (previous, current) {
        final cause = _highlightTraceCause;
        final matches = cause != null &&
            cause.previous == previous &&
            cause.next == current;
        if (cause != null) {
          if (matches) {
            cause.matchingDeliveries++;
          } else {
            cause.ambiguous = true;
          }
        }
        handler.recordHighlightTrace(
          stage: 'provider_delivery',
          eventId: matches ? cause.event?.traceId : null,
          session: matches ? cause.event?.traceSession : null,
          reason: matches ? 'candidate' : 'unattributed',
          previousStart: previous?.start,
          previousEnd: previous?.end,
          rangeStart: current?.start,
          rangeEnd: current?.end,
        );
      },
    );
    handler.recordHighlightTrace(stage: 'observer_attached');
  }

  void _setCurrentSourceHighlight(TextRange? range,
      {SourcePositionEvent? sourceEvent}) {
    final handler = _highlightTraceHandler;
    if (handler != null) _ensureHighlightTraceObserver(handler);
    final highlight = _ref.read(currentSourceHighlightProvider.notifier);
    final previous = highlight.state;
    final changed = previous != range;
    if (changed) {
      final document = _ref.read(markdownSessionProvider);
      _ref.read(currentMarkdownHighlightsProvider.notifier).state =
          document == null || range == null
              ? const []
              : List.unmodifiable(document
                  .displayRangesForSpeech(MarkdownRange(range.start, range.end))
                  .map((part) => TextRange(start: part.start, end: part.end)));
    }
    if (handler != null && handler.highlightTraceEnabled) {
      handler.recordHighlightTrace(
        stage: 'highlight_update',
        eventId: sourceEvent?.traceId,
        session: sourceEvent?.traceSession,
        reason: sourceEvent == null
            ? 'non_source'
            : (sourceEvent.traceId == null ? 'untraced_event' : 'source'),
        previousStart: previous?.start,
        previousEnd: previous?.end,
        rangeStart: range?.start,
        rangeEnd: range?.end,
        changed: changed,
      );
    }
    if (changed) {
      final previousCause = _highlightTraceCause;
      if (previousCause != null) previousCause.ambiguous = true;
      final cause = handler != null && handler.highlightTraceEnabled
          ? _HighlightTraceCause(sourceEvent, previous, range)
          : null;
      _highlightTraceCause = cause;
      var completed = false;
      try {
        highlight.state = range;
        completed = true;
      } finally {
        _highlightTraceCause = previousCause;
        if (handler != null && cause != null) {
          handler.recordHighlightTrace(
            stage: 'highlight_set_complete',
            eventId: sourceEvent?.traceId,
            session: sourceEvent?.traceSession,
            reason:
                completed && !cause.ambiguous && cause.matchingDeliveries == 1
                    ? 'confirmed'
                    : 'ambiguous',
          );
        }
      }
    }
  }

  void _cancelPendingSeek() {
    final cancellation = _pendingSeekCancellation;
    if (cancellation != null && !cancellation.isCompleted) {
      cancellation.complete();
    }
    _pendingSeekCancellation = null;
  }

  @override
  Future<void> seekToWord(int wordIndex) async {
    _cancelPendingSeek();
    final cancellation = Completer<void>();
    _pendingSeekCancellation = cancellation;
    try {
      if (_ref.read(sourceHighlightManagedProvider)) {
        await _seekToSourceWord(wordIndex, cancellation);
        return;
      }
      var cues = _ref.read(wordCuesProvider);
      var target = seekTargetForWord(wordIndex, cues);
      if (target == null) {
        throw StateError('Audio is still preparing.');
      }
      final boundaries = _ref.read(wordBoundariesProvider);
      final clampedWordIndex = boundaries.isEmpty
          ? wordIndex.clamp(0, cues.length - 1).toInt()
          : wordIndex.clamp(0, boundaries.length - 1).toInt();
      final audioHandler = await _ref.read(audioHandlerProvider);
      if (cancellation.isCompleted) return;
      final chunkIndex = target.chunkIndex;
      if (chunkIndex != null &&
          !audioHandler.isWordChunkAvailable(chunkIndex)) {
        _ref.read(ttsStatusProvider.notifier).state =
            'Buffering selected word...';
        if (!await audioHandler.waitForWordChunk(
            chunkIndex, cancellation.future)) {
          return;
        }
        if (cancellation.isCompleted) return;
        cues = _ref.read(wordCuesProvider);
        target = seekTargetForWord(clampedWordIndex, cues);
        if (target == null || target.chunkIndex != chunkIndex) {
          throw StateError('The selected word is no longer available.');
        }
      }
      final sought = await audioHandler.seekToWordTarget(
        target.position,
        chunkIndex: target.chunkIndex,
        isCancelled: () => cancellation.isCompleted,
      );
      if (sought && !cancellation.isCompleted) {
        _ref.read(currentWordIndexProvider.notifier).state = clampedWordIndex;
      }
    } finally {
      if (identical(_pendingSeekCancellation, cancellation)) {
        _pendingSeekCancellation = null;
        if (_ref.read(ttsStatusProvider) == 'Buffering selected word...') {
          final handler = await _ref.read(audioHandlerProvider);
          _ref.read(ttsStatusProvider.notifier).state =
              _markdownQueueFailureMessage ??
                  (handler.isPlaying ? 'Playing' : 'Paused');
        }
      }
    }
  }

  Future<void> _seekToSourceWord(
      int wordIndex, Completer<void> cancellation) async {
    final words = _ref.read(wordBoundariesProvider);
    final chunks = _ref.read(sourceTimingChunksProvider);
    if (words.isEmpty || chunks.isEmpty) {
      throw StateError('Audio is still preparing.');
    }
    final word = words[wordIndex.clamp(0, words.length - 1).toInt()];
    final chunkIndex = chunks.indexWhere((chunk) =>
        word.start >= chunk.textStart &&
        word.end <= chunk.textStart + chunk.textLength);
    if (chunkIndex < 0) {
      throw StateError('Precise timing unavailable for the selected word.');
    }
    final handler = await _ref.read(audioHandlerProvider);
    if (cancellation.isCompleted) return;
    if (!handler.isWordChunkAvailable(chunkIndex)) {
      _ref.read(ttsStatusProvider.notifier).state =
          'Buffering selected word...';
      if (!await handler.waitForWordChunk(chunkIndex, cancellation.future)) {
        return;
      }
      if (cancellation.isCompleted) return;
    }
    final currentChunks = _ref.read(sourceTimingChunksProvider);
    if (chunkIndex >= currentChunks.length) {
      throw StateError('The selected word is no longer available.');
    }
    final chunk = currentChunks[chunkIndex];
    final timing = sourceTimingForWord(chunk, word);
    if (timing == null) {
      throw StateError('Precise timing unavailable for the selected word.');
    }
    final seekPosition = handler.sourceSeekPosition(timing.start, timing.end);
    final sought = await handler.seekToWordTarget(seekPosition,
        chunkIndex: chunkIndex, isCancelled: () => cancellation.isCompleted);
    if (!sought || cancellation.isCompleted) return;
    final range = TextRange(
        start: chunk.textStart + timing.textStart,
        end: chunk.textStart + timing.textEnd);
    final anchor = firstWordForSourceRange(range, words);
    if (anchor != null) {
      _ref.read(currentWordIndexProvider.notifier).state = anchor;
    }
    if (!handler.usesNativeHighlightSnapshots) {
      _setCurrentSourceHighlight(timing.hasReliableEnd ? range : null);
    }
  }

  @override
  Future<void> speak(String rawText) async {
    final text = rawText;
    if (text.trim().isEmpty) {
      return;
    }
    _cancelPendingSeek();
    _positionSub?.cancel();
    _sourcePositionSub?.cancel();
    _disposeSourceFrameSampling();
    _setCurrentSourceHighlight(null);
    _ref.read(markdownSessionProvider.notifier).state = null;
    _ref.read(currentMarkdownHighlightsProvider.notifier).state = const [];
    _markdownSpeechWindows = const [];
    _markdownPiperUntimed = false;
    _markdownQueueFailureMessage = null;
    final requestedBackend = _ref.read(ttsConfigProvider).voice.backend;
    _ref.read(sourceHighlightManagedProvider.notifier).state =
        requestedBackend == TtsEngineBackend.fliteClassic ||
            (requestedBackend == TtsEngineBackend.androidSystem &&
                Platform.isAndroid);
    _ref.read(sourceTimingChunksProvider.notifier).state = const [];
    _audioHandler?.invalidatePendingSource();
    final stopSignal = ++_ref.read(ttsStopSignalProvider.notifier).state;
    _ref.read(wordTimingApproximateProvider.notifier).state = false;
    _ref.read(ttsStatusProvider.notifier).state = 'Preparing audio...';
    final initialHandler = await _ref.read(audioHandlerProvider);
    if (_ref.read(ttsStopSignalProvider) != stopSignal) return;
    _audioHandler = initialHandler;
    initialHandler.invalidatePendingSource();

    final repo = _ref.read(modelRepositoryProvider);
    final config = _ref.read(ttsConfigProvider);
    final notifier = _ref.read(ttsConfigProvider.notifier);

    var voice = await repo.ensureSelectionReady(config.voice);
    if (_ref.read(ttsStopSignalProvider) != stopSignal) return;
    notifier.hydrateVoice(voice);
    final playbackConfig = _ref.read(ttsConfigProvider);
    _ref.read(sourceHighlightManagedProvider.notifier).state = voice.backend ==
            TtsEngineBackend.fliteClassic ||
        (voice.backend == TtsEngineBackend.androidSystem && Platform.isAndroid);

    await _ref.read(markdownReadingModeProvider.notifier).ready;
    if (_ref.read(ttsStopSignalProvider) != stopSignal) return;
    if (_ref.read(markdownReadingModeProvider) ==
        MarkdownReadingMode.formatted) {
      final document = MarkdownDocument.parse(text);
      if (!markdownIsLiteralEquivalent(document)) {
        if (voice.backend == TtsEngineBackend.piper &&
            markdownIsPlainProse(document)) {
          await _speakWithRustEngine(text, voice, playbackConfig, stopSignal,
              terminalPause: markdownIsPlainSingleParagraph(document)
                  ? document.blocks.single.pauseAfter
                  : Duration.zero);
          return;
        }
        _ref.read(sourceHighlightManagedProvider.notifier).state = true;
        _ref.read(markdownSessionProvider.notifier).state = document;
        await _speakMarkdown(document, voice, playbackConfig, stopSignal);
        return;
      }
    }

    switch (voice.backend) {
      case TtsEngineBackend.androidSystem:
        if (Platform.isAndroid) {
          await _speakWithAndroidTimedTts(
              text, voice, playbackConfig, stopSignal);
        } else {
          await _speakWithPlatformTts(text, voice, playbackConfig, stopSignal);
        }
      case TtsEngineBackend.fliteClassic:
        await _speakWithChunkedRustFlite(
          text,
          voice,
          playbackConfig,
          stopSignal,
        );
      case TtsEngineBackend.piper:
        await _speakWithRustEngine(text, voice, playbackConfig, stopSignal);
    }
  }

  Future<void> _speakMarkdown(
    MarkdownDocument document,
    VoiceSelection voice,
    TtsConfig config,
    int stopSignal,
  ) async {
    int? queueGeneration;
    TtsAudioHandler? queueHandler;
    bool isCurrent() =>
        !_disposed &&
        _ref.read(ttsStopSignalProvider) == stopSignal &&
        (queueGeneration == null ||
            (queueHandler?.isCurrentQueueGeneration(queueGeneration) ?? false));
    final segments = buildMarkdownAudioSegments(document);
    if (segments.isEmpty) {
      _ref.read(ttsStatusProvider.notifier).state = 'No readable text.';
      return;
    }
    final isPlatformSystem =
        voice.backend == TtsEngineBackend.androidSystem && !Platform.isAndroid;
    if (isPlatformSystem &&
        !Platform.isIOS &&
        !Platform.isMacOS &&
        !platformSystemSupportedForTesting) {
      throw UnsupportedError(
          'System TTS file synthesis is not available here.');
    }
    if (voice.backend != TtsEngineBackend.androidSystem &&
        markdownSynthesisForTesting == null) {
      await initializeTtsBridge();
      if (!isCurrent()) return;
    }
    final cache = markdownCacheForTesting != null
        ? await markdownCacheForTesting!()
        : Platform.isMacOS && isPlatformSystem
            ? await getApplicationDocumentsDirectory()
            : await getTemporaryDirectory();
    if (!isCurrent()) return;
    final handler = await _ref.read(audioHandlerProvider);
    if (!isCurrent()) return;
    _attachSourceTextTimeline(
        document.speech, segments.map((s) => s.text).toList());
    _markdownSpeechWindows = List.filled(segments.length, null);
    _ref.read(ttsStatusProvider.notifier).state =
        'Preparing instant playback...';

    var durationsAvailable = true;
    Future<({File file, Duration? duration})?> prepare(int index) async {
      final segment = segments[index];
      final file = File(
          '${cache.path}/just_read_it_markdown_${DateTime.now().microsecondsSinceEpoch}_$index.wav');
      List<SpokenWordTiming> timings;
      if (segment.text.trim().isEmpty) {
        final header = _wavHeader(
            dataLength: 0,
            sampleRate: _fallbackSampleRate,
            channels: 1,
            bitsPerSample: 16);
        await file.writeAsBytes(header);
        timings = const [];
      } else if (markdownSynthesisForTesting != null) {
        final backend = voice.backend == TtsEngineBackend.androidSystem
            ? null
            : rustBackendForVoice(voice);
        final bytes =
            await markdownSynthesisForTesting!(segment.text, voice, backend);
        await file.writeAsBytes(bytes);
        timings = const [];
      } else if (voice.backend != TtsEngineBackend.androidSystem) {
        final audio = await _synthesizeRustPcm(
            segment.text, rustBackendForVoice(voice), voice);
        await writePcmWav(audio.pcmBytes, audio.sampleRate, file);
        timings = audio.wordTimings;
      } else if (!isPlatformSystem) {
        final audio =
            await _synthesizeAndroidChunk(segment.text, file, voice, config);
        timings = audio.timings;
      } else {
        if (!await _synthesizePlatformMarkdownChunk(
            segment.text, file, voice, config, isCurrent)) {
          return null;
        }
        timings = const [];
      }
      if (!isCurrent()) {
        if (await file.exists()) await file.delete();
        return null;
      }
      final bytes = await file.readAsBytes();
      late final MarkdownPreparedWav prepared;
      try {
        prepared = isPlatformSystem
            ? preparePlatformMarkdownWav(bytes,
                before: segment.pauseBefore, after: segment.pauseAfter)
            : prepareMarkdownWav(bytes, timings,
                before: segment.pauseBefore, after: segment.pauseAfter);
      } catch (_) {
        if (await file.exists()) await file.delete();
        rethrow;
      }
      await file.writeAsBytes(prepared.bytes, flush: true);
      if (!isCurrent()) {
        if (await file.exists()) await file.delete();
        return null;
      }
      final duration = prepared.duration;
      _markdownSpeechWindows[index] = duration == null
          ? null
          : (
              start: prepared.speechStart,
              end: segment.pauseAfter > Duration.zero
                  ? prepared.speechEnd!
                  : null,
            );
      _updateSourceChunk(
          index, segment.text, duration ?? Duration.zero, prepared.timings);
      if (voice.backend == TtsEngineBackend.piper && index == 0) {
        _markdownPiperUntimed = prepared.timings.isEmpty;
      }
      if (duration == null) {
        durationsAvailable = false;
        _ref.read(wordChunkDurationsProvider.notifier).state = const [];
      } else if (durationsAvailable) {
        _ref.read(wordChunkDurationsProvider.notifier).state = [
          ..._ref.read(wordChunkDurationsProvider),
          duration,
        ];
      }
      return (file: file, duration: duration);
    }

    ({File file, Duration? duration})? first;
    try {
      first = await prepare(0);
    } on MarkdownPauseInsertionException {
      if (isCurrent()) {
        _markdownQueueFailureMessage = 'Markdown pause failed (chunk 1).';
        _ref.read(ttsStatusProvider.notifier).state =
            _markdownQueueFailureMessage!;
      }
      rethrow;
    }
    if (first == null || !isCurrent()) return;
    final firstDuration = first.duration;
    handler.setPlaybackDesired(_ref.read(playbackDesiredProvider));
    _listenSourceTimeline(handler, stopSignal);
    queueHandler = handler;
    final playback = handler.playFileQueue(first.file,
        duration: firstDuration ?? Duration.zero,
        totalDuration: segments.length == 1 ? firstDuration : null,
        speed: config.rate);
    queueGeneration = handler.queueGeneration;
    await playback;
    if (!isCurrent()) return;
    _ref.read(ttsStatusProvider.notifier).state = _markdownPiperUntimed
        ? 'No word seek/highlight (${handler.playbackDesired ? 'Playing' : 'Paused'})'
        : 'Playing chunk 1 of ${segments.length}';
    Future<void> append() async {
      for (var i = 1; i < segments.length; i++) {
        if (!isCurrent()) return;
        try {
          final file = await prepare(i);
          if (file == null || !isCurrent()) {
            return;
          }
          await handler.appendFileToQueue(file.file);
        } catch (error) {
          debugPrint('Markdown speech chunk ${i + 1} failed: $error');
          if (isCurrent()) {
            final message = error is MarkdownPauseInsertionException
                ? 'Markdown pause failed (chunk ${i + 1}).'
                : 'Could not prepare audio chunk ${i + 1}.';
            _markdownQueueFailureMessage = message;
            _ref.read(ttsStatusProvider.notifier).state = message;
            handler.failWordChunksFrom(i,
                generation: queueGeneration!, message: message);
          }
          return;
        }
      }
    }

    const disableBackgroundQueue = bool.fromEnvironment(
      'JRI_DISABLE_BACKGROUND_TTS_QUEUE',
    );
    if (!(voice.backend == TtsEngineBackend.androidSystem &&
        disableBackgroundQueue)) {
      unawaited(append());
    }
  }

  Future<bool> _synthesizePlatformMarkdownChunk(String text, File file,
      VoiceSelection voice, TtsConfig config, bool Function() isCurrent) async {
    final previous = _platformSynthesisTail;
    final done = Completer<void>();
    _platformSynthesisTail = done.future;
    try {
      await previous;
      if (!isCurrent()) return false;
      final flutterTts = FlutterTts();
      await flutterTts.awaitSynthCompletion(true);
      await flutterTts.setLanguage(voice.androidVoiceLocale);
      await flutterTts.setVolume(1.0);
      await flutterTts.setSpeechRate(0.5);
      await flutterTts.setPitch(config.pitch.clamp(0.5, 2.0));
      await _configureAndroidVoice(flutterTts, voice);
      if (!isCurrent()) return false;
      // The macOS plugin always resolves names under the documents directory.
      final path = Platform.isMacOS ? file.uri.pathSegments.last : file.path;
      final result = await flutterTts.synthesizeToFile(text, path, true);
      if (!await file.exists() || await file.length() <= 44) {
        throw StateError(
            'System TTS did not create playable audio (result=$result).');
      }
      return true;
    } finally {
      done.complete();
    }
  }

  Future<void> _speakWithAndroidTimedTts(
    String text,
    VoiceSelection voice,
    TtsConfig config,
    int stopSignal,
  ) async {
    final chunks =
        splitFliteText(text, maxChars: _platformStartupChunkMaxChars);
    if (chunks.isEmpty) return;
    final cacheDir = await getTemporaryDirectory();
    final firstFile = File(
      '${cacheDir.path}/just_read_it_android_${DateTime.now().microsecondsSinceEpoch}_0.wav',
    );
    _ref.read(ttsStatusProvider.notifier).state =
        'Preparing instant playback...';
    late final _AndroidSynthesizedChunk first;
    try {
      first =
          await _synthesizeAndroidChunk(chunks.first, firstFile, voice, config);
    } on MissingPluginException {
      throw StateError('Android source timing is unavailable.');
    }
    if (_ref.read(ttsStopSignalProvider) != stopSignal) return;
    final handler = await _ref.read(audioHandlerProvider);
    if (_ref.read(ttsStopSignalProvider) != stopSignal) return;
    _attachSourceTextTimeline(text, chunks);
    _updateSourceChunk(0, chunks.first, first.duration, first.timings);
    _ref.read(wordChunkDurationsProvider.notifier).state = [first.duration];
    handler.setPlaybackDesired(_ref.read(playbackDesiredProvider));
    _listenSourceTimeline(handler, stopSignal);
    await handler.playFileQueue(firstFile,
        duration: first.duration,
        totalDuration: chunks.length == 1 ? first.duration : null,
        speed: config.rate);
    if (_ref.read(ttsStopSignalProvider) != stopSignal) return;
    _ref.read(ttsStatusProvider.notifier).state =
        'Playing chunk 1 of ${chunks.length}';
    const disableBackgroundQueue = bool.fromEnvironment(
      'JRI_DISABLE_BACKGROUND_TTS_QUEUE',
    );
    if (!disableBackgroundQueue) {
      unawaited(_appendAndroidTimedChunks(
        chunks,
        cacheDir,
        voice,
        config,
        stopSignal,
        handler,
      ));
    }
  }

  Future<_AndroidSynthesizedChunk> _synthesizeAndroidChunk(
    String text,
    File file,
    VoiceSelection voice,
    TtsConfig config,
  ) async {
    final previous = _androidSynthesisTail;
    final done = Completer<void>();
    _androidSynthesisTail = done.future;
    try {
      await previous;
      final response =
          await _androidTimingChannel.invokeMapMethod<String, dynamic>(
        'synthesize',
        {
          'text': text,
          'path': file.path,
          'locale': voice.androidVoiceLocale,
          'voiceName': voice.androidVoiceName,
          'pitch': config.pitch.clamp(0.5, 2.0),
        },
      );
      final wav = _parsePcmWav(await file.readAsBytes(), file.path);
      final duration = wav.duration;
      final sampleRate = response?['sampleRate'];
      final rawRanges = response?['ranges'];
      final ranges = <AndroidSpeechRange>[];
      if (rawRanges is List) {
        for (final item in rawRanges) {
          if (item is! Map ||
              item['start'] is! int ||
              item['end'] is! int ||
              item['frame'] is! int) {
            ranges.clear();
            break;
          }
          ranges.add(AndroidSpeechRange(
              item['start'] as int, item['end'] as int, item['frame'] as int));
        }
      }
      final timings = sampleRate is int && sampleRate == wav.sampleRate
          ? androidWordTimings(
              text: text,
              ranges: ranges,
              sampleRate: sampleRate,
              duration: duration)
          : <SpokenWordTiming>[];
      return _AndroidSynthesizedChunk(duration, timings);
    } finally {
      done.complete();
    }
  }

  Future<void> _appendAndroidTimedChunks(
    List<String> chunks,
    Directory cacheDir,
    VoiceSelection voice,
    TtsConfig config,
    int stopSignal,
    TtsAudioHandler handler,
  ) async {
    for (var index = 1; index < chunks.length; index++) {
      if (_ref.read(ttsStopSignalProvider) != stopSignal) return;
      final file = File(
        '${cacheDir.path}/just_read_it_android_${DateTime.now().microsecondsSinceEpoch}_$index.wav',
      );
      try {
        final chunk =
            await _synthesizeAndroidChunk(chunks[index], file, voice, config);
        if (_ref.read(ttsStopSignalProvider) != stopSignal) {
          if (await file.exists()) await file.delete();
          return;
        }
        _ref.read(wordChunkDurationsProvider.notifier).state = [
          ..._ref.read(wordChunkDurationsProvider),
          chunk.duration,
        ];
        _updateSourceChunk(index, chunks[index], chunk.duration, chunk.timings);
        await handler.appendFileToQueue(file);
      } catch (error) {
        debugPrint('Android speech chunk ${index + 1} failed: $error');
        if (_ref.read(ttsStopSignalProvider) == stopSignal) {
          _ref.read(ttsStatusProvider.notifier).state =
              'Could not prepare audio chunk ${index + 1}.';
        }
        return;
      }
    }
  }

  Future<void> _speakWithPlatformTts(
    String text,
    VoiceSelection voice,
    TtsConfig config,
    int stopSignal,
  ) async {
    if (!Platform.isAndroid && !Platform.isIOS && !Platform.isMacOS) {
      throw UnsupportedError(
        'System TTS file synthesis is not available here.',
      );
    }

    final cacheDir = await getTemporaryDirectory();
    final generated = File(
      '${cacheDir.path}/just_read_it_system_tts_${DateTime.now().microsecondsSinceEpoch}.wav',
    );

    final flutterTts = FlutterTts();
    await flutterTts.awaitSynthCompletion(true);
    await flutterTts.setLanguage(voice.androidVoiceLocale);
    await flutterTts.setVolume(1.0);
    await flutterTts.setSpeechRate(0.5);
    await flutterTts.setPitch(config.pitch.clamp(0.5, 2.0));

    if (voice.backend == TtsEngineBackend.androidSystem) {
      await _configureAndroidVoice(flutterTts, voice);
    }

    final maxInputLength = await _platformMaxInputLength(flutterTts);
    if (_ref.read(ttsStopSignalProvider) != stopSignal) return;
    final fullChunks = splitPlatformTtsText(text, maxChars: maxInputLength);
    if (fullChunks.isEmpty) return;

    // Android's file synthesis latency scales with the number of characters in
    // the requested utterance. For long documents, synthesize a tiny first
    // segment and hand it to the native media player immediately instead of
    // making the user wait for a max-sized chunk or the whole document. The
    // remaining full-document timeline is still built from the complete text so
    // visual highlighting proves the imported long document made it to playback.
    final lowLatencyStartup = fullChunks.length > 1;
    final startupChunks = lowLatencyStartup
        ? splitPlatformTtsText(text, maxChars: _platformStartupChunkMaxChars)
        : fullChunks;
    final chunks = lowLatencyStartup && startupChunks.isNotEmpty
        ? <String>[startupChunks.first]
        : fullChunks;
    final advertisedChunkCount = lowLatencyStartup
        ? (text.length / _platformStartupChunkMaxChars).ceil()
        : fullChunks.length;
    final startupTimer = Stopwatch()..start();

    _ref.read(ttsStatusProvider.notifier).state = lowLatencyStartup
        ? 'Preparing instant playback...'
        : 'Preparing audio chunk 1 of ${chunks.length}...';
    final chunkFiles = <File>[];
    try {
      for (var index = 0; index < chunks.length; index++) {
        _ref.read(ttsStatusProvider.notifier).state = lowLatencyStartup
            ? 'Preparing instant playback...'
            : 'Preparing audio chunk ${index + 1} of ${chunks.length}...';
        final chunkFile = index == 0
            ? generated
            : File(
                '${cacheDir.path}/just_read_it_tts_chunk_${DateTime.now().microsecondsSinceEpoch}_$index.wav',
              );
        final result = await flutterTts.synthesizeToFile(
          chunks[index],
          chunkFile.path,
          true,
        );
        if (!await chunkFile.exists()) {
          throw StateError(
            'System TTS did not create ${chunkFile.path} (result=$result).',
          );
        }
        final size = await chunkFile.length();
        if (size <= 44) {
          throw StateError('System TTS produced empty WAV chunk $index.');
        }
        if (_ref.read(ttsStopSignalProvider) != stopSignal) return;
        chunkFiles.add(chunkFile);
        if (lowLatencyStartup && index == 0) {
          await _playInitialPlatformQueueFile(
            generated,
            fullText: text,
            startupChunks: startupChunks,
            firstChunkText: chunks[index],
            config: config,
            status: 'Playing chunk 1 of $advertisedChunkCount',
            stopSignal: stopSignal,
          );
          if (_ref.read(ttsStopSignalProvider) != stopSignal) return;
          debugPrint(
            'JRI_TTS_FIRST_AUDIO_READY_MS=${startupTimer.elapsedMilliseconds} '
            'chars=${chunks[index].length} totalChars=${text.length}',
          );
          const disableBackgroundQueue = bool.fromEnvironment(
            'JRI_DISABLE_BACKGROUND_TTS_QUEUE',
          );
          if (!disableBackgroundQueue) {
            unawaited(
              _synthesizeAndAppendPlatformChunks(
                flutterTts,
                startupChunks.skip(1).toList(),
                cacheDir,
                stopSignal: stopSignal,
                audioHandler: await _ref.read(audioHandlerProvider),
                totalChunks: advertisedChunkCount,
              ),
            );
          }
          return;
        }
      }
      if (chunkFiles.length > 1) {
        await stitchWavFiles(chunkFiles, generated);
      }
    } finally {
      for (final file in chunkFiles) {
        if (file.path != generated.path && await file.exists()) {
          await file.delete();
        }
      }
    }

    await _playSynthesizedPlatformFile(
      generated,
      text: text,
      config: config,
      status: 'Playing',
      stopSignal: stopSignal,
    );
  }

  Future<Duration> _playInitialPlatformQueueFile(
    File generated, {
    required String fullText,
    required List<String> startupChunks,
    required String firstChunkText,
    required TtsConfig config,
    required String status,
    required int stopSignal,
  }) async {
    if (_ref.read(ttsStopSignalProvider) != stopSignal) return Duration.zero;
    _ref.read(ttsStatusProvider.notifier).state = 'Starting media player...';
    final duration = await wavDuration(generated);
    final totalDuration = _estimateFullDuration(
      totalChars: fullText.length,
      firstChunkChars: firstChunkText.length,
      firstDuration: duration,
    );
    final audioHandler = await _ref.read(audioHandlerProvider);
    if (_ref.read(ttsStopSignalProvider) != stopSignal) return Duration.zero;
    audioHandler.setPlaybackDesired(_ref.read(playbackDesiredProvider));
    await audioHandler.playFileQueue(
      generated,
      duration: duration,
      totalDuration: totalDuration,
      speed: config.rate,
    );
    if (_ref.read(ttsStopSignalProvider) != stopSignal) return Duration.zero;
    _ref.read(ttsStatusProvider.notifier).state = status;
    _attachChunkedTextTimeline(
      fullText,
      startupChunks,
      totalDuration,
      audioHandler,
    );
    _ref.read(wordChunkDurationsProvider.notifier).state = [duration];
    _refreshChunkedWordCues();
    return duration;
  }

  Future<void> _playSynthesizedPlatformFile(
    File generated, {
    required String text,
    required TtsConfig config,
    required String status,
    required int stopSignal,
  }) async {
    if (_ref.read(ttsStopSignalProvider) != stopSignal) return;
    _ref.read(ttsStatusProvider.notifier).state = 'Starting media player...';
    final duration = await wavDuration(generated);
    final audioHandler = await _ref.read(audioHandlerProvider);
    if (_ref.read(ttsStopSignalProvider) != stopSignal) return;
    audioHandler.setPlaybackDesired(_ref.read(playbackDesiredProvider));
    await audioHandler.playFile(
      generated,
      duration: duration,
      speed: config.rate,
    );
    if (_ref.read(ttsStopSignalProvider) != stopSignal) return;
    _ref.read(ttsStatusProvider.notifier).state = status;
    _attachTextTimeline(text, duration, audioHandler);
  }

  Future<void> _synthesizeAndAppendPlatformChunks(
    FlutterTts flutterTts,
    List<String> chunks,
    Directory cacheDir, {
    required int stopSignal,
    required TtsAudioHandler audioHandler,
    required int totalChunks,
  }) async {
    for (var index = 0; index < chunks.length; index++) {
      if (_ref.read(ttsStopSignalProvider) != stopSignal) return;
      final chunkNumber = index + 2;
      if (_ref.read(ttsStatusProvider) != 'Stopped' &&
          _ref.read(ttsStatusProvider) != 'Paused') {
        _ref.read(ttsStatusProvider.notifier).state =
            'Preparing audio chunk $chunkNumber of $totalChunks...';
      }
      final chunkFile = File(
        '${cacheDir.path}/just_read_it_tts_queue_${DateTime.now().microsecondsSinceEpoch}_$index.wav',
      );
      await flutterTts.synthesizeToFile(chunks[index], chunkFile.path, true);
      if (_ref.read(ttsStopSignalProvider) != stopSignal) {
        if (await chunkFile.exists()) await chunkFile.delete();
        return;
      }
      if (!await chunkFile.exists() || await chunkFile.length() <= 44) {
        debugPrint('Skipping empty synthesized queue chunk $chunkNumber.');
        continue;
      }
      final chunkDuration = await wavDuration(chunkFile);
      if (_ref.read(ttsStopSignalProvider) != stopSignal) {
        if (await chunkFile.exists()) await chunkFile.delete();
        return;
      }
      final durations = List<Duration>.from(
        _ref.read(wordChunkDurationsProvider),
      )..add(chunkDuration);
      _ref.read(wordChunkDurationsProvider.notifier).state = durations;
      _refreshChunkedWordCues();
      await audioHandler.appendFileToQueue(chunkFile);
      debugPrint(
        'JRI_TTS_BUFFERED_CHUNK=$chunkNumber/$totalChunks '
        'durationMs=${chunkDuration.inMilliseconds}',
      );
      if (_ref.read(ttsStatusProvider) != 'Paused' &&
          _ref.read(ttsStatusProvider) != 'Stopped') {
        _ref.read(ttsStatusProvider.notifier).state =
            'Playing chunk $chunkNumber of $totalChunks';
      }
    }
  }

  Duration _estimateFullDuration({
    required int totalChars,
    required int firstChunkChars,
    required Duration firstDuration,
  }) {
    if (firstChunkChars <= 0 || firstDuration <= Duration.zero) {
      return const Duration(seconds: 1);
    }
    final estimatedMs =
        firstDuration.inMilliseconds * totalChars / firstChunkChars;
    return Duration(milliseconds: estimatedMs.round().clamp(1000, 86400000));
  }

  Future<void> _speakWithChunkedRustFlite(
    String text,
    VoiceSelection voice,
    TtsConfig config,
    int stopSignal,
  ) async {
    await initializeTtsBridge();
    if (_ref.read(ttsStopSignalProvider) != stopSignal) return;
    final chunks =
        splitFliteText(text, maxChars: _platformStartupChunkMaxChars);
    if (chunks.isEmpty) return;

    final startupTimer = Stopwatch()..start();
    _ref.read(ttsStatusProvider.notifier).state =
        'Preparing instant playback...';
    final cacheDir = await getTemporaryDirectory();
    final firstChunk = await _synthesizeRustPcm(
      chunks.first,
      const bridge.EngineBackend.flite(),
      voice,
    );
    if (_ref.read(ttsStopSignalProvider) != stopSignal) return;
    final firstFile = await writePcmWav(
      firstChunk.pcmBytes,
      firstChunk.sampleRate,
      File(
        '${cacheDir.path}/just_read_it_flite_start_${DateTime.now().microsecondsSinceEpoch}.wav',
      ),
    );
    final firstDuration = await wavDuration(firstFile);
    final audioHandler = await _ref.read(audioHandlerProvider);
    if (_ref.read(ttsStopSignalProvider) != stopSignal) return;
    _attachSourceTextTimeline(text, chunks);
    _ref.read(wordChunkDurationsProvider.notifier).state = [firstDuration];
    _updateSourceChunk(0, chunks.first, firstDuration, firstChunk.wordTimings);
    audioHandler.setPlaybackDesired(_ref.read(playbackDesiredProvider));
    _listenSourceTimeline(audioHandler, stopSignal);
    await audioHandler.playFileQueue(
      firstFile,
      duration: firstDuration,
      totalDuration: chunks.length == 1 ? firstDuration : null,
      speed: config.rate,
    );
    if (_ref.read(ttsStopSignalProvider) != stopSignal) return;
    _ref.read(ttsStatusProvider.notifier).state =
        'Playing chunk 1 of ${chunks.length}';
    debugPrint(
      'JRI_TTS_FIRST_AUDIO_READY_MS=${startupTimer.elapsedMilliseconds} '
      'chars=${chunks.first.length} totalChars=${text.length}',
    );
    unawaited(
      _synthesizeAndAppendRustChunks(
        chunks.skip(1).toList(),
        cacheDir,
        stopSignal: stopSignal,
        audioHandler: audioHandler,
        voice: voice,
        totalChunks: chunks.length,
      ),
    );
  }

  Future<void> _speakWithRustEngine(
    String text,
    VoiceSelection voice,
    TtsConfig config,
    int stopSignal, {
    Duration terminalPause = Duration.zero,
  }) async {
    if (rustStreamForTesting == null) {
      await initializeTtsBridge();
    }
    if (_ref.read(ttsStopSignalProvider) != stopSignal) return;
    final backend = rustBackendForVoice(voice);

    final request = bridge.EngineRequest(backend: backend, gainDb: null);
    final stream = (rustStreamForTesting?.call(text, request) ??
            bridge.streamAudio(text: text, request: request))
        .timeout(const Duration(seconds: 2), onTimeout: (sink) => sink.close());

    final buffer = BytesBuilder();
    int? sampleRate;
    var chunkCount = 0;
    var totalSamples = 0;

    try {
      await for (final chunk in stream) {
        final pcmView = chunk.pcm.buffer.asUint8List(
          chunk.pcm.offsetInBytes,
          chunk.pcm.lengthInBytes,
        );
        buffer.add(pcmView);
        sampleRate ??= chunk.sampleRate;
        chunkCount++;
        totalSamples += chunk.pcm.length;
      }
    } catch (err, stack) {
      debugPrint('TTS stream failed: $err');
      debugPrintStack(stackTrace: stack);
      if (_ref.read(ttsStopSignalProvider) == stopSignal) {
        _ref.read(currentWordIndexProvider.notifier).state = 0;
      }
      rethrow;
    }

    final pcmBytes = buffer.takeBytes();
    if (totalSamples == 0) {
      throw StateError(
        'Engine ${voice.id} produced no audio (chunks=$chunkCount).',
      );
    }
    final resolvedRate = sampleRate ?? _fallbackSampleRate;
    debugPrint(
      'Synthesized ${pcmBytes.length} bytes ($totalSamples samples) at '
      '${resolvedRate}Hz using voice ${voice.id} (${voice.backend}).',
    );

    if (_ref.read(ttsStopSignalProvider) != stopSignal) return;
    _ref.read(ttsStatusProvider.notifier).state = 'Starting media player...';
    final audioHandler = await _ref.read(audioHandlerProvider);
    if (_ref.read(ttsStopSignalProvider) != stopSignal) return;
    audioHandler.setPlaybackDesired(_ref.read(playbackDesiredProvider));
    final originalDuration = Duration(
        milliseconds: (pcmBytes.length / 2 / resolvedRate * 1000).round());
    var playbackPcm = pcmBytes;
    if (terminalPause > Duration.zero) {
      final wav = BytesBuilder(copy: false)
        ..add(_wavHeader(
            dataLength: pcmBytes.length,
            sampleRate: resolvedRate,
            channels: 1,
            bitsPerSample: 16))
        ..add(pcmBytes);
      try {
        final prepared = prepareMarkdownWav(wav.takeBytes(), const [],
            before: Duration.zero, after: terminalPause);
        playbackPcm =
            _parsePcmWav(prepared.bytes, 'Plain speech audio').pcmBytes;
      } on MarkdownPauseInsertionException {
        if (!_disposed && _ref.read(ttsStopSignalProvider) == stopSignal) {
          _markdownQueueFailureMessage = 'Markdown pause failed (chunk 1).';
          _ref.read(ttsStatusProvider.notifier).state =
              _markdownQueueFailureMessage!;
        }
        rethrow;
      }
    }
    final duration = await audioHandler.playPcm(
      playbackPcm,
      resolvedRate,
      speed: config.rate,
    );
    if (_ref.read(ttsStopSignalProvider) != stopSignal) return;
    _ref.read(ttsStatusProvider.notifier).state = 'Playing';
    _attachTextTimeline(
        text,
        terminalPause > Duration.zero ? originalDuration : duration,
        audioHandler);
  }

  Future<_RustPcmAudio> _synthesizeRustPcm(
    String text,
    bridge.EngineBackend backend,
    VoiceSelection voice,
  ) async {
    final request = bridge.EngineRequest(backend: backend, gainDb: null);
    final buffer = BytesBuilder();
    int? sampleRate;
    var totalSamples = 0;
    final wordTimings = <SpokenWordTiming>[];
    await for (final chunk in bridge.streamAudio(
      text: text,
      request: request,
    )) {
      final pcmView = chunk.pcm.buffer.asUint8List(
        chunk.pcm.offsetInBytes,
        chunk.pcm.lengthInBytes,
      );
      buffer.add(pcmView);
      sampleRate ??= chunk.sampleRate;
      wordTimings.addAll(chunk.wordTimings.map((timing) => SpokenWordTiming(
            textStart: timing.textStart,
            textEnd: timing.textEnd,
            start: Duration(microseconds: timing.startMicros.toInt()),
            end: Duration(microseconds: timing.endMicros.toInt()),
          )));
      totalSamples += chunk.pcm.length;
    }
    if (totalSamples == 0) {
      throw StateError('Engine ${voice.id} produced no audio.');
    }
    return _RustPcmAudio(
      buffer.takeBytes(),
      sampleRate ?? _fallbackSampleRate,
      wordTimings,
    );
  }

  Future<void> _synthesizeAndAppendRustChunks(
    List<String> chunks,
    Directory cacheDir, {
    required int stopSignal,
    required TtsAudioHandler audioHandler,
    required VoiceSelection voice,
    required int totalChunks,
  }) async {
    for (var index = 0; index < chunks.length; index++) {
      if (_ref.read(ttsStopSignalProvider) != stopSignal) return;
      final chunkNumber = index + 2;
      if (_ref.read(ttsStatusProvider) != 'Stopped' &&
          _ref.read(ttsStatusProvider) != 'Paused') {
        _ref.read(ttsStatusProvider.notifier).state =
            'Preparing audio chunk $chunkNumber of $totalChunks...';
      }
      final audio = await _synthesizeRustPcm(
        chunks[index],
        const bridge.EngineBackend.flite(),
        voice,
      );
      final file = await writePcmWav(
        audio.pcmBytes,
        audio.sampleRate,
        File(
          '${cacheDir.path}/just_read_it_flite_queue_${DateTime.now().microsecondsSinceEpoch}_$index.wav',
        ),
      );
      if (_ref.read(ttsStopSignalProvider) != stopSignal) {
        if (await file.exists()) await file.delete();
        return;
      }
      final duration = await wavDuration(file);
      if (_ref.read(ttsStopSignalProvider) != stopSignal) {
        if (await file.exists()) await file.delete();
        return;
      }
      final durations = List<Duration>.from(
        _ref.read(wordChunkDurationsProvider),
      )..add(duration);
      _ref.read(wordChunkDurationsProvider.notifier).state = durations;
      _updateSourceChunk(index + 1, chunks[index], duration, audio.wordTimings);
      await audioHandler.appendFileToQueue(file);
      debugPrint(
        'JRI_TTS_BUFFERED_CHUNK=$chunkNumber/$totalChunks '
        'durationMs=${duration.inMilliseconds}',
      );
    }
  }

  void _attachSourceTextTimeline(String text, List<String> chunks) {
    if (chunks.join() != text) {
      throw StateError('Synthesis chunks do not match the document.');
    }
    final boundaries = computeWordBoundaries(text);
    final sourceChunks = <SourceTimingChunk>[];
    final wordCounts = <int>[];
    final wordOffsets = <int>[];
    var textOffset = 0;
    var wordOffset = 0;
    for (final chunk in chunks) {
      sourceChunks.add(
          SourceTimingChunk(textStart: textOffset, textLength: chunk.length));
      final count = computeWordBoundaries(chunk).length;
      wordOffsets.add(wordOffset);
      wordCounts.add(count);
      wordOffset += count;
      textOffset += chunk.length;
    }
    if (wordOffset != boundaries.length) {
      throw StateError('Synthesis chunks split a document word.');
    }
    _ref.read(wordBoundariesProvider.notifier).state = boundaries;
    _ref.read(wordChunkOffsetsProvider.notifier).state = wordOffsets;
    _ref.read(wordChunkWordCountsProvider.notifier).state = wordCounts;
    _ref.read(wordChunkDurationsProvider.notifier).state = const [];
    _ref.read(wordTimelineFallbackDurationProvider.notifier).state =
        Duration.zero;
    _ref.read(wordCuesProvider.notifier).state = const [];
    _ref.read(sourceTimingChunksProvider.notifier).state = sourceChunks;
    _setCurrentSourceHighlight(null);
    _ref.read(currentWordIndexProvider.notifier).state = 0;
    _ref.read(wordTimingApproximateProvider.notifier).state = true;
  }

  void _updateSourceChunk(int index, String text, Duration duration,
      List<SpokenWordTiming> timings) {
    final chunks =
        List<SourceTimingChunk>.of(_ref.read(sourceTimingChunksProvider));
    if (index < 0 ||
        index >= chunks.length ||
        chunks[index].textLength != text.length) {
      throw StateError('Synthesis timing does not match its chunk.');
    }
    chunks[index] = SourceTimingChunk(
      textStart: chunks[index].textStart,
      textLength: chunks[index].textLength,
      timings: validatedSourceTimings(
          text: text, duration: duration, timings: timings),
    );
    _ref.read(sourceTimingChunksProvider.notifier).state = chunks;
  }

  SpokenWordTiming? _onsetOnlyAtPosition(
      SourceTimingChunk chunk, Duration position) {
    var low = 0;
    var high = chunk.timings.length;
    while (low < high) {
      final mid = (low + high) ~/ 2;
      if (chunk.timings[mid].start <= position) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    if (low == 0) return null;
    final timing = chunk.timings[low - 1];
    if (timing.hasReliableEnd || position >= timing.end) return null;
    return timing;
  }

  void _listenSourceTimeline(TtsAudioHandler handler, int generation) {
    if (!identical(_highlightTraceHandler, handler)) {
      _highlightTraceHandler?.highlightTraceLifecycle
          .removeListener(_onHighlightTraceChanged);
      _highlightTraceSubscription?.close();
      _highlightTraceSubscription = null;
      _highlightTraceObservedSession = null;
      _highlightTraceHandler = handler;
      handler.highlightTraceLifecycle.addListener(_onHighlightTraceChanged);
    }
    _positionSub?.cancel();
    _sourcePositionSub?.cancel();
    _disposeSourceFrameSampling();
    ({int chunk, Duration start, int textStart, int textEnd})? lastOnset;
    void update(SourcePositionSnapshot? snapshot,
        {SourcePositionEvent? sourceEvent}) {
      if (_disposed || _ref.read(ttsStopSignalProvider) != generation) {
        if (sourceEvent != null) {
          handler.recordHighlightTrace(
            stage: 'timeline_discard',
            eventId: sourceEvent.traceId,
            session: sourceEvent.traceSession,
            reason: 'disposed_or_generation_changed',
          );
        }
        return;
      }
      if (sourceEvent != null) {
        _sourceFrameNativePlaying = sourceEvent.nativePlaying;
        _syncSourceFrameTicker();
      }
      if (!handler.isSourceReady || snapshot == null) {
        lastOnset = null;
        _setCurrentSourceHighlight(null, sourceEvent: sourceEvent);
        return;
      }
      final position = snapshot.position;
      final index = snapshot.index;
      final chunks = _ref.read(sourceTimingChunksProvider);
      final chunk = index >= 0 && index < chunks.length ? chunks[index] : null;
      final previousRange = _ref.read(currentSourceHighlightProvider);
      final window = index >= 0 && index < _markdownSpeechWindows.length
          ? _markdownSpeechWindows[index]
          : null;
      final windowEnd = window?.end;
      if (window != null &&
          (position < window.start ||
              (windowEnd != null && position >= windowEnd))) {
        lastOnset = null;
        _setCurrentSourceHighlight(null, sourceEvent: sourceEvent);
        return;
      }
      final range = chunk == null
          ? null
          : (handler.usesNativeHighlightSnapshots
              ? sourceRangeAtOrBeforePosition(chunk, position)
              : sourceRangeAtPosition(chunk, position));
      if (range != null || !handler.usesNativeHighlightSnapshots) {
        _setCurrentSourceHighlight(range, sourceEvent: sourceEvent);
      }
      var anchorRange =
          handler.usesNativeHighlightSnapshots && range == previousRange
              ? null
              : range;
      if (chunk != null && range == null) {
        final timing = _onsetOnlyAtPosition(chunk, position);
        if (timing == null) {
          lastOnset = null;
        } else {
          final onset = (
            chunk: index,
            start: timing.start,
            textStart: timing.textStart,
            textEnd: timing.textEnd,
          );
          if (lastOnset != onset) {
            // The bound locates an observed onset; it is not a word end.
            lastOnset = onset;
            anchorRange = TextRange(
              start: chunk.textStart + timing.textStart,
              end: chunk.textStart + timing.textEnd,
            );
          }
        }
      } else {
        lastOnset = null;
      }
      if (anchorRange != null) {
        final anchor = firstWordForSourceRange(
            anchorRange, _ref.read(wordBoundariesProvider));
        if (anchor != null) {
          _ref.read(currentWordIndexProvider.notifier).state = anchor;
        }
      }
    }

    if (handler.usesNativeHighlightSnapshots &&
        !handler.supportsSourceFrameSnapshots) {
      _setCurrentSourceHighlight(null);
      _sourcePositionSub = handler
          .sourcePositionEvents()
          .listen((event) => update(event.snapshot, sourceEvent: event));
    } else if (handler.usesNativeHighlightSnapshots) {
      _setCurrentSourceHighlight(null);
      _sourceFrameHandler = handler;
      _sourceFrameTicks = StreamController<bool>.broadcast(sync: true);
      _sourceFrameTicker = Ticker((_) => _sourceFrameTicks?.add(false));
      _sourcePositionSub = handler
          .sourcePositionEvents(
            frameTicks: _sourceFrameTicks!.stream,
            canSample: () => _sourceFramesForeground,
            onNativePlaybackWake: () {
              if (_disposed || !identical(_sourceFrameHandler, handler)) return;
              _sourceFrameNativePlaying = null;
              _syncSourceFrameTicker();
            },
          )
          .listen((event) => update(event.snapshot, sourceEvent: event));
      _sourceFramePlayingSub = handler.playingStream().listen((_) {
        _sourceFrameNativePlaying = null;
        _syncSourceFrameTicker();
      });
      _sourceFrameStateSub =
          handler.playbackState.listen((_) => _syncSourceFrameTicker());
      _syncSourceFrameTicker();
    } else {
      void updateLegacy() => update(
          (position: handler.position, index: handler.currentIndex ?? 0));
      _positionSub = handler.positionStream().listen((_) => updateLegacy());
      updateLegacy();
    }
  }

  @visibleForTesting
  void attachSourceTimelineForTesting({
    required String text,
    required List<String> chunks,
    required List<Duration> durations,
    required List<List<SpokenWordTiming>> timings,
    required TtsAudioHandler handler,
    MarkdownDocument? markdown,
    List<({Duration start, Duration? end})?>? speechWindows,
  }) {
    _ref.read(markdownSessionProvider.notifier).state = markdown;
    _markdownSpeechWindows = speechWindows ?? const [];
    _ref.read(sourceHighlightManagedProvider.notifier).state = true;
    _attachSourceTextTimeline(text, chunks);
    for (var i = 0; i < timings.length; i++) {
      _updateSourceChunk(i, chunks[i], durations[i], timings[i]);
    }
    _listenSourceTimeline(handler, _ref.read(ttsStopSignalProvider));
  }

  void _attachTextTimeline(
    String text,
    Duration duration,
    TtsAudioHandler audioHandler,
  ) {
    final boundaries = computeWordBoundaries(text);
    _ref.read(wordBoundariesProvider.notifier).state = boundaries;
    _ref.read(wordChunkOffsetsProvider.notifier).state = const [0];
    _ref.read(wordChunkWordCountsProvider.notifier).state =
        boundaries.isEmpty ? const [] : [boundaries.length];
    _ref.read(wordTimelineFallbackDurationProvider.notifier).state = duration;
    _ref.read(wordChunkDurationsProvider.notifier).state = [duration];
    final cues = buildWordCues(boundaries.length, duration);
    _ref.read(wordCuesProvider.notifier).state = cues;
    _ref.read(currentWordIndexProvider.notifier).state = 0;
    _attachTimeline(audioHandler, cues);
  }

  void _attachChunkedTextTimeline(
    String text,
    List<String> chunks,
    Duration totalDuration,
    TtsAudioHandler audioHandler,
  ) {
    final boundaries = computeWordBoundaries(text);
    _ref.read(wordBoundariesProvider.notifier).state = boundaries;
    final chunkWordCounts = chunks
        .map((chunk) => computeWordBoundaries(chunk).length)
        .where((count) => count > 0)
        .toList(growable: false);
    final offsets = <int>[];
    var cursor = 0;
    for (final count in chunkWordCounts) {
      offsets.add(cursor);
      cursor += count;
    }
    _ref.read(wordChunkOffsetsProvider.notifier).state =
        offsets.isEmpty ? const [0] : offsets;
    _ref.read(wordChunkWordCountsProvider.notifier).state = chunkWordCounts;
    _ref.read(wordTimelineFallbackDurationProvider.notifier).state =
        totalDuration;
    _ref.read(wordChunkDurationsProvider.notifier).state = const [];
    final cues = buildChunkedWordCues(
      chunkWordCounts: chunkWordCounts,
      chunkDurations: const [],
      fallbackTotalDuration: totalDuration,
    );
    _ref.read(wordCuesProvider.notifier).state = cues;
    _ref.read(currentWordIndexProvider.notifier).state = 0;
    _attachChunkedTimeline(
      audioHandler,
      boundaries,
      chunkWordCounts,
      totalDuration,
    );
  }

  void _attachTimeline(TtsAudioHandler handler, List<WordCue> cues) {
    _sourcePositionSub?.cancel();
    _disposeSourceFrameSampling();
    _positionSub?.cancel();
    if (cues.isEmpty) {
      return;
    }
    _positionSub = handler.positionStream().listen((_) {
      final index = wordIndexForPosition(handler.position, cues);
      _ref.read(currentWordIndexProvider.notifier).state = index;
    });
  }

  void _attachChunkedTimeline(
    TtsAudioHandler handler,
    List<TextWordBoundary> boundaries,
    List<int> chunkWordCounts,
    Duration fallbackTotalDuration,
  ) {
    _sourcePositionSub?.cancel();
    _disposeSourceFrameSampling();
    _positionSub?.cancel();
    if (boundaries.isEmpty || chunkWordCounts.isEmpty) {
      return;
    }
    _positionSub = handler.positionStream().listen((_) {
      final position = handler.position;
      final currentIndex = (handler.currentIndex ?? 0)
          .clamp(0, chunkWordCounts.length - 1)
          .toInt();
      var cues = _ref.read(wordCuesProvider);
      if (cues.isEmpty) {
        cues = buildChunkedWordCues(
          chunkWordCounts: chunkWordCounts,
          chunkDurations: _ref.read(wordChunkDurationsProvider),
          fallbackTotalDuration: fallbackTotalDuration,
        );
        _ref.read(wordCuesProvider.notifier).state = cues;
      }
      final index = wordIndexForChunkPosition(
        chunkIndex: currentIndex,
        position: position,
        cues: cues,
      );
      _ref.read(currentWordIndexProvider.notifier).state = min(
        index,
        boundaries.length - 1,
      );
    });
  }

  void _refreshChunkedWordCues() {
    final chunkWordCounts = _ref.read(wordChunkWordCountsProvider);
    if (chunkWordCounts.isEmpty) {
      return;
    }
    final durations = _ref.read(wordChunkDurationsProvider);
    final fallbackTotalDuration =
        _ref.read(wordTimelineFallbackDurationProvider);
    final cues = buildChunkedWordCues(
      chunkWordCounts: chunkWordCounts,
      chunkDurations: durations,
      fallbackTotalDuration: fallbackTotalDuration,
    );
    _ref.read(wordCuesProvider.notifier).state = cues;
  }
}

Future<void> _configureAndroidVoice(
  FlutterTts flutterTts,
  VoiceSelection voice,
) async {
  if (voice.androidVoiceName == null) return;
  final selected = await _selectAndroidVoice(flutterTts, voice);
  if (!selected) {
    debugPrint(
      'Preferred Android voice ${voice.androidVoiceName} unavailable; using default engine voice.',
    );
  }
}

Future<bool> _selectAndroidVoice(
  FlutterTts flutterTts,
  VoiceSelection voice,
) async {
  final preferredName = voice.androidVoiceName;
  if (preferredName == null || preferredName.isEmpty) return false;
  final selectedVoice = <String, String>{
    'name': preferredName,
    'locale': voice.androidVoiceLocale,
  };
  try {
    final result = await flutterTts.setVoice(selectedVoice);
    if (result != 1) {
      return false;
    }
    debugPrint(
      'JRI_ANDROID_VOICE_SELECTED=${selectedVoice['name']} '
      '${selectedVoice['locale']}',
    );
    return true;
  } catch (err) {
    debugPrint(
      'Preferred Android voice ${voice.androidVoiceName} unavailable; '
      'using default engine voice. $err',
    );
    return false;
  }
}

Future<int> _platformMaxInputLength(FlutterTts flutterTts) async {
  if (Platform.isAndroid) {
    final maxLength = await flutterTts.getMaxSpeechInputLength;
    if (maxLength != null && maxLength > 0) {
      return maxLength.clamp(500, _platformChunkHardCap).toInt();
    }
  }
  return _platformChunkHardCap;
}

@visibleForTesting
bridge.EngineBackend rustBackendForVoice(VoiceSelection voice) =>
    switch (voice.backend) {
      TtsEngineBackend.fliteClassic => const bridge.EngineBackend.flite(),
      TtsEngineBackend.piper => bridge.EngineBackend.piper(
          bridge.PiperBackendConfig(
            modelPath: voice.modelPath!,
            configPath: voice.configPath,
            speaker: null,
            sampleRate: null,
          ),
        ),
      TtsEngineBackend.androidSystem => throw StateError(
          'Android system TTS should not use Rust engine',
        ),
    };

/// Literal playback is safe only if parsing preserved every text and source
/// range and introduced neither formatting nor structural pauses.
@visibleForTesting
bool markdownIsLiteralEquivalent(MarkdownDocument document) {
  return _markdownHasLiteralText(document) &&
      document.blocks.every((block) =>
          block.pauseBefore == Duration.zero &&
          block.pauseAfter == Duration.zero);
}

/// Plain prose may contain parser-normalized paragraph or soft-line separators.
/// Only whitespace differences are accepted; every paragraph's non-whitespace
/// content must survive unchanged in both projections.
@visibleForTesting
bool markdownIsPlainProse(MarkdownDocument document) {
  if (document.blocks.isEmpty ||
      document.styles.isNotEmpty ||
      RegExp(r'(?: {2,}|\\)(?:\r\n|\r|\n)').hasMatch(document.source)) {
    return false;
  }
  String normalized(String text) =>
      text.replaceAll(RegExp(r'\s+', unicode: true), ' ').trim();
  var cursor = 0;
  for (final block in document.blocks) {
    final source = block.sourceRange;
    final displayed = block.displayRange;
    final spoken = block.speechRange;
    if (block.kind != MarkdownBlockKind.paragraph ||
        block.pauseBefore != Duration.zero ||
        source.start < cursor ||
        source.end > document.source.length ||
        displayed.end > document.displayText.length ||
        spoken.end > document.speech.length ||
        document.source.substring(cursor, source.start).trim().isNotEmpty) {
      return false;
    }
    final value =
        normalized(document.source.substring(source.start, source.end));
    if (value !=
            normalized(document.displayText
                .substring(displayed.start, displayed.end)) ||
        value !=
            normalized(document.speech.substring(spoken.start, spoken.end))) {
      return false;
    }
    cursor = source.end;
  }
  return document.source.substring(cursor).trim().isEmpty &&
      normalized(document.source) == normalized(document.displayText) &&
      normalized(document.source) == normalized(document.speech);
}

/// A bare paragraph may still carry the parser's terminal pause; callers must
/// insert it in PCM rather than treating it as a literal-equivalent document.
@visibleForTesting
bool markdownIsPlainSingleParagraph(MarkdownDocument document) =>
    _markdownHasLiteralText(document) &&
    document.blocks.length == 1 &&
    document.blocks.single.pauseBefore == Duration.zero &&
    !document.blocks.single.pauseAfter.isNegative;

bool _markdownHasLiteralText(MarkdownDocument document) {
  if (document.speech != document.source ||
      document.displayText != document.source ||
      document.styles.isNotEmpty ||
      document.blocks
          .any((block) => block.kind != MarkdownBlockKind.paragraph)) {
    return false;
  }
  return document.runs.every((run) =>
      run.kind == MarkdownRunKind.copied &&
      run.sourceRange != null &&
      run.sourceRange == run.speechRange &&
      run.sourceRange == run.displayRange);
}

/// One queue item whose text is an exact contiguous slice of the speech projection.
@visibleForTesting
class MarkdownAudioSegment {
  const MarkdownAudioSegment(this.text, this.pauseBefore, this.pauseAfter);
  final String text;
  final Duration pauseBefore;
  final Duration pauseAfter;
}

/// Preserves the speech projection, including separators, while placing block
/// pauses at boundaries. Empty blocks contribute pauses but no synthesis call.
@visibleForTesting
List<MarkdownAudioSegment> buildMarkdownAudioSegments(MarkdownDocument document,
    {int maxChars = _platformStartupChunkMaxChars}) {
  if (maxChars <= 0) throw ArgumentError.value(maxChars, 'maxChars');
  final segments = <MarkdownAudioSegment>[];
  var cursor = 0;
  var pending = Duration.zero;
  for (final block in document.blocks) {
    final range = block.speechRange;
    if (range.start < cursor ||
        range.end > document.speech.length ||
        block.pauseBefore.isNegative ||
        block.pauseAfter.isNegative ||
        document.speech.substring(cursor, range.start).trim().isNotEmpty) {
      throw StateError('Markdown blocks do not cover speech in order.');
    }
    if (range.isEmpty) {
      // Display-only table headers and empty blocks have no spoken row; only
      // thematic-break blocks contribute a pause without speech.
      if (block.kind != MarkdownBlockKind.other) continue;
      final pause = block.pauseBefore + block.pauseAfter;
      if (segments.isEmpty) {
        pending += pause;
      } else {
        final last = segments.removeLast();
        segments.add(MarkdownAudioSegment(
            last.text, last.pauseBefore, last.pauseAfter + pause));
      }
      continue;
    }
    final text = document.speech.substring(cursor, range.end);
    final parts = splitFliteText(text, maxChars: maxChars);
    if (parts.isEmpty || parts.join() != text) {
      throw StateError('Markdown block has no synthesizable speech.');
    }
    for (var i = 0; i < parts.length; i++) {
      segments.add(MarkdownAudioSegment(
          parts[i],
          i == 0 ? pending + block.pauseBefore : Duration.zero,
          i == parts.length - 1 ? block.pauseAfter : Duration.zero));
    }
    pending = Duration.zero;
    cursor = range.end;
  }
  final rest = document.speech.substring(cursor);
  if (rest.trim().isNotEmpty) {
    throw StateError('Markdown speech is outside a block.');
  }
  if (segments.isEmpty) {
    if (pending == Duration.zero) return const [];
    return [MarkdownAudioSegment(rest, pending, Duration.zero)];
  }
  if (rest.isNotEmpty) {
    final last = segments.removeLast();
    segments.add(MarkdownAudioSegment(
        last.text + rest, last.pauseBefore, last.pauseAfter));
  }
  return List.unmodifiable(segments);
}

@visibleForTesting
class MarkdownPreparedWav {
  const MarkdownPreparedWav(this.bytes, this.timings, this.duration,
      this.speechStart, this.speechEnd);
  final Uint8List bytes;
  final List<SpokenWordTiming> timings;
  final Duration? duration;
  final Duration speechStart;
  final Duration? speechEnd;
}

/// An engine's WAV cannot safely contain a required structural pause.
class MarkdownPauseInsertionException implements Exception {
  const MarkdownPauseInsertionException(this.reason);
  final String reason;
  @override
  String toString() => 'Cannot insert required Markdown pause: $reason';
}

/// Shifts only actual synthesis markers by the inserted PCM prefix.
@visibleForTesting
MarkdownPreparedWav prepareMarkdownWav(
    Uint8List bytes, List<SpokenWordTiming> timings,
    {required Duration before, required Duration after}) {
  late final WavSilenceResult result;
  try {
    result = insertWavSilence(bytes, before: before, after: after);
  } on FormatException {
    if (before > Duration.zero || after > Duration.zero) {
      throw const MarkdownPauseInsertionException(
          'unsupported or invalid synthesized WAV');
    }
    rethrow;
  }
  if ((before > Duration.zero && result.prefixFrames == 0) ||
      (after > Duration.zero && result.suffixFrames == 0)) {
    throw const MarkdownPauseInsertionException(
        'pause is shorter than a sample frame');
  }
  final wav = _parsePcmWav(result.bytes, 'Markdown audio');
  final frames =
      wav.pcmBytes.length ~/ (wav.channels * ((wav.bitsPerSample + 7) ~/ 8));
  Duration atFrame(int frame) => Duration(
      microseconds:
          (frame * 1000000 + result.sampleRate ~/ 2) ~/ result.sampleRate);
  final shift = result.prefixDuration;
  final speechEnd = atFrame(frames - result.suffixFrames);
  final originalDuration =
      atFrame(frames - result.prefixFrames - result.suffixFrames);
  return MarkdownPreparedWav(
      result.bytes,
      List.unmodifiable(timings.map((timing) => SpokenWordTiming(
          textStart: timing.textStart,
          textEnd: timing.textEnd,
          start: timing.start + shift,
          // A WAV-end bound is a frame boundary, not an independently
          // rounded timestamp. Recompute it from the combined frame count.
          end: timing.end == originalDuration ? speechEnd : timing.end + shift,
          hasReliableEnd: timing.hasReliableEnd))),
      wav.duration,
      shift,
      speechEnd);
}

/// Passes unsupported audio through only when no structural pause is required.
@visibleForTesting
MarkdownPreparedWav preparePlatformMarkdownWav(Uint8List bytes,
    {required Duration before, required Duration after}) {
  try {
    return prepareMarkdownWav(bytes, const [], before: before, after: after);
  } on FormatException {
    if (before > Duration.zero || after > Duration.zero) {
      throw const MarkdownPauseInsertionException(
          'unsupported or invalid system WAV');
    }
    Duration? duration;
    try {
      duration = _parsePcmWav(bytes, 'System speech audio').duration;
    } on StateError {
      _validateSystemWaveContainer(bytes);
    }
    return MarkdownPreparedWav(
        bytes, const [], duration, Duration.zero, duration);
  }
}

// Unknown encodings are left untouched for the native player to decode. Check
// RIFF structure first; duration and word timings remain explicitly unknown.
void _validateSystemWaveContainer(Uint8List bytes) {
  Never invalid() => throw const FormatException('Invalid system TTS WAV.');
  if (bytes.length < 12) invalid();
  final data = ByteData.sublistView(bytes);
  if (data.getUint32(0, Endian.big) != 0x52494646 ||
      data.getUint32(8, Endian.big) != 0x57415645 ||
      data.getUint32(4, Endian.little) + 8 != bytes.length) {
    invalid();
  }
  var offset = 12;
  int? format;
  int? channels;
  int? sampleRate;
  int? align;
  int? bits;
  int? audioSize;
  while (offset < bytes.length) {
    if (bytes.length - offset < 8) invalid();
    final id = data.getUint32(offset, Endian.big);
    final size = data.getUint32(offset + 4, Endian.little);
    final start = offset + 8;
    final next = start + size + (size & 1);
    if (next > bytes.length) invalid();
    if (id == 0x666d7420) {
      if (format != null || size < 16 || size == 17) invalid();
      if (size >= 18 && data.getUint16(start + 16, Endian.little) > size - 18) {
        invalid();
      }
      format = data.getUint16(start, Endian.little);
      if (format == 0xfffe &&
          (size < 40 || data.getUint16(start + 16, Endian.little) < 22)) {
        invalid();
      }
      channels = data.getUint16(start + 2, Endian.little);
      sampleRate = data.getUint32(start + 4, Endian.little);
      align = data.getUint16(start + 12, Endian.little);
      bits = data.getUint16(start + 14, Endian.little);
      if (channels == 0 || sampleRate == 0 || align == 0) invalid();
      if ((format == 1 || format == 3 || format == 0xfffe) &&
          (bits == 0 ||
              bits % 8 != 0 ||
              align != channels * (bits ~/ 8) ||
              data.getUint32(start + 8, Endian.little) != sampleRate * align)) {
        invalid();
      }
    } else if (id == 0x64617461) {
      if (audioSize != null || size == 0) invalid();
      audioSize = size;
    }
    offset = next;
  }
  if (format == null ||
      audioSize == null ||
      align == null ||
      audioSize % align != 0) {
    invalid();
  }
}

@visibleForTesting
List<String> splitFliteText(String text, {required int maxChars}) {
  final tokens = RegExp(r'\S+').allMatches(text).toList();
  if (tokens.isEmpty) return const [];
  final chunks = <String>[];
  var start = 0;
  var hasToken = false;
  for (final token in tokens) {
    if (computeWordBoundaries(token.group(0)!).isEmpty) continue;
    if (hasToken && token.end - start > maxChars) {
      chunks.add(text.substring(start, token.start));
      start = token.start;
      hasToken = false;
    }
    hasToken = true;
  }
  chunks.add(text.substring(start));
  return chunks;
}

@visibleForTesting
List<String> splitPlatformTtsText(
  String rawText, {
  int maxChars = _platformChunkHardCap,
}) {
  final normalized = rawText
      .replaceAll('\r\n', '\n')
      .replaceAll('\r', '\n')
      .replaceAll(RegExp(r'[ \t]+'), ' ')
      .trim();
  if (normalized.isEmpty) return const [];

  final safeMax = maxChars.clamp(200, _platformChunkHardCap).toInt();
  final chunks = <String>[];
  final buffer = StringBuffer();

  void flush() {
    final chunk = buffer.toString().trim();
    if (chunk.isNotEmpty) chunks.add(chunk);
    buffer.clear();
  }

  void appendSegment(String segment) {
    final trimmed = segment.trim();
    if (trimmed.isEmpty) return;
    if (trimmed.length > safeMax) {
      flush();
      for (var start = 0; start < trimmed.length; start += safeMax) {
        final end = (start + safeMax).clamp(0, trimmed.length).toInt();
        chunks.add(trimmed.substring(start, end).trim());
      }
      return;
    }
    final pendingLength = buffer.isEmpty
        ? trimmed.length
        : buffer.length + _chunkSeparator.length + trimmed.length;
    if (pendingLength > safeMax) flush();
    if (buffer.isNotEmpty) buffer.write(_chunkSeparator);
    buffer.write(trimmed);
  }

  final paragraphs = normalized.split(RegExp(r'\n{2,}'));
  for (final paragraph in paragraphs) {
    final sentences = paragraph
        .splitMapJoin(
          RegExp(r'(?<=[.!?])\s+'),
          onMatch: (_) => '\u{1f}',
          onNonMatch: (text) => text,
        )
        .split('\u{1f}');
    for (final sentence in sentences) {
      appendSegment(sentence);
    }
  }
  flush();
  return chunks;
}

@visibleForTesting
Future<File> writePcmWav(
    Uint8List pcmBytes, int sampleRate, File output) async {
  if (pcmBytes.length.isOdd) {
    throw StateError('16-bit PCM audio has an incomplete sample.');
  }
  final bytes = BytesBuilder(copy: false)
    ..add(_wavHeader(
      dataLength: pcmBytes.length,
      sampleRate: sampleRate,
      channels: 1,
      bitsPerSample: 16,
    ))
    ..add(pcmBytes);
  await output.writeAsBytes(bytes.takeBytes(), flush: true);
  return output;
}

@visibleForTesting
Future<File> stitchWavFiles(List<File> inputs, File output) async {
  if (inputs.isEmpty) {
    throw ArgumentError.value(inputs, 'inputs', 'must not be empty');
  }
  final pcmParts = <Uint8List>[];
  int? sampleRate;
  int? channels;
  int? bitsPerSample;
  int? format;
  var totalDataLength = 0;

  for (final input in inputs) {
    final bytes = await input.readAsBytes();
    final info = _parsePcmWav(bytes, input.path);
    if (info.isExtensible) {
      throw StateError(
          'Cannot stitch extensible WAV without preserving its format metadata.');
    }
    sampleRate ??= info.sampleRate;
    channels ??= info.channels;
    bitsPerSample ??= info.bitsPerSample;
    format ??= info.format;
    if (info.format != format ||
        info.sampleRate != sampleRate ||
        info.channels != channels ||
        info.bitsPerSample != bitsPerSample) {
      throw StateError('Cannot stitch WAV files with different formats.');
    }
    pcmParts.add(info.pcmBytes);
    totalDataLength += info.pcmBytes.length;
  }

  final out = BytesBuilder(copy: false);
  out.add(
    _wavHeader(
      dataLength: totalDataLength,
      sampleRate: sampleRate!,
      channels: channels!,
      bitsPerSample: bitsPerSample!,
      format: format!,
    ),
  );
  for (final part in pcmParts) {
    out.add(part);
  }
  if (totalDataLength.isOdd) out.addByte(0);
  await output.writeAsBytes(out.takeBytes(), flush: true);
  return output;
}

@visibleForTesting
Future<Duration> wavDuration(File file) async =>
    _parsePcmWav(await file.readAsBytes(), file.path).duration;

_PcmWav _parsePcmWav(Uint8List bytes, String label) {
  if (bytes.length < 12 ||
      ascii.decode(bytes.sublist(0, 4), allowInvalid: true) != 'RIFF') {
    throw StateError('$label is not a RIFF WAV file.');
  }
  if (ascii.decode(bytes.sublist(8, 12), allowInvalid: true) != 'WAVE') {
    throw StateError('$label is not a WAVE file.');
  }
  final data = ByteData.sublistView(bytes);
  final riffEnd = 8 + data.getUint32(4, Endian.little);
  if (riffEnd < 12 || riffEnd > bytes.length) {
    throw StateError('$label has a truncated RIFF chunk.');
  }
  int? channels;
  int? sampleRate;
  int? bitsPerSample;
  int? blockAlign;
  int? format;
  var isExtensible = false;
  Uint8List? pcmBytes;

  var offset = 12;
  while (offset < riffEnd) {
    if (riffEnd - offset < 8) {
      throw StateError('$label has a truncated chunk header.');
    }
    final chunkId = data.getUint32(offset, Endian.big);
    final chunkLength = data.getUint32(offset + 4, Endian.little);
    final chunkStart = offset + 8;
    final chunkEnd = chunkStart + chunkLength;
    final next = chunkEnd + (chunkLength.isOdd ? 1 : 0);
    if (next > riffEnd) {
      throw StateError('$label has a truncated WAV chunk or padding.');
    }
    if (chunkId == 0x666d7420) {
      if (sampleRate != null ||
          chunkLength < 16 ||
          (chunkLength > 16 &&
              (chunkLength < 18 ||
                  data.getUint16(chunkStart + 16, Endian.little) >
                      chunkLength - 18))) {
        throw StateError('$label has an invalid fmt chunk.');
      }
      format = data.getUint16(chunkStart, Endian.little);
      channels = data.getUint16(chunkStart + 2, Endian.little);
      sampleRate = data.getUint32(chunkStart + 4, Endian.little);
      final byteRate = data.getUint32(chunkStart + 8, Endian.little);
      blockAlign = data.getUint16(chunkStart + 12, Endian.little);
      bitsPerSample = data.getUint16(chunkStart + 14, Endian.little);
      if (format == 0xfffe) {
        isExtensible = true;
        if (chunkLength < 40 ||
            data.getUint16(chunkStart + 16, Endian.little) < 22 ||
            data.getUint16(chunkStart + 16, Endian.little) !=
                chunkLength - 18 ||
            data.getUint16(chunkStart + 18, Endian.little) > bitsPerSample) {
          throw StateError('$label has an invalid extensible PCM format.');
        }
        final mask = data.getUint32(chunkStart + 20, Endian.little);
        var remaining = mask;
        var count = 0;
        while (remaining != 0) {
          remaining &= remaining - 1;
          count++;
        }
        const tail = [0, 0, 0x10, 0, 0x80, 0, 0, 0xaa, 0, 0x38, 0x9b, 0x71];
        if ((mask & ~0x3ffff) != 0 ||
            (mask != 0 && count != channels) ||
            !listEquals(
                bytes.sublist(chunkStart + 28, chunkStart + 40), tail)) {
          throw StateError(
              '$label has an invalid extensible subtype or channel mask.');
        }
        format = data.getUint32(chunkStart + 24, Endian.little);
        if ((format == 1 && ![8, 16, 24, 32].contains(bitsPerSample)) ||
            (format == 3 && ![32, 64].contains(bitsPerSample))) {
          throw StateError(
              '$label has an unsupported extensible sample width.');
        }
      }
      if ((format != 1 && format != 3) ||
          (format == 3 && bitsPerSample != 32 && bitsPerSample != 64) ||
          channels == 0 ||
          sampleRate == 0 ||
          bitsPerSample == 0 ||
          blockAlign != channels * ((bitsPerSample + 7) ~/ 8) ||
          byteRate != sampleRate * blockAlign) {
        throw StateError('$label has an unsupported or invalid PCM format.');
      }
    } else if (chunkId == 0x64617461) {
      if (pcmBytes != null) {
        throw StateError('$label has multiple data chunks.');
      }
      pcmBytes = Uint8List.fromList(bytes.sublist(chunkStart, chunkEnd));
    }
    offset = next;
  }
  if (format == null ||
      sampleRate == null ||
      channels == null ||
      bitsPerSample == null ||
      blockAlign == null ||
      pcmBytes == null ||
      pcmBytes.isEmpty ||
      pcmBytes.length % blockAlign != 0) {
    throw StateError('$label has missing or invalid PCM audio.');
  }
  return _PcmWav(
    format: format,
    isExtensible: isExtensible,
    sampleRate: sampleRate,
    channels: channels,
    bitsPerSample: bitsPerSample,
    pcmBytes: pcmBytes,
  );
}

Uint8List _wavHeader({
  required int dataLength,
  required int sampleRate,
  required int channels,
  required int bitsPerSample,
  int format = 1,
}) {
  final bytesPerSample = (bitsPerSample + 7) ~/ 8;
  final isFloat = format == 3;
  final header = ByteData(isFloat ? 58 : 44);
  header.setUint32(0, 0x52494646, Endian.big);
  header.setUint32(
      4,
      header.lengthInBytes - 8 + dataLength + (dataLength.isOdd ? 1 : 0),
      Endian.little);
  header.setUint32(8, 0x57415645, Endian.big);
  header.setUint32(12, 0x666d7420, Endian.big);
  header.setUint32(16, isFloat ? 18 : 16, Endian.little);
  header.setUint16(20, format, Endian.little);
  header.setUint16(22, channels, Endian.little);
  header.setUint32(24, sampleRate, Endian.little);
  header.setUint32(28, sampleRate * channels * bytesPerSample, Endian.little);
  header.setUint16(32, channels * bytesPerSample, Endian.little);
  header.setUint16(34, bitsPerSample, Endian.little);
  if (isFloat) {
    header.setUint16(36, 0, Endian.little);
    header.setUint32(38, 0x66616374, Endian.big);
    header.setUint32(42, 4, Endian.little);
    header.setUint32(
        46, dataLength ~/ (channels * bytesPerSample), Endian.little);
  }
  final dataOffset = isFloat ? 50 : 36;
  header.setUint32(dataOffset, 0x64617461, Endian.big);
  header.setUint32(dataOffset + 4, dataLength, Endian.little);
  return header.buffer.asUint8List();
}

class _AndroidSynthesizedChunk {
  const _AndroidSynthesizedChunk(this.duration, this.timings);

  final Duration duration;
  final List<SpokenWordTiming> timings;
}

class _RustPcmAudio {
  const _RustPcmAudio(this.pcmBytes, this.sampleRate, this.wordTimings);

  final Uint8List pcmBytes;
  final int sampleRate;
  final List<SpokenWordTiming> wordTimings;
}

class _PcmWav {
  const _PcmWav({
    required this.format,
    required this.isExtensible,
    required this.sampleRate,
    required this.channels,
    required this.bitsPerSample,
    required this.pcmBytes,
  });

  final int format;
  final bool isExtensible;
  final int sampleRate;
  final int channels;
  final int bitsPerSample;
  final Uint8List pcmBytes;

  Duration get duration {
    final frames = pcmBytes.length ~/ (channels * ((bitsPerSample + 7) ~/ 8));
    return Duration(
        microseconds: (frames * 1000000 + sampleRate ~/ 2) ~/ sampleRate);
  }
}

const _fallbackSampleRate = 16000;
const _platformChunkHardCap = 3200;
const _platformStartupChunkMaxChars = 360;
const _chunkSeparator = '\n\n';
