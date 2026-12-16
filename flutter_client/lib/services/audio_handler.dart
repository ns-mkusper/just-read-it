import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import 'package:audio_service/audio_service.dart';
import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:just_audio/just_audio.dart';
import 'package:path_provider/path_provider.dart';

final audioHandlerProvider = Provider<Future<TtsAudioHandler>>((ref) async {
  final session = await AudioSession.instance;
  await session.configure(const AudioSessionConfiguration.speech());
  return AudioService.init(
    builder: () => TtsAudioHandler(),
    config: const AudioServiceConfig(
      androidNotificationChannelId: 'just.read.it.channel',
      androidNotificationChannelName: 'Just Read It',
      androidNotificationOngoing: true,
    ),
  );
});

@visibleForTesting
abstract class AudioPlayerController {
  Stream<PlaybackEvent> get playbackEventStream;
  Stream<Duration> get positionStream;
  Stream<int?> get currentIndexStream;
  Stream<bool> get playingStream;
  Duration get position;
  Duration get bufferedPosition;
  int? get currentIndex;
  bool get playing;
  double get speed;
  ProcessingState get processingState;

  Future<void> play();
  Future<void> pause();
  Future<void> stop();
  Future<void> setSpeed(double speed);
  Future<void> setAudioSource(AudioSource source);
  Future<void> seek(Duration position, {int? index});
}

typedef SourcePositionSnapshot = ({Duration position, int index});

/// One content-free trace record. [time] uses the handler's monotonic clock.
///
/// Join source records by [eventId]. `provider_delivery` is a candidate until
/// the same event's `highlight_set_complete` says `confirmed`; an ambiguous
/// completion, missing records or dropped entries must not be attributed.
/// `trace_started_mid_request` or [incomplete] marks missing request history.
@immutable
class HighlightTraceEntry {
  const HighlightTraceEntry({
    required this.sequence,
    required this.stage,
    required this.time,
    this.eventId,
    this.requestId,
    this.generation,
    this.revision,
    this.reason,
    this.elapsed,
    this.position,
    this.index,
    this.nativePlaying,
    this.rangeStart,
    this.rangeEnd,
    this.previousStart,
    this.previousEnd,
    this.changed,
    this.incomplete,
  });

  final int sequence;
  final String stage;
  final Duration time;
  final int? eventId;
  final int? requestId;
  final int? generation;
  final int? revision;
  final String? reason;
  final Duration? elapsed;
  final Duration? position;
  final int? index;
  final bool? nativePlaying;
  final int? rangeStart;
  final int? rangeEnd;
  final int? previousStart;
  final int? previousEnd;
  final bool? changed;
  final bool? incomplete;
}

/// An immutable view of the bounded trace; [dropped] counts evicted records.
@immutable
class HighlightTraceSnapshot {
  const HighlightTraceSnapshot(this.entries, this.dropped, this.enabled);
  final List<HighlightTraceEntry> entries;
  final int dropped;
  final bool enabled;
}

/// The exact source emission consumed by the timeline, with optional trace ID.
@immutable
class SourcePositionEvent {
  const SourcePositionEvent(this.snapshot, this.traceId, this.traceSession,
      {this.nativePlaying});
  final SourcePositionSnapshot? snapshot;
  final int? traceId;
  final int? traceSession;
  final bool? nativePlaying;
}

class _SourceTraceAttempt {
  _SourceTraceAttempt(this.id, this.session);
  final int id;
  final int session;
  int? request;
  int? generation;
  int? revision;
  String? reason;
}

typedef NativePositionSnapshot = ({
  Duration position,
  int index,
  bool isPlaying
});
typedef _SnapshotResult = ({
  NativePositionSnapshot snapshot,
  Duration started,
  int revision,
  int generation,
  int request,
  Object lane,
  bool pausedAtStart,
});

Duration Function() _monotonicClock() {
  final stopwatch = Stopwatch()..start();
  return () => stopwatch.elapsed;
}

/// Optional capability, separate from the transport controller for other platforms.
abstract class NativePositionSnapshotProvider {
  Future<NativePositionSnapshot?> nativePositionSnapshot();
}

/// Native word-onset delivery: the player reports when its playback position
/// reaches each registered onset, so a word change does not wait for a poll.
abstract class NativeOnsetProvider {
  Stream<AndroidOnsetEvent> get nativeOnsets;
  Future<bool> setOnsetMarkers(
      int index, List<Duration> onsets, int generation);
  Future<void> clearOnsetMarkers(int generation);
}

/// Wakeup for native playback changes that may not change a PlaybackEvent.
abstract class NativePlaybackSignalProvider {
  Stream<void> get nativePlaybackChanges;
}

/// Explicit CI-only capability; it is not used by highlight sampling.
abstract class IosCiPositionProvider {
  Future<void> iosCiSeekFirst(String token);
  Future<bool> iosCiCancelSeekFirst(String token);
  Future<IosCiPositionSample> iosCiArm(String token, int index);
  Future<IosCiPositionSample> iosCiSnapshot(String token);
  Future<List<IosCiPositionSample>> iosCiLifecycle(String token);
  Future<void> iosCiDisarm(String token);
}

abstract class IosCiIndexedSeekProvider {
  Future<void> iosCiSeekItem(String token, int index);
  Future<bool> iosCiCancelSeekItem(String token);
}

class JustAudioPlayerController
    implements
        AudioPlayerController,
        NativePositionSnapshotProvider,
        NativeOnsetProvider,
        NativePlaybackSignalProvider,
        IosCiPositionProvider,
        IosCiIndexedSeekProvider {
  JustAudioPlayerController([AudioPlayer? player])
      : _player = player ?? AudioPlayer();

  final AudioPlayer _player;

  @override
  Future<void> iosCiSeekItem(String token, int index) =>
      _player.iosCiSeekItem(token, index);

  @override
  Future<bool> iosCiCancelSeekItem(String token) =>
      _player.iosCiCancelSeekItem(token);

  @override
  Future<void> iosCiSeekFirst(String token) => _player.iosCiSeekFirst(token);

  @override
  Future<bool> iosCiCancelSeekFirst(String token) =>
      _player.iosCiCancelSeekFirst(token);

  @override
  Future<IosCiPositionSample> iosCiArm(String token, int index) =>
      _player.iosCiArm(token, index);

  @override
  Future<IosCiPositionSample> iosCiSnapshot(String token) =>
      _player.iosCiSnapshot(token);

  @override
  Future<List<IosCiPositionSample>> iosCiLifecycle(String token) =>
      _player.iosCiLifecycle(token);

  @override
  Future<void> iosCiDisarm(String token) => _player.iosCiDisarm(token);

  @override
  Future<NativePositionSnapshot?> nativePositionSnapshot() =>
      _player.androidPositionSnapshot();

  @override
  Stream<void> get nativePlaybackChanges => _player.androidNativePlayingChanges;

  @override
  Stream<AndroidOnsetEvent> get nativeOnsets => _player.androidOnsets;

  @override
  Future<bool> setOnsetMarkers(
          int index, List<Duration> onsets, int generation) =>
      _player.androidSetOnsetMarkers(index, onsets, generation);

  @override
  Future<void> clearOnsetMarkers(int generation) =>
      _player.androidClearOnsetMarkers(generation);

  late final Stream<Duration> _wordPositionStream =
      _player.createPositionStream(
    minPeriod: const Duration(milliseconds: 16),
    maxPeriod: const Duration(milliseconds: 25),
  );

  @override
  Stream<PlaybackEvent> get playbackEventStream => _player.playbackEventStream;

  @override
  Stream<Duration> get positionStream => _wordPositionStream;

  @override
  Stream<int?> get currentIndexStream => _player.currentIndexStream;

  @override
  Stream<bool> get playingStream => _player.playingStream;

  @override
  Duration get position => _player.position;

  @override
  Duration get bufferedPosition => _player.bufferedPosition;

  @override
  int? get currentIndex => _player.playbackEvent.currentIndex;

  @override
  bool get playing => _player.playing;

  @override
  double get speed => _player.speed;

  @override
  ProcessingState get processingState => _player.processingState;

  @override
  Future<void> play() => _player.play();

  @override
  Future<void> pause() => _player.pause();

  @override
  Future<void> stop() => _player.stop();

  @override
  Future<void> setSpeed(double speed) => _player.setSpeed(speed);

  @override
  Future<void> setAudioSource(AudioSource source) =>
      _player.setAudioSource(source);

  @override
  Future<void> seek(Duration position, {int? index}) =>
      _player.seek(position, index: index);
}

class TtsAudioHandler extends BaseAudioHandler with SeekHandler {
  TtsAudioHandler({
    @visibleForTesting AudioPlayerController? player,
    // Only an explicitly injected non-JustAudio controller can use the test clock.
    @visibleForTesting bool? useNativeHighlightSnapshots,
    @visibleForTesting bool? sourceSeekUsesMillisecondPrecision,
    @visibleForTesting Duration Function()? monotonicNow,
    @visibleForTesting int? ciMaxQueuedAhead,
  })  : _player = player ?? JustAudioPlayerController(),
        _ciMaxQueuedAhead = ciMaxQueuedAhead ??
            (kDebugMode && const bool.fromEnvironment('JRI_EXPORT_TTS_WAV')
                ? const int.fromEnvironment('JRI_CI_MAX_QUEUED_AHEAD')
                : 0),
        _sourceSeekUsesMillisecondPrecision =
            sourceSeekUsesMillisecondPrecision ?? Platform.isAndroid,
        _monotonicNow = monotonicNow ?? _monotonicClock(),
        usesNativeHighlightSnapshots = useNativeHighlightSnapshots != false ||
            player == null ||
            player is JustAudioPlayerController {
    if (_ciMaxQueuedAhead < 0 || _ciMaxQueuedAhead > 2) {
      throw ArgumentError.value(_ciMaxQueuedAhead, 'ciMaxQueuedAhead');
    }
    _player.playbackEventStream.listen(_broadcastState);
  }

  final AudioPlayerController _player;
  final int _ciMaxQueuedAhead;
  Future<void> _ciAppendTail = Future<void>.value();
  String? _iosCiToken;
  int? _iosCiGeneration;
  int _iosCiEpoch = 0;
  final bool usesNativeHighlightSnapshots;
  final bool _sourceSeekUsesMillisecondPrecision;
  final Duration Function() _monotonicNow;
  // Ten milliseconds leaves part of the -30/+50 ms acoustic window for the
  // 25 ms sampling cadence and rendering; this is not an audio delay estimate.
  static const snapshotFreshnessBudget = Duration(milliseconds: 10);

  /// A paused position cannot go stale: pause, seek, speed and play changes
  /// all bump the snapshot revision, which rejects the read. Only a slow
  /// platform call needs a bound, so it is generous compared to playback.
  static const pausedSnapshotBudget = Duration(seconds: 1);
  static const _maxOutstandingSnapshots = 2;
  int _outstandingSnapshots = 0;
  bool _outstandingDiagnosticSnapshot = false;
  bool _snapshotSlotsBlocked = false;
  final _snapshotInvalidations = StreamController<bool>.broadcast(sync: true);
  final _snapshotAvailability = StreamController<void>.broadcast(sync: true);
  int _snapshotRevision = 0;
  int _snapshotRequest = 0;
  final Object _diagnosticSnapshotLane = Object();
  final Map<Object, int> _latestSnapshotRequestByLane = {};
  bool _snapshotDiagnosticsEnabled = false;
  final Map<String, int> _snapshotDiagnostics = {};
  final ListQueue<HighlightTraceEntry> _highlightTrace = ListQueue();
  final ValueNotifier<int> _highlightTraceLifecycle = ValueNotifier<int>(0);
  bool _highlightTraceEnabled = false;
  int _highlightTraceCapacity = 0;
  int _highlightTraceDropped = 0;
  int _highlightTraceSession = 0;
  int _highlightTraceEvent = 0;
  int _highlightTraceSequence = 0;
  int _pendingPositionOperations = 0;
  int _pendingSpeedOperations = 0;
  PlaybackEvent? _lastSnapshotPlaybackEvent;

  /// Enables aggregate, content-free counters for diagnosing snapshot failures.
  @visibleForTesting
  void enableSnapshotDiagnostics(bool enabled) {
    _snapshotDiagnosticsEnabled = enabled;
    _snapshotDiagnostics.clear();
  }

  @visibleForTesting
  Map<String, int> get snapshotDiagnostics =>
      Map.unmodifiable(_snapshotDiagnostics);

  /// Starts a fresh bounded trace. Records contain numeric offsets, not text.
  /// No trace is collected unless explicitly enabled. Enabling mid-request can
  /// omit that request's history, which is marked on its source emission.
  void enableHighlightTrace({int capacity = 2048}) {
    if (capacity < 1 || capacity > 10000) {
      throw RangeError.range(capacity, 1, 10000, 'capacity');
    }
    _highlightTraceSession++;
    _highlightTraceEnabled = true;
    _highlightTraceCapacity = capacity;
    _highlightTraceDropped = 0;
    _highlightTrace.clear();
    _highlightTraceLifecycle.value = _highlightTraceSession;
  }

  /// Stops collection without discarding the records already captured.
  void disableHighlightTrace() {
    _highlightTraceEnabled = false;
    _highlightTraceSession++;
    _highlightTraceLifecycle.value = _highlightTraceSession;
  }

  /// Trace lifecycle only; it does not carry snapshot or document data.
  Listenable get highlightTraceLifecycle => _highlightTraceLifecycle;

  bool get highlightTraceEnabled => _highlightTraceEnabled;
  int? get highlightTraceSession =>
      _highlightTraceEnabled ? _highlightTraceSession : null;

  HighlightTraceSnapshot get highlightTrace => HighlightTraceSnapshot(
        List.unmodifiable(_highlightTrace),
        _highlightTraceDropped,
        _highlightTraceEnabled,
      );

  _SourceTraceAttempt? _newTraceAttempt() => _highlightTraceEnabled
      ? _SourceTraceAttempt(++_highlightTraceEvent, _highlightTraceSession)
      : null;

  /// Records a content-free timeline/provider event on the handler's clock.
  /// A session mismatch is intentionally discarded, not attributed to a new run.
  void recordHighlightTrace({
    required String stage,
    int? eventId,
    int? session,
    int? requestId,
    int? generation,
    int? revision,
    String? reason,
    Duration? time,
    Duration? elapsed,
    Duration? position,
    int? index,
    bool? nativePlaying,
    int? rangeStart,
    int? rangeEnd,
    int? previousStart,
    int? previousEnd,
    bool? changed,
    bool? incomplete,
  }) {
    if (!_highlightTraceEnabled ||
        (session != null && session != _highlightTraceSession)) {
      return;
    }
    if (_highlightTrace.length == _highlightTraceCapacity) {
      _highlightTrace.removeFirst();
      _highlightTraceDropped++;
    }
    _highlightTrace.add(HighlightTraceEntry(
      sequence: ++_highlightTraceSequence,
      stage: stage,
      time: time ?? _monotonicNow(),
      eventId: eventId,
      requestId: requestId,
      generation: generation,
      revision: revision,
      reason: reason,
      elapsed: elapsed,
      position: position,
      index: index,
      nativePlaying: nativePlaying,
      rangeStart: rangeStart,
      rangeEnd: rangeEnd,
      previousStart: previousStart,
      previousEnd: previousEnd,
      changed: changed,
      incomplete: incomplete,
    ));
  }

  void _countSnapshotDiagnostic(String key) {
    if (_snapshotDiagnosticsEnabled) {
      _snapshotDiagnostics.update(key, (count) => count + 1, ifAbsent: () => 1);
    }
  }

  String _snapshotLaneName(Object lane) =>
      identical(lane, _diagnosticSnapshotLane) ? 'diagnostic' : 'source';

  // Onsets the source currently wants, by chunk, and those registered natively
  // for the current marker generation.
  List<List<Duration>> _desiredOnsets = const [];
  final Map<int, List<Duration>> _registeredOnsets = {};
  int _onsetGeneration = 0;
  // An onset handled natively before the last seek or source change describes
  // the old position, so it is dropped. Play and pause do not move it.
  DateTime _lastPositionJump = DateTime.fromMillisecondsSinceEpoch(0);

  Future<void> _seekPlayer(Duration position, {int? index}) {
    _lastPositionJump = DateTime.now();
    return _player.seek(position, index: index);
  }

  /// Registers each chunk's word onsets with the native player, which then
  /// reports reaching them. Only changed chunks are sent.
  void updateSourceOnsets(List<List<Duration>> onsets) {
    _desiredOnsets = List.unmodifiable(onsets);
    _flushOnsetMarkers();
  }

  void _flushOnsetMarkers() {
    final provider = _player;
    if (provider is! NativeOnsetProvider || _sourceInvalidated) return;
    final generation = _onsetGeneration;
    for (var index = 0; index < _desiredOnsets.length; index++) {
      final onsets = _desiredOnsets[index];
      if (onsets.isEmpty || listEquals(_registeredOnsets[index], onsets)) {
        continue;
      }
      _registeredOnsets[index] = onsets;
      unawaited((provider as NativeOnsetProvider)
          .setOnsetMarkers(index, onsets, generation)
          .then((registered) {
        if (!registered && generation == _onsetGeneration) {
          _registeredOnsets.remove(index);
        }
      }));
    }
  }

  void _resetOnsetMarkers() {
    _lastPositionJump = DateTime.now();
    _registeredOnsets.clear();
    final generation = ++_onsetGeneration;
    final provider = _player;
    if (provider is NativeOnsetProvider) {
      unawaited(
          (provider as NativeOnsetProvider).clearOnsetMarkers(generation));
    }
  }

  void _invalidateNativeSnapshot({bool clearHighlight = false}) {
    _countSnapshotDiagnostic('invalidations');
    _snapshotRevision++;
    _snapshotInvalidations.add(clearHighlight);
  }

  bool _isCurrentSnapshot(_SnapshotResult result,
      {required String stage,
      void Function()? onLate,
      void Function(String)? onFailure,
      _SourceTraceAttempt? trace}) {
    String? reason;
    final elapsed = _monotonicNow() - result.started;
    final pausedThroughout =
        result.pausedAtStart && !result.snapshot.isPlaying && !_player.playing;
    final budget =
        pausedThroughout ? pausedSnapshotBudget : snapshotFreshnessBudget;
    if (elapsed.isNegative || elapsed > budget) {
      reason = 'expired';
      final prefix = '${_snapshotLaneName(result.lane)}.expired';
      _countSnapshotDiagnostic('$prefix.$stage');
      if (elapsed.isNegative) {
        _countSnapshotDiagnostic('$prefix.negative_clock');
      } else {
        if (_snapshotDiagnosticsEnabled) {
          final key = '$prefix.max_us';
          final previous = _snapshotDiagnostics[key] ?? 0;
          if (elapsed.inMicroseconds > previous) {
            _snapshotDiagnostics[key] = elapsed.inMicroseconds;
          }
        }
        onLate?.call();
      }
    } else if (_sourceInvalidated) {
      reason = 'source_invalidated';
    } else if (_player.processingState != ProcessingState.ready) {
      reason = 'not_ready';
    } else if (_pendingPositionOperations != 0 ||
        _pendingSpeedOperations != 0) {
      reason = 'operation_pending';
    } else if (result.generation != _sourceGeneration) {
      reason = 'source_changed';
    } else if (result.revision != _snapshotRevision) {
      reason = 'revision_changed';
    } else if (result.request != _latestSnapshotRequestByLane[result.lane]) {
      reason = 'superseded';
    }
    if (trace != null) {
      trace.reason = reason;
      recordHighlightTrace(
        stage: '${stage}_check',
        eventId: trace.id,
        session: trace.session,
        requestId: result.request,
        generation: result.generation,
        revision: result.revision,
        time: result.started + elapsed,
        elapsed: elapsed,
        reason: reason ?? 'accepted',
      );
    }
    if (reason != null) {
      onFailure?.call(reason);
      _countSnapshotDiagnostic('${_snapshotLaneName(result.lane)}.$reason');
      return false;
    }
    return true;
  }

  /// Reads an actual native snapshot for CI playback proof without extrapolation.
  @visibleForTesting
  Future<NativePositionSnapshot?> readNativePlaybackSnapshotForCi() async {
    if (!kDebugMode) throw StateError('Native CI snapshot is debug only');
    final result = await _readNativePositionSnapshot(_diagnosticSnapshotLane);
    if (result == null || !_isCurrentSnapshot(result, stage: 'delivery')) {
      return null;
    }
    return result.snapshot;
  }

  /// A null result means that no current, ready native position is available.
  /// Overlapping diagnostic reads fail closed while an earlier native call is
  /// outstanding, including after its timeout.
  Future<SourcePositionSnapshot?> readSourcePositionSnapshot() async {
    final result = await _readNativePositionSnapshot(_diagnosticSnapshotLane);
    if (result == null || !_isCurrentSnapshot(result, stage: 'delivery')) {
      return null;
    }
    return (position: result.snapshot.position, index: result.snapshot.index);
  }

  Future<_SnapshotResult?> _readNativePositionSnapshot(Object lane,
      {void Function()? onLate,
      void Function()? onSlotLimit,
      void Function(String)? onFailure,
      _SourceTraceAttempt? trace}) async {
    final provider = _player;
    final laneName = _snapshotLaneName(lane);
    _SnapshotResult? fail(String reason) {
      onFailure?.call(reason);
      if (trace != null) trace.reason = reason;
      _countSnapshotDiagnostic('$laneName.$reason');
      return null;
    }

    if (!usesNativeHighlightSnapshots ||
        provider is! NativePositionSnapshotProvider) {
      return fail('unsupported');
    }
    if (_sourceInvalidated) {
      return fail('source_invalidated');
    }
    if (_player.processingState != ProcessingState.ready) {
      return fail('not_ready');
    }
    if (_pendingPositionOperations != 0 || _pendingSpeedOperations != 0) {
      return fail('operation_pending');
    }
    final isDiagnostic = identical(lane, _diagnosticSnapshotLane);
    // Diagnostics may not occupy both native slots and starve source sampling.
    if (isDiagnostic && _outstandingDiagnosticSnapshot) {
      return fail('slot_limit');
    }
    if (_outstandingSnapshots >= _maxOutstandingSnapshots) {
      _snapshotSlotsBlocked = true;
      onSlotLimit?.call();
      return fail('slot_limit');
    }
    final revision = _snapshotRevision;
    final generation = _sourceGeneration;
    final request = ++_snapshotRequest;
    _latestSnapshotRequestByLane[lane] = request;
    final started = _monotonicNow();
    final pausedAtStart = !_player.playing;
    if (trace != null) {
      trace.request = request;
      trace.generation = generation;
      trace.revision = revision;
      recordHighlightTrace(
        stage: 'request_start',
        eventId: trace.id,
        session: trace.session,
        requestId: request,
        generation: generation,
        revision: revision,
        time: started,
      );
    }
    _outstandingSnapshots++;
    if (isDiagnostic) _outstandingDiagnosticSnapshot = true;
    late final Future<NativePositionSnapshot?> pending;
    try {
      pending =
          (provider as NativePositionSnapshotProvider).nativePositionSnapshot();
    } catch (_) {
      _outstandingSnapshots--;
      if (isDiagnostic) _outstandingDiagnosticSnapshot = false;
      return fail('provider_error');
    }
    // Timed-out platform calls cannot be cancelled. Keep their slots until the
    // underlying call actually completes, including across source replacement.
    var timedOut = false;
    void releaseSlot() {
      _outstandingSnapshots--;
      if (isDiagnostic) _outstandingDiagnosticSnapshot = false;
      final wake =
          _snapshotSlotsBlocked || (timedOut && _outstandingSnapshots == 0);
      _snapshotSlotsBlocked = false;
      if (wake) _snapshotAvailability.add(null);
    }

    unawaited(pending.then<void>((_) {
      releaseSlot();
    }, onError: (Object _, StackTrace __) {
      releaseSlot();
    }));
    try {
      final snapshot = await pending.timeout(
          pausedAtStart ? pausedSnapshotBudget : snapshotFreshnessBudget,
          onTimeout: () {
        timedOut = true;
        onLate?.call();
        onFailure?.call('timeout');
        if (trace != null) trace.reason = 'timeout';
        _countSnapshotDiagnostic('$laneName.timeout');
        return null;
      });
      if (snapshot == null) {
        if (!timedOut) return fail('native_unavailable');
        return null;
      }
      final result = (
        snapshot: snapshot,
        started: started,
        revision: revision,
        generation: generation,
        request: request,
        lane: lane,
        pausedAtStart: pausedAtStart,
      );
      return _isCurrentSnapshot(result,
              stage: 'read', onLate: onLate, onFailure: onFailure, trace: trace)
          ? result
          : null;
    } catch (_) {
      return fail('provider_error');
    }
  }

  /// Poll only while playing; state changes request a fresh, bounded snapshot.
  Stream<SourcePositionSnapshot?> sourcePositionSnapshots() =>
      sourcePositionEvents().map((event) => event.snapshot);

  /// The same source stream, carrying diagnostic identity to its consumer.
  /// When [frameTicks] is supplied, false ticks request active samples; true
  /// ticks invalidate pending work and request a lifecycle refresh. [canSample]
  /// prevents both requests and delivery while the app is backgrounded.
  /// A bounded retry remains available if frame ticks stop after a failed read.
  /// [onNativePlaybackWake] carries no position; it only wakes the frame driver.
  Stream<SourcePositionEvent> sourcePositionEvents({
    Stream<bool>? frameTicks,
    bool Function()? canSample,
    void Function()? onNativePlaybackWake,
  }) {
    if (!supportsSourceFrameSnapshots) {
      final trace = _newTraceAttempt();
      if (trace != null) {
        recordHighlightTrace(
          stage: 'source_emission',
          eventId: trace.id,
          session: trace.session,
          reason: 'unsupported',
          generation: _sourceGeneration,
          revision: _snapshotRevision,
        );
      }
      return Stream.value(SourcePositionEvent(null, trace?.id, trace?.session));
    }
    late StreamController<SourcePositionEvent> controller;
    final snapshotLane = Object();
    StreamSubscription<bool>? invalidations;
    StreamSubscription<bool>? frameSubscription;
    StreamSubscription<void>? availability;
    StreamSubscription<void>? nativeChanges;
    StreamSubscription<bool>? playingChanges;
    StreamSubscription<AndroidOnsetEvent>? onsets;
    // The latest native onset this epoch; a polled sample read before it
    // arrived must not move the highlight back.
    SourcePositionSnapshot? onsetFloor;
    Timer? timer;
    Timer? retryTimer;
    bool? nativePlaying;
    var unavailable = true;
    var cancelled = false;
    var inFlight = false;
    var refreshPending = false;
    var frameRefreshPending = false;
    var slotBlocked = false;
    var epoch = 0;
    // After a pause, native reads that were stuck during the stop can leave the
    // highlight behind the frozen position. The paused position is exact, so
    // catch up quickly a bounded number of times instead of waiting a second.
    // Only a playing-to-paused transition qualifies; a stream that starts
    // while paused keeps the one-second ceiling.
    const quickPausedRetryLimit = 20;
    var quickPausedRetries = 0;
    var wasPlaying = false;
    late Future<void> Function() sample;

    void emit(SourcePositionSnapshot? snapshot, _SourceTraceAttempt? trace,
        {String? reason, bool? nativePlaying, Duration? elapsed}) {
      if (snapshot == null) _countSnapshotDiagnostic('source.emitted_null');
      if (_highlightTraceEnabled &&
          (trace == null || trace.session != _highlightTraceSession)) {
        trace = _newTraceAttempt();
        reason = 'trace_started_mid_request';
      }
      if (trace != null) {
        recordHighlightTrace(
          stage: 'source_emission',
          eventId: trace.id,
          session: trace.session,
          requestId: trace.request,
          generation: trace.generation ?? _sourceGeneration,
          revision: trace.revision ?? _snapshotRevision,
          reason: reason ?? trace.reason ?? 'accepted',
          position: snapshot?.position,
          index: snapshot?.index,
          nativePlaying: nativePlaying,
          elapsed: elapsed,
        );
      }
      controller.add(SourcePositionEvent(snapshot, trace?.id, trace?.session,
          nativePlaying: nativePlaying));
    }

    void scheduleRetry({bool afterLateActiveSample = false}) {
      if (cancelled ||
          retryTimer != null ||
          _sourceInvalidated ||
          _highlightStopped ||
          !(canSample?.call() ?? true) ||
          _player.processingState != ProcessingState.ready) {
        return;
      }
      if (_player.playing && nativePlaying == false) return;
      final interval = _player.playing
          ? (afterLateActiveSample || frameTicks != null
              ? const Duration(milliseconds: 25)
              : const Duration(milliseconds: 250))
          : (quickPausedRetries-- > 0
              ? const Duration(milliseconds: 50)
              : const Duration(seconds: 1));
      retryTimer = Timer(interval, () {
        retryTimer = null;
        unawaited(sample());
      });
    }

    void updateTimer() {
      final shouldPoll = frameTicks == null &&
          nativePlaying == true &&
          _player.playing &&
          _player.processingState == ProcessingState.ready;
      if (!shouldPoll) {
        timer?.cancel();
        timer = null;
      } else {
        timer ??= Timer.periodic(
            const Duration(milliseconds: 25), (_) => unawaited(sample()));
      }
    }

    sample = () async {
      if (cancelled || _highlightStopped || !(canSample?.call() ?? true)) {
        return;
      }
      if (inFlight) {
        if (frameTicks == null) refreshPending = true;
        return;
      }
      if (slotBlocked) return;
      inFlight = true;
      final requestEpoch = epoch;
      final trace = _newTraceAttempt();
      var wasLate = false;
      var hitSlotLimit = false;
      String? failureReason;
      void markLate() => wasLate = true;
      void markFailure(String reason) => failureReason = reason;
      final result = await _readNativePositionSnapshot(snapshotLane,
          onLate: markLate,
          onSlotLimit: () => hitSlotLimit = true,
          onFailure: markFailure,
          trace: trace);
      inFlight = false;
      if (!cancelled && requestEpoch == epoch && (canSample?.call() ?? true)) {
        final snapshot = result != null &&
                _isCurrentSnapshot(result,
                    stage: 'delivery',
                    onLate: markLate,
                    onFailure: markFailure,
                    trace: trace)
            ? result.snapshot
            : null;
        final retryLateActive = wasLate && nativePlaying == true;
        nativePlaying = snapshot?.isPlaying;
        unavailable = snapshot == null;
        updateTimer();
        if (snapshot == null) {
          _countSnapshotDiagnostic('source.unavailable');
          var unavailableTrace = trace;
          var incomplete = false;
          if (_highlightTraceEnabled &&
              (unavailableTrace == null ||
                  unavailableTrace.session != _highlightTraceSession)) {
            unavailableTrace = _newTraceAttempt();
            incomplete = true;
          }
          if (unavailableTrace != null) {
            recordHighlightTrace(
              stage: 'source_unavailable',
              eventId: unavailableTrace.id,
              session: unavailableTrace.session,
              requestId: unavailableTrace.request,
              generation: unavailableTrace.generation ?? _sourceGeneration,
              revision: unavailableTrace.revision ?? _snapshotRevision,
              reason: failureReason ?? 'unavailable',
              incomplete: incomplete,
            );
          }
          if (hitSlotLimit &&
              _outstandingSnapshots >= _maxOutstandingSnapshots) {
            slotBlocked = true;
          }
        } else if (onsetFloor != null &&
            (snapshot.index < onsetFloor!.index ||
                (snapshot.index == onsetFloor!.index &&
                    snapshot.position < onsetFloor!.position))) {
          _countSnapshotDiagnostic('source.older_than_onset');
          if (trace != null) {
            recordHighlightTrace(
              stage: 'source_discarded',
              eventId: trace.id,
              session: trace.session,
              requestId: trace.request,
              generation: trace.generation,
              revision: trace.revision,
              reason: 'older_than_onset',
            );
          }
        } else {
          _countSnapshotDiagnostic('source.accepted');
          emit((position: snapshot.position, index: snapshot.index), trace,
              nativePlaying: snapshot.isPlaying);
        }
        if (snapshot == null) {
          // Retry one late active sample at the normal polling cadence.
          // A further failure backs off because nativePlaying is now unknown.
          scheduleRetry(afterLateActiveSample: retryLateActive);
        } else {
          retryTimer?.cancel();
          retryTimer = null;
        }
      } else if (trace != null) {
        recordHighlightTrace(
          stage: 'source_discarded',
          eventId: trace.id,
          session: trace.session,
          requestId: trace.request,
          generation: trace.generation,
          revision: trace.revision,
          reason: cancelled
              ? 'cancelled'
              : (!(canSample?.call() ?? true) ? 'background' : 'invalidated'),
        );
      }
      final refreshFrame = !cancelled &&
          frameRefreshPending &&
          !_sourceInvalidated &&
          !_highlightStopped &&
          (canSample?.call() ?? true) &&
          _player.playing &&
          nativePlaying != false &&
          _player.processingState == ProcessingState.ready;
      frameRefreshPending = false;
      if (!cancelled && (refreshPending || refreshFrame)) {
        refreshPending = false;
        unawaited(sample());
      }
    };

    controller = StreamController<SourcePositionEvent>(
      sync: true,
      onListen: () {
        invalidations = _snapshotInvalidations.stream.listen((clearHighlight) {
          epoch++;
          onsetFloor = null;
          frameRefreshPending = false;
          if (_player.playing) {
            wasPlaying = true;
          } else if (wasPlaying) {
            wasPlaying = false;
            quickPausedRetries = quickPausedRetryLimit;
          }
          if (!cancelled) {
            nativePlaying = null;
            unavailable = true;
            retryTimer?.cancel();
            retryTimer = null;
            _countSnapshotDiagnostic('source.invalidated');
            if (clearHighlight) {
              emit(null, _newTraceAttempt(), reason: 'invalidated');
            }
            updateTimer();
            if (inFlight) refreshPending = true;
            unawaited(sample());
          }
        });
        availability = _snapshotAvailability.stream.listen((_) {
          slotBlocked = false;
          if (!cancelled && !inFlight && unavailable) scheduleRetry();
        });
        frameSubscription = frameTicks?.listen((force) {
          if (!(canSample?.call() ?? true)) return;
          if (force) {
            frameRefreshPending = false;
            retryTimer?.cancel();
            retryTimer = null;
            epoch++;
            onsetFloor = null;
            nativePlaying = null;
            if (inFlight) refreshPending = true;
            unawaited(sample());
          } else if (_player.playing &&
              nativePlaying != false &&
              _player.processingState == ProcessingState.ready) {
            retryTimer?.cancel();
            retryTimer = null;
            if (inFlight) {
              frameRefreshPending = true;
            } else {
              unawaited(sample());
            }
          }
        });
        final provider = _player;
        if (provider is NativePlaybackSignalProvider) {
          nativeChanges = (provider as NativePlaybackSignalProvider)
              .nativePlaybackChanges
              .listen((_) {
            _countSnapshotDiagnostic('native_playing_changes');
            _invalidateNativeSnapshot();
            onNativePlaybackWake?.call();
          });
        }
        playingChanges = _player.playingStream.listen((_) {
          _countSnapshotDiagnostic('playing_changes');
          _invalidateNativeSnapshot();
        });
        if (provider is NativeOnsetProvider) {
          onsets =
              (provider as NativeOnsetProvider).nativeOnsets.listen((event) {
            // Delivery latency on the device wall clock, native handler to here.
            final received = DateTime.now();
            if (cancelled ||
                event.generation != _onsetGeneration ||
                !event.isPlaying ||
                event.wallTime.isBefore(_lastPositionJump) ||
                _highlightStopped ||
                _sourceInvalidated ||
                !(canSample?.call() ?? true) ||
                _player.processingState != ProcessingState.ready) {
              // A pause or speed change in progress does not move the audio,
              // so an onset reached before it took effect still counts.
              _countSnapshotDiagnostic('source.onset_dropped');
              return;
            }
            final snapshot = (position: event.position, index: event.index);
            final floor = onsetFloor;
            if (floor != null &&
                (snapshot.index < floor.index ||
                    (snapshot.index == floor.index &&
                        snapshot.position < floor.position))) {
              return;
            }
            onsetFloor = snapshot;
            final trace = _newTraceAttempt();
            if (trace != null) {
              trace.generation = _sourceGeneration;
              trace.revision = _snapshotRevision;
              recordHighlightTrace(
                stage: 'native_onset',
                eventId: trace.id,
                session: trace.session,
                position: event.onset,
                index: event.markerIndex,
                elapsed: received.difference(event.wallTime),
              );
            }
            _countSnapshotDiagnostic('source.onset');
            emit(snapshot, trace,
                nativePlaying: true,
                elapsed: received.difference(event.wallTime));
          });
        }
        updateTimer();
        unawaited(sample());
      },
      onCancel: () async {
        cancelled = true;
        epoch++;
        _latestSnapshotRequestByLane.remove(snapshotLane);
        timer?.cancel();
        retryTimer?.cancel();
        await invalidations?.cancel();
        await frameSubscription?.cancel();
        await availability?.cancel();
        await nativeChanges?.cancel();
        await playingChanges?.cancel();
        await onsets?.cancel();
      },
    );
    return controller.stream;
  }

  MediaItem? _currentItem;
  ConcatenatingAudioSource? _activePlaylist;
  final _queueChanges = StreamController<void>.broadcast(sync: true);
  final _userStopRequests = StreamController<void>.broadcast(sync: true);
  final _playbackIntentChanges = StreamController<bool>.broadcast(sync: true);

  Stream<void> get userStopRequests => _userStopRequests.stream;
  Stream<bool> get playbackIntentChanges => _playbackIntentChanges.stream;
  bool _playbackDesired = true;
  int _sourceGeneration = 0;
  ({int generation, int firstChunk, String message})? _queueFailure;

  /// Identity of the current source; callers must capture it when starting a queue.
  int get queueGeneration => _sourceGeneration;

  @visibleForTesting
  int get queuePositionRevisionForCi => _positionIntentRevision;

  bool isCurrentQueueGeneration(int generation) =>
      generation == _sourceGeneration &&
      !_sourceInvalidated &&
      _activePlaylist != null;

  /// Reads a queued local file for CI inspection. This is not playback proof.
  /// The caller must separately confirm native playback of this exact item.
  @visibleForTesting
  Future<Uint8List> readQueueWavForCi({
    required int generation,
    required int index,
    Future<Uint8List> Function(File)? readForTesting,
  }) async {
    if (!kDebugMode) throw StateError('Queue WAV inspection is debug only');
    final playlist = _activePlaylist;
    if (!isCurrentQueueGeneration(generation) ||
        playlist == null ||
        index < 0 ||
        index >= playlist.children.length) {
      throw StateError('Queue WAV source is not current');
    }
    final source = playlist.children[index];
    if (source is! UriAudioSource || source.uri.scheme != 'file') {
      throw StateError('Queue WAV must be a local file source');
    }
    final file = File.fromUri(source.uri);
    final data = await (readForTesting?.call(file) ?? file.readAsBytes());
    if (!isCurrentQueueGeneration(generation) ||
        !identical(_activePlaylist, playlist) ||
        index >= playlist.children.length ||
        !identical(playlist.children[index], source)) {
      throw StateError('Queue WAV source changed during read');
    }
    return Uint8List.fromList(data).asUnmodifiableView();
  }

  /// Wake seeks for the failed and later chunks, but never poison a replacement queue.
  void failWordChunksFrom(int firstChunk,
      {required int generation, required String message}) {
    if (firstChunk < 0 || !isCurrentQueueGeneration(generation)) return;
    final old = _queueFailure;
    if (old == null ||
        old.generation != generation ||
        firstChunk < old.firstChunk) {
      _queueFailure =
          (generation: generation, firstChunk: firstChunk, message: message);
    }
    _queueChanges.add(null);
  }

  bool _wordChunkFailed(int index) {
    final failure = _queueFailure;
    return failure != null &&
        failure.generation == _sourceGeneration &&
        index >= failure.firstChunk;
  }

  // Playback events invalidate snapshots but are not necessarily new commands.
  int _positionIntentRevision = 0;
  bool _sourceInvalidated = false;
  bool _highlightStopped = false;
  int _consecutiveStops = 0;
  Future<void> _sourceSetup = Future<void>.value();
  Future<void> _positionOperations = Future<void>.value();
  Future<void> _speedOperations = Future<void>.value();
  double _desiredSpeed = 1.0;
  int _speedRevision = 0;
  // A user change after invalidation supersedes a captured startup speed.
  bool _speedOverridePending = false;

  Future<T> _queuePosition<T>(Future<T> Function() action,
      {bool changesPositionIntent = true}) {
    if (changesPositionIntent) _positionIntentRevision++;
    _pendingPositionOperations++;
    final next = _positionOperations.then((_) async {
      try {
        return await action();
      } finally {
        _pendingPositionOperations--;
        _invalidateNativeSnapshot();
      }
    });
    _positionOperations =
        next.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return next;
  }

  Future<void> _directPositionOperation(Future<void> Function() action) async {
    _positionIntentRevision++;
    _pendingPositionOperations++;
    _invalidateNativeSnapshot();
    try {
      await action();
    } finally {
      _pendingPositionOperations--;
      _invalidateNativeSnapshot();
    }
  }

  bool get playbackDesired => _playbackDesired;
  bool get isSourceReady => !_sourceInvalidated;
  bool get supportsSourceFrameSnapshots =>
      _player is NativePositionSnapshotProvider &&
      !(_player is JustAudioPlayerController && !Platform.isAndroid);
  bool get canPollSourceOnFrame =>
      _player.playing &&
      _player.processingState == ProcessingState.ready &&
      !_sourceInvalidated &&
      !_highlightStopped;

  void resetStopSequence() => _consecutiveStops = 0;

  void invalidatePendingSource() {
    _highlightStopped = true;
    _invalidateNativeSnapshot(clearHighlight: true);
    _sourceGeneration++;
    _resetOnsetMarkers();
    _sourceInvalidated = true;
    _queueFailure = null;
    _queueChanges.add(null);
    _speedOverridePending = false;
    setPlaybackDesired(false, notify: false);
  }

  void setPlaybackDesired(bool desired, {bool notify = true}) {
    final changed = _playbackDesired != desired;
    if (changed) {
      _positionIntentRevision++;
      _invalidateNativeSnapshot();
    }
    _playbackDesired = desired;
    if (changed && notify) _playbackIntentChanges.add(desired);
    if (!desired && _player.playing) {
      unawaited(_player.pause().catchError((Object error) {
        debugPrint('Immediate playback pause failed: $error');
      }));
    }
  }

  Future<Duration> playPcm(
    Uint8List pcmBytes,
    int sampleRate, {
    double speed = 1.0,
  }) async {
    if (pcmBytes.isEmpty || sampleRate <= 0) {
      return Duration.zero;
    }

    final wavBytes = _buildWavBytes(pcmBytes, sampleRate);
    final source = _MemoryAudioSource(wavBytes);
    final duration = Duration(
      milliseconds: (pcmBytes.length / 2 / sampleRate * 1000).round(),
    );
    await _playSource(
      source,
      id: 'memory://just-read-it/tts-${DateTime.now().microsecondsSinceEpoch}.wav',
      startupDuration: duration,
      mediaDuration: duration,
      speed: speed,
      playbackExportBytes: wavBytes,
    );
    return duration;
  }

  Future<Duration> playFile(
    File file, {
    required Duration duration,
    double speed = 1.0,
  }) async {
    await _playSource(
      AudioSource.uri(file.uri),
      id: file.uri.toString(),
      startupDuration: duration,
      mediaDuration: duration,
      speed: speed,
      playbackExportFile: file,
    );
    return duration;
  }

  Future<Duration> playFileQueue(
    File file, {
    required Duration duration,
    required Duration? totalDuration,
    double speed = 1.0,
  }) async {
    final playlist = ConcatenatingAudioSource(
      children: [AudioSource.uri(file.uri)],
      useLazyPreparation: false,
    );
    await _playSource(
      playlist,
      id: file.uri.toString(),
      startupDuration: duration,
      mediaDuration: totalDuration,
      speed: speed,
      playbackExportFile: file,
    );
    return duration;
  }

  Future<bool> _waitForCiQueueCapacity(
      ConcatenatingAudioSource playlist, int generation) async {
    if (_ciMaxQueuedAhead == 0) return true;
    final ready = Completer<bool>();
    void check() {
      if (ready.isCompleted) return;
      if (generation != _sourceGeneration ||
          _sourceInvalidated ||
          !identical(_activePlaylist, playlist)) {
        ready.complete(false);
        return;
      }
      final index = _player.currentIndex;
      if (index != null &&
          index >= 0 &&
          index < playlist.children.length &&
          playlist.children.length - index - 1 < _ciMaxQueuedAhead) {
        ready.complete(true);
      }
    }

    final changes = _queueChanges.stream.listen((_) => check());
    final indices = _player.currentIndexStream.listen((_) => check(),
        onError: (Object error, StackTrace stack) {
      if (!ready.isCompleted) ready.completeError(error, stack);
    });
    check();
    try {
      return await ready.future.timeout(const Duration(minutes: 2));
    } finally {
      await changes.cancel();
      await indices.cancel();
    }
  }

  Future<void> appendFileToQueue(File file) async {
    final playlist = _activePlaylist;
    final generation = _sourceGeneration;
    if (playlist == null) return;
    Completer<void>? turn;
    if (_ciMaxQueuedAhead > 0) {
      final previous = _ciAppendTail;
      turn = Completer<void>();
      _ciAppendTail = turn.future;
      await previous;
    }
    try {
      if (_ciMaxQueuedAhead > 0) {
        if (!await _waitForCiQueueCapacity(playlist, generation)) return;
        if (!isCurrentQueueGeneration(generation) ||
            !identical(_activePlaylist, playlist)) {
          return;
        }
      }
      await playlist.add(AudioSource.uri(file.uri));
      if (generation != _sourceGeneration) return;
      debugPrint(
          'JRI_PLAYLIST_CHUNK_APPENDED count=${playlist.children.length}');
      // Timings can arrive before their item exists natively.
      _flushOnsetMarkers();
      // A buffer-gap seek runs in this queue, after an in-flight CI rewind.
      await _queuePosition(() async {
        if (_playbackDesired &&
            generation == _sourceGeneration &&
            identical(_activePlaylist, playlist) &&
            _player.processingState == ProcessingState.completed &&
            _player.currentIndex != null) {
          await _seekPlayer(Duration.zero, index: playlist.children.length - 1);
          if (!await _synchronizePlaybackSpeed(generation)) return;
          if (_playbackDesired &&
              generation == _sourceGeneration &&
              identical(_activePlaylist, playlist)) {
            unawaited(_player.play());
            debugPrint(
              'JRI_PLAYLIST_RESUMED_AFTER_BUFFER_GAP index=${playlist.children.length - 1}',
            );
          }
        }
      }, changesPositionIntent: false);
      _queueChanges.add(null);
    } finally {
      turn?.complete();
    }
  }

  Future<void> _playSource(
    AudioSource source, {
    required String id,
    required Duration startupDuration,
    required Duration? mediaDuration,
    required double speed,
    Uint8List? playbackExportBytes,
    File? playbackExportFile,
  }) async {
    _highlightStopped = true;
    _invalidateNativeSnapshot(clearHighlight: true);
    final generation = ++_sourceGeneration;
    _resetOnsetMarkers();
    _queueFailure = null;
    _queueChanges.add(null);
    if (!_speedOverridePending) {
      _desiredSpeed = speed.clamp(0.5, 3.0).toDouble();
    }
    _sourceInvalidated = true;
    final setup = _sourceSetup.then((_) async {
      await _positionOperations;
      if (generation != _sourceGeneration) return;
      _activePlaylist = source is ConcatenatingAudioSource ? source : null;
      resetStopSequence();
      _queueChanges.add(null);
      _currentItem = MediaItem(
        id: id,
        album: 'Just Read It',
        title: 'Read-Aloud Playback',
        duration: mediaDuration,
      );
      mediaItem.add(_currentItem);

      await _player.stop();
      if (generation != _sourceGeneration) return;
      await _applyDesiredSpeed(generation: generation);
      if (generation != _sourceGeneration) return;
      await _player.setAudioSource(source);
      if (generation != _sourceGeneration) return;
      if (!await _synchronizePlaybackSpeed(generation)) return;
      _sourceInvalidated = false;
      _highlightStopped = false;
      _invalidateNativeSnapshot();
      _flushOnsetMarkers();
      _speedOverridePending = false;
      if (_playbackDesired) unawaited(_player.play());
    });
    _sourceSetup = setup.catchError((Object _) {});
    await setup;
    if (generation != _sourceGeneration) return;
    if (_playbackDesired) {
      await _waitForNativePlaybackStarted(startupDuration, generation);
    }
    if (generation != _sourceGeneration) return;
    await _exportPlaybackAudioIfRequested(
      sourceFile: playbackExportFile,
      sourceBytes: playbackExportBytes,
    );
  }

  Future<void> _waitForNativePlaybackStarted(
      Duration duration, int generation) async {
    final requiredProgress = duration < const Duration(seconds: 1)
        ? const Duration(milliseconds: 100)
        : const Duration(milliseconds: 500);
    final deadline = DateTime.now().add(const Duration(seconds: 15));
    while (DateTime.now().isBefore(deadline)) {
      if (!_playbackDesired || generation != _sourceGeneration) return;
      if (_player.playing && _player.position >= requiredProgress) {
        debugPrint(
          'JRI_PLAYBACK_STARTED position=${_player.position.inMilliseconds}ms '
          'speed=${_player.speed}',
        );
        return;
      }
      if (_player.processingState == ProcessingState.completed &&
          _player.position > Duration.zero) {
        debugPrint(
          'JRI_PLAYBACK_COMPLETED position=${_player.position.inMilliseconds}ms '
          'speed=${_player.speed}',
        );
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    throw StateError(
      'Native playback did not advance beyond '
      '${requiredProgress.inMilliseconds}ms.',
    );
  }

  Future<void> _exportPlaybackAudioIfRequested({
    File? sourceFile,
    Uint8List? sourceBytes,
  }) async {
    const shouldExport = bool.fromEnvironment('JRI_EXPORT_TTS_WAV');
    if (!shouldExport) return;
    final cacheDir = await getTemporaryDirectory();
    final file = File('${cacheDir.path}/just_read_it_playback_sample.wav');
    if (sourceFile != null) {
      await sourceFile.copy(file.path);
    } else if (sourceBytes != null) {
      await file.writeAsBytes(sourceBytes, flush: true);
    } else {
      throw StateError('No playback audio source available to export.');
    }
    debugPrint('JRI_PLAYBACK_WAV_PATH=${file.path}');
    debugPrint('JRI_PLAYBACK_WAV_READY');
  }

  /// Rewinds only the selected current queue item through native iOS CI proof.
  Future<bool> seekIosCiItem(String token, int index,
      {required int generation, bool Function()? isCancelled}) {
    final provider = _player;
    final playlist = _activePlaylist;
    if (provider is! IosCiIndexedSeekProvider) {
      throw UnsupportedError('Indexed iOS CI rewind is unavailable');
    }
    if (playlist == null ||
        !isCurrentQueueGeneration(generation) ||
        index < 0 ||
        index >= playlist.children.length ||
        provider.currentIndex != index) {
      return Future.value(false);
    }
    final source = playlist.children[index];
    if (source is! UriAudioSource || source.uri.scheme != 'file') {
      return Future.value(false);
    }
    _highlightStopped = false;
    _invalidateNativeSnapshot(clearHighlight: true);
    final speedRevision = _speedRevision;
    final speedPending = _pendingSpeedOperations != 0;
    final intent = ++_positionIntentRevision;
    bool current() =>
        isCurrentQueueGeneration(generation) &&
        identical(_activePlaylist, playlist) &&
        index < playlist.children.length &&
        identical(playlist.children[index], source) &&
        provider.currentIndex == index &&
        intent == _positionIntentRevision &&
        speedRevision == _speedRevision &&
        _pendingSpeedOperations == 0 &&
        !provider.playing &&
        !(isCancelled?.call() ?? false);
    return _queuePosition(() async {
      if (!current() ||
          speedPending ||
          provider.processingState != ProcessingState.ready) {
        return false;
      }
      var playbackChanged = false;
      var itemChanged = false;
      final playing = provider.playingStream.listen((value) {
        if (value) playbackChanged = true;
      }, onError: (Object _, StackTrace __) {
        playbackChanged = true;
      });
      final indices = provider.currentIndexStream.listen((value) {
        if (value != index) itemChanged = true;
      }, onError: (Object _, StackTrace __) {
        itemChanged = true;
      });
      try {
        await (provider as IosCiIndexedSeekProvider)
            .iosCiSeekItem(token, index);
      } finally {
        await playing.cancel();
        await indices.cancel();
      }
      return current() && !playbackChanged && !itemChanged;
    }, changesPositionIntent: false);
  }

  /// Cancels the matching in-flight indexed rewind without waiting on the queue.
  Future<bool> cancelIosCiItem(String token) {
    final provider = _player;
    if (provider is! IosCiIndexedSeekProvider) {
      throw UnsupportedError('Indexed iOS CI rewind is unavailable');
    }
    _positionIntentRevision++;
    return (provider as IosCiIndexedSeekProvider).iosCiCancelSeekItem(token);
  }

  /// Explicit debug-only CI rewind; ordinary seek operations are unchanged.
  Future<bool> seekIosCiFirstItem(String token,
      {bool Function()? isCancelled}) {
    final provider = _player;
    if (provider is! IosCiPositionProvider) {
      throw UnsupportedError('iOS CI rewind is unavailable');
    }
    _highlightStopped = false;
    _invalidateNativeSnapshot(clearHighlight: true);
    final generation = _sourceGeneration;
    final speedRevision = _speedRevision;
    final speedPending = _pendingSpeedOperations != 0;
    final intent = ++_positionIntentRevision;
    return _queuePosition(() async {
      if (_sourceInvalidated ||
          generation != _sourceGeneration ||
          intent != _positionIntentRevision ||
          speedPending ||
          speedRevision != _speedRevision ||
          _pendingSpeedOperations != 0 ||
          _player.playing ||
          _player.processingState != ProcessingState.ready ||
          (isCancelled?.call() ?? false)) {
        return false;
      }
      var playbackChanged = false;
      final playing = _player.playingStream.listen((value) {
        if (value) playbackChanged = true;
      }, onError: (Object _, StackTrace __) {
        playbackChanged = true;
      });
      try {
        await (provider as IosCiPositionProvider).iosCiSeekFirst(token);
      } finally {
        await playing.cancel();
      }
      return !_sourceInvalidated &&
          generation == _sourceGeneration &&
          intent == _positionIntentRevision &&
          speedRevision == _speedRevision &&
          _pendingSpeedOperations == 0 &&
          !_player.playing &&
          !playbackChanged &&
          !(isCancelled?.call() ?? false);
    }, changesPositionIntent: false);
  }

  /// Cancels the matching in-flight CI rewind without waiting on the seek queue.
  Future<bool> cancelIosCiFirstItem(String token) {
    final provider = _player;
    if (provider is! IosCiPositionProvider) {
      throw UnsupportedError('iOS CI rewind is unavailable');
    }
    _positionIntentRevision++;
    return (provider as IosCiPositionProvider).iosCiCancelSeekFirst(token);
  }

  /// Arms the iOS debug CI recorder for this source and current native item.
  Future<IosCiPositionSample> armIosCiPositionRecorder(String token) async {
    final provider = _player;
    final index = provider.currentIndex;
    if (provider is! IosCiPositionProvider ||
        _iosCiToken != null ||
        _sourceInvalidated ||
        _pendingPositionOperations != 0 ||
        _pendingSpeedOperations != 0 ||
        index == null ||
        provider.processingState != ProcessingState.ready) {
      throw StateError('iOS CI source is not ready to arm');
    }
    final generation = _sourceGeneration;
    final revision = _snapshotRevision;
    final sample =
        await (provider as IosCiPositionProvider).iosCiArm(token, index);
    if (_sourceInvalidated ||
        generation != _sourceGeneration ||
        revision != _snapshotRevision ||
        _pendingPositionOperations != 0 ||
        _pendingSpeedOperations != 0) {
      await (provider as IosCiPositionProvider).iosCiDisarm(token);
      throw StateError('iOS CI source changed during arm');
    }
    _iosCiToken = token;
    _iosCiGeneration = generation;
    _iosCiEpoch++;
    return sample;
  }

  IosCiPositionProvider _currentIosCiProvider(String token) {
    final provider = _player;
    if (provider is! IosCiPositionProvider ||
        token != _iosCiToken ||
        _sourceInvalidated ||
        _iosCiGeneration != _sourceGeneration ||
        _pendingPositionOperations != 0 ||
        _pendingSpeedOperations != 0) {
      throw StateError('iOS CI source is not current');
    }
    return provider as IosCiPositionProvider;
  }

  Future<IosCiPositionSample> readIosCiPosition(String token) async {
    final epoch = _iosCiEpoch;
    final revision = _snapshotRevision;
    final result = await _currentIosCiProvider(token).iosCiSnapshot(token);
    _currentIosCiProvider(token);
    if (epoch != _iosCiEpoch || revision != _snapshotRevision) {
      throw StateError('iOS CI recorder or player state changed');
    }
    return result;
  }

  Future<List<IosCiPositionSample>> readIosCiLifecycle(String token) async {
    final epoch = _iosCiEpoch;
    final revision = _snapshotRevision;
    final result = await _currentIosCiProvider(token).iosCiLifecycle(token);
    _currentIosCiProvider(token);
    if (epoch != _iosCiEpoch || revision != _snapshotRevision) {
      throw StateError('iOS CI recorder or player state changed');
    }
    return result;
  }

  Future<void> disarmIosCiPositionRecorder(String token) async {
    final provider = _player;
    if (provider is! IosCiPositionProvider || token != _iosCiToken) {
      throw StateError('iOS CI recorder is not armed');
    }
    _iosCiToken = null;
    _iosCiGeneration = null;
    _iosCiEpoch++;
    await (provider as IosCiPositionProvider).iosCiDisarm(token);
  }

  Stream<Duration> positionStream() => _player.positionStream;
  Stream<int?> currentIndexStream() => _player.currentIndexStream;
  Duration get position => _player.position;
  int? get currentIndex => _player.currentIndex;
  Stream<bool> playingStream() => _player.playingStream;
  bool get isPlaying => _player.playing;

  Future<void> _applyDesiredSpeed({int? generation}) {
    _pendingSpeedOperations++;
    _invalidateNativeSnapshot();
    final next = _speedOperations.then((_) async {
      try {
        if (generation != null && generation != _sourceGeneration) return;
        await _player.setSpeed(_desiredSpeed);
        playbackState.add(playbackState.value.copyWith(speed: _player.speed));
      } finally {
        _pendingSpeedOperations--;
        _invalidateNativeSnapshot();
      }
    });
    _speedOperations = next.catchError((Object _) {});
    return next;
  }

  Future<bool> _synchronizePlaybackSpeed(int generation) async {
    // A speed change can arrive while loading or while an update is in flight.
    do {
      final revision = _speedRevision;
      await _applyDesiredSpeed(generation: generation);
      if (generation != _sourceGeneration) return false;
      if (revision == _speedRevision) return true;
    } while (true);
  }

  Future<void> setPlaybackSpeed(double speed) {
    _invalidateNativeSnapshot();
    _desiredSpeed = speed.clamp(0.5, 3.0).toDouble();
    _speedRevision++;
    if (_sourceInvalidated) _speedOverridePending = true;
    return _applyDesiredSpeed();
  }

  Future<void> togglePlayPause() async {
    if (_player.playing) {
      await pause();
    } else {
      await play();
    }
  }

  @override
  Future<void> play() async {
    _highlightStopped = false;
    _invalidateNativeSnapshot();
    setPlaybackDesired(true);
    debugPrint('JRI_AUDIO_HANDLER_PLAY_REQUEST');
    await _queuePosition(() async {
      resetStopSequence();
      if (!_playbackDesired || _sourceInvalidated) return;
      final generation = _sourceGeneration;
      if (_player.processingState == ProcessingState.completed) {
        await _seekPlayer(Duration.zero);
      }
      if (!await _synchronizePlaybackSpeed(generation)) return;
      if (_playbackDesired && !_sourceInvalidated) {
        unawaited(_player.play().catchError((Object error) {
          debugPrint('Playback start failed: $error');
        }));
      }
    });
  }

  @override
  Future<void> pause() {
    _invalidateNativeSnapshot();
    setPlaybackDesired(false);
    debugPrint('JRI_AUDIO_HANDLER_PAUSE_REQUEST');
    return _directPositionOperation(() => _player.pause());
  }

  /// A block is the current queued audio chunk; a single-file source has one.
  /// A second consecutive Stop rewinds to the beginning of the document.
  Future<int> stopForUser({int? preferredChunk}) async {
    _highlightStopped = true;
    _invalidateNativeSnapshot(clearHighlight: true);
    setPlaybackDesired(false);
    _userStopRequests.add(null);
    final requestedChunk = preferredChunk ?? _player.currentIndex;
    return _queuePosition(() async {
      await _player.pause();
      final index = _activePlaylist == null
          ? null
          : (_consecutiveStops > 0 ? 0 : (requestedChunk ?? 0));
      await _seekPlayer(Duration.zero, index: index);
      if ((index != null && _player.currentIndex != index) ||
          _player.position > const Duration(milliseconds: 100)) {
        throw StateError('The player could not rewind to the requested block.');
      }
      _consecutiveStops = (_consecutiveStops + 1).clamp(0, 2);
      return index ?? 0;
    });
  }

  @override
  Future<void> stop() async {
    await stopForUser();
  }

  /// Release the source for session replacement or teardown.
  Future<void> hardStop() async {
    _highlightStopped = true;
    _invalidateNativeSnapshot(clearHighlight: true);
    resetStopSequence();
    _sourceGeneration++;
    _resetOnsetMarkers();
    _sourceInvalidated = true;
    _queueFailure = null;
    _queueChanges.add(null);
    _speedOverridePending = false;
    _playbackDesired = false;
    await _queuePosition(() async {
      final seekIndex = _activePlaylist == null ? null : 0;
      await _player.pause();
      await _seekPlayer(Duration.zero, index: seekIndex);
      _activePlaylist = null;
      _queueChanges.add(null);
      await _player.stop();
      debugPrint('JRI_PLAYBACK_STOPPED');
      playbackState.add(playbackState.value.copyWith(
        playing: false,
        processingState: AudioProcessingState.idle,
        updatePosition: Duration.zero,
      ));
    });
  }

  @override
  Future<void> seek(Duration position) {
    _highlightStopped = false;
    _invalidateNativeSnapshot(clearHighlight: true);
    resetStopSequence();
    return _directPositionOperation(() => _seekPlayer(position));
  }

  bool isWordChunkAvailable(int? chunkIndex) {
    final playlist = _activePlaylist;
    if (playlist == null || chunkIndex == null) return true;
    if (_wordChunkFailed(chunkIndex)) return false;
    return chunkIndex >= 0 && chunkIndex < playlist.children.length;
  }

  Future<bool> waitForWordChunk(int chunkIndex, Future<void> cancelled) async {
    final playlist = _activePlaylist;
    final generation = _sourceGeneration;
    if (playlist == null) return true;
    final ready = Completer<bool>();
    void check() {
      if (ready.isCompleted) return;
      if (generation != _sourceGeneration ||
          _sourceInvalidated ||
          !identical(_activePlaylist, playlist)) {
        ready.complete(false);
      } else if (_wordChunkFailed(chunkIndex)) {
        ready.completeError(StateError(_queueFailure!.message));
      } else if (isWordChunkAvailable(chunkIndex)) {
        ready.complete(true);
      }
    }

    final subscription = _queueChanges.stream.listen((_) => check());
    check();
    try {
      return await Future.any<bool>([
        ready.future,
        cancelled.then((_) => false),
      ]).timeout(const Duration(seconds: 60));
    } finally {
      await subscription.cancel();
    }
  }

  /// [upperBound] may be a measured next onset, not a word end.
  Duration sourceSeekPosition(Duration start, Duration upperBound) {
    if (!_sourceSeekUsesMillisecondPrecision) return start;
    final micros = start.inMicroseconds;
    final rounded = Duration(microseconds: ((micros + 999) ~/ 1000) * 1000);
    if (rounded < start || rounded >= upperBound) {
      throw StateError(
          'No representable seek position within the source timing.');
    }
    return rounded;
  }

  Future<bool> seekToWordTarget(
    Duration position, {
    int? chunkIndex,
    bool Function()? isCancelled,
  }) {
    final traceSession = highlightTraceSession;
    if (traceSession != null) {
      recordHighlightTrace(
          stage: 'word_seek_start',
          session: traceSession,
          generation: _sourceGeneration,
          revision: _snapshotRevision,
          position: position,
          index: chunkIndex);
    }
    _highlightStopped = false;
    _invalidateNativeSnapshot(clearHighlight: true);
    final generation = _sourceGeneration;
    return _queuePosition(() async {
      var reason = 'rejected';
      var traceIndex = chunkIndex;
      try {
        if (_sourceInvalidated ||
            _player.processingState == ProcessingState.idle ||
            _player.processingState == ProcessingState.loading ||
            generation != _sourceGeneration ||
            (isCancelled?.call() ?? false)) {
          return false;
        }
        resetStopSequence();
        if (chunkIndex != null && _wordChunkFailed(chunkIndex)) {
          throw StateError(_queueFailure!.message);
        }
        final playlist = _activePlaylist;
        if (playlist == null) {
          await _seekPlayer(position);
        } else {
          final seekIndex = chunkIndex ?? _player.currentIndex ?? 0;
          traceIndex = seekIndex;
          if (seekIndex < 0 || seekIndex >= playlist.children.length) {
            throw StateError('Audio for the selected word is still buffering.');
          }
          await _seekPlayer(position, index: seekIndex);
        }
        final sought = !_sourceInvalidated &&
            _player.processingState != ProcessingState.idle &&
            _player.processingState != ProcessingState.loading &&
            generation == _sourceGeneration &&
            !(isCancelled?.call() ?? false);
        reason = sought ? 'completed' : 'rejected';
        return sought;
      } catch (_) {
        reason = 'error';
        rethrow;
      } finally {
        if (traceSession != null) {
          recordHighlightTrace(
              stage: 'word_seek_end',
              session: traceSession,
              generation: generation,
              revision: _snapshotRevision,
              position: position,
              index: traceIndex,
              reason: reason);
        }
      }
    });
  }

  @override
  Future<void> fastForward() {
    _highlightStopped = false;
    _invalidateNativeSnapshot(clearHighlight: true);
    return _directPositionOperation(
        () => _seekPlayer(_player.position + const Duration(seconds: 15)));
  }

  @override
  Future<void> rewind() {
    _highlightStopped = false;
    _invalidateNativeSnapshot(clearHighlight: true);
    return _directPositionOperation(
        () => _seekPlayer(_player.position - const Duration(seconds: 15)));
  }

  void _broadcastState(PlaybackEvent event) {
    _countSnapshotDiagnostic('playback_events');
    final previous = _lastSnapshotPlaybackEvent;
    _lastSnapshotPlaybackEvent = event;
    if (previous == null ||
        previous.processingState != event.processingState ||
        previous.currentIndex != event.currentIndex ||
        previous.updateTime != event.updateTime ||
        previous.updatePosition != event.updatePosition ||
        previous.androidAudioSessionId != event.androidAudioSessionId) {
      _invalidateNativeSnapshot();
    }
    final playing = _player.playing;
    final processingState = _mapProcessingState(_player.processingState);
    playbackState.add(
      PlaybackState(
        controls: [
          MediaControl.rewind,
          if (playing) MediaControl.pause else MediaControl.play,
          MediaControl.stop,
          MediaControl.fastForward,
        ],
        androidCompactActionIndices: const [0, 1, 3],
        playing: playing,
        processingState: processingState,
        updatePosition: _player.position,
        bufferedPosition: _player.bufferedPosition,
        speed: _player.speed,
      ),
    );
  }

  AudioProcessingState _mapProcessingState(ProcessingState state) {
    switch (state) {
      case ProcessingState.idle:
        return AudioProcessingState.idle;
      case ProcessingState.loading:
        return AudioProcessingState.loading;
      case ProcessingState.buffering:
        return AudioProcessingState.buffering;
      case ProcessingState.ready:
        return AudioProcessingState.ready;
      case ProcessingState.completed:
        return AudioProcessingState.completed;
    }
  }

  Uint8List _buildWavBytes(Uint8List pcmBytes, int sampleRate) {
    final header = _buildWavHeader(
      dataLength: pcmBytes.length,
      sampleRate: sampleRate,
      bytesPerSample: 2,
      channels: 1,
    );
    final bytes = Uint8List(header.length + pcmBytes.length);
    bytes.setRange(0, header.length, header);
    bytes.setRange(header.length, bytes.length, pcmBytes);
    return bytes;
  }

  Uint8List _buildWavHeader({
    required int dataLength,
    required int sampleRate,
    required int bytesPerSample,
    required int channels,
  }) {
    final chunkSize = 36 + dataLength;
    final byteRate = sampleRate * channels * bytesPerSample;
    final blockAlign = channels * bytesPerSample;
    final builder = BytesBuilder();

    void writeString(String value) =>
        builder.add(value.codeUnits.take(4).toList());
    void writeUint32(int value) {
      builder.add([
        value & 0xFF,
        (value >> 8) & 0xFF,
        (value >> 16) & 0xFF,
        (value >> 24) & 0xFF,
      ]);
    }

    void writeUint16(int value) {
      builder.add([
        value & 0xFF,
        (value >> 8) & 0xFF,
      ]);
    }

    writeString('RIFF');
    writeUint32(chunkSize);
    writeString('WAVE');
    writeString('fmt ');
    writeUint32(16);
    writeUint16(1);
    writeUint16(channels);
    writeUint32(sampleRate);
    writeUint32(byteRate);
    writeUint16(blockAlign);
    writeUint16(bytesPerSample * 8);
    writeString('data');
    writeUint32(dataLength);
    return Uint8List.fromList(builder.takeBytes());
  }
}

// ignore: experimental_member_use
class _MemoryAudioSource extends StreamAudioSource {
  _MemoryAudioSource(this.bytes);

  final Uint8List bytes;

  @override
  // ignore: experimental_member_use
  Future<StreamAudioResponse> request([int? start, int? end]) async {
    final resolvedStart = start ?? 0;
    final resolvedEnd = end ?? bytes.length;
    final slice = bytes.sublist(resolvedStart, resolvedEnd);
    // ignore: experimental_member_use
    return StreamAudioResponse(
      sourceLength: bytes.length,
      contentLength: slice.length,
      offset: resolvedStart,
      stream: Stream.value(slice),
      contentType: 'audio/wav',
    );
  }
}
