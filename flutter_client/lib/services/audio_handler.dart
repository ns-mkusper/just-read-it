import 'dart:async';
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

class JustAudioPlayerController implements AudioPlayerController {
  JustAudioPlayerController([AudioPlayer? player])
      : _player = player ?? AudioPlayer();

  final AudioPlayer _player;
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
  int? get currentIndex => _player.currentIndex;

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
  TtsAudioHandler({@visibleForTesting AudioPlayerController? player})
      : _player = player ?? JustAudioPlayerController() {
    _player.playbackEventStream.listen(_broadcastState);
  }

  final AudioPlayerController _player;
  MediaItem? _currentItem;
  ConcatenatingAudioSource? _activePlaylist;
  final _queueChanges = StreamController<void>.broadcast(sync: true);
  final _userStopRequests = StreamController<void>.broadcast(sync: true);
  final _playbackIntentChanges = StreamController<bool>.broadcast(sync: true);

  Stream<void> get userStopRequests => _userStopRequests.stream;
  Stream<bool> get playbackIntentChanges => _playbackIntentChanges.stream;
  bool _playbackDesired = true;
  int _sourceGeneration = 0;
  bool _sourceInvalidated = false;
  int _consecutiveStops = 0;
  Future<void> _sourceSetup = Future<void>.value();
  Future<void> _positionOperations = Future<void>.value();
  Future<void> _speedOperations = Future<void>.value();
  double _desiredSpeed = 1.0;
  int _speedRevision = 0;
  // A user change after invalidation supersedes a captured startup speed.
  bool _speedOverridePending = false;

  Future<T> _queuePosition<T>(Future<T> Function() action) {
    final next = _positionOperations.then((_) => action());
    _positionOperations =
        next.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return next;
  }

  bool get playbackDesired => _playbackDesired;

  void resetStopSequence() => _consecutiveStops = 0;

  void invalidatePendingSource() {
    _sourceGeneration++;
    _sourceInvalidated = true;
    _speedOverridePending = false;
    setPlaybackDesired(false, notify: false);
  }

  void setPlaybackDesired(bool desired, {bool notify = true}) {
    final changed = _playbackDesired != desired;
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
      duration: duration,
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
      duration: duration,
      speed: speed,
      playbackExportFile: file,
    );
    return duration;
  }

  Future<Duration> playFileQueue(
    File file, {
    required Duration duration,
    required Duration totalDuration,
    double speed = 1.0,
  }) async {
    final playlist = ConcatenatingAudioSource(
      children: [AudioSource.uri(file.uri)],
      useLazyPreparation: false,
    );
    await _playSource(
      playlist,
      id: file.uri.toString(),
      duration: totalDuration,
      speed: speed,
      playbackExportFile: file,
    );
    return duration;
  }

  Future<void> appendFileToQueue(File file) async {
    final playlist = _activePlaylist;
    final generation = _sourceGeneration;
    if (playlist == null) return;
    await playlist.add(AudioSource.uri(file.uri));
    if (generation != _sourceGeneration) return;
    debugPrint('JRI_PLAYLIST_CHUNK_APPENDED count=${playlist.children.length}');
    await _queuePosition(() async {
      if (_playbackDesired &&
          generation == _sourceGeneration &&
          identical(_activePlaylist, playlist) &&
          _player.processingState == ProcessingState.completed &&
          _player.currentIndex != null) {
        await _player.seek(Duration.zero, index: playlist.children.length - 1);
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
    });
    _queueChanges.add(null);
  }

  Future<void> _playSource(
    AudioSource source, {
    required String id,
    required Duration duration,
    required double speed,
    Uint8List? playbackExportBytes,
    File? playbackExportFile,
  }) async {
    final generation = ++_sourceGeneration;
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
        duration: duration,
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
      _speedOverridePending = false;
      if (_playbackDesired) unawaited(_player.play());
    });
    _sourceSetup = setup.catchError((Object _) {});
    await setup;
    if (generation != _sourceGeneration) return;
    if (_playbackDesired) {
      await _waitForNativePlaybackStarted(duration, generation);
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

  Stream<Duration> positionStream() => _player.positionStream;
  Stream<int?> currentIndexStream() => _player.currentIndexStream;
  Duration get position => _player.position;
  int? get currentIndex => _player.currentIndex;
  Stream<bool> playingStream() => _player.playingStream;
  bool get isPlaying => _player.playing;

  Future<void> _applyDesiredSpeed({int? generation}) {
    final next = _speedOperations.then((_) async {
      if (generation != null && generation != _sourceGeneration) return;
      await _player.setSpeed(_desiredSpeed);
      playbackState.add(playbackState.value.copyWith(speed: _player.speed));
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
    setPlaybackDesired(true);
    debugPrint('JRI_AUDIO_HANDLER_PLAY_REQUEST');
    await _queuePosition(() async {
      resetStopSequence();
      if (!_playbackDesired || _sourceInvalidated) return;
      final generation = _sourceGeneration;
      if (_player.processingState == ProcessingState.completed) {
        await _player.seek(Duration.zero);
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
    setPlaybackDesired(false);
    debugPrint('JRI_AUDIO_HANDLER_PAUSE_REQUEST');
    return _player.pause();
  }

  /// A block is the current queued audio chunk; a single-file source has one.
  /// A second consecutive Stop rewinds to the beginning of the document.
  Future<int> stopForUser({int? preferredChunk}) async {
    setPlaybackDesired(false);
    _userStopRequests.add(null);
    final requestedChunk = preferredChunk ?? _player.currentIndex;
    return _queuePosition(() async {
      await _player.pause();
      final index = _activePlaylist == null
          ? null
          : (_consecutiveStops > 0 ? 0 : (requestedChunk ?? 0));
      await _player.seek(Duration.zero, index: index);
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
    resetStopSequence();
    _sourceGeneration++;
    _sourceInvalidated = true;
    _speedOverridePending = false;
    _playbackDesired = false;
    await _queuePosition(() async {
      final seekIndex = _activePlaylist == null ? null : 0;
      await _player.pause();
      await _player.seek(Duration.zero, index: seekIndex);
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
    resetStopSequence();
    return _player.seek(position);
  }

  bool isWordChunkAvailable(int? chunkIndex) {
    final playlist = _activePlaylist;
    if (playlist == null || chunkIndex == null) return true;
    return chunkIndex >= 0 && chunkIndex < playlist.children.length;
  }

  Future<bool> waitForWordChunk(int chunkIndex, Future<void> cancelled) async {
    final playlist = _activePlaylist;
    if (playlist == null || isWordChunkAvailable(chunkIndex)) return true;
    final ready = Completer<bool>();
    late final StreamSubscription<void> subscription;
    subscription = _queueChanges.stream.listen((_) {
      if (ready.isCompleted) return;
      if (!identical(_activePlaylist, playlist)) {
        ready.complete(false);
      } else if (isWordChunkAvailable(chunkIndex)) {
        ready.complete(true);
      }
    });
    try {
      return await Future.any<bool>([
        ready.future,
        cancelled.then((_) => false),
      ]).timeout(const Duration(seconds: 60));
    } finally {
      await subscription.cancel();
    }
  }

  Future<void> seekToWordTarget(
    Duration position, {
    int? chunkIndex,
    bool Function()? isCancelled,
  }) {
    final generation = _sourceGeneration;
    return _queuePosition(() async {
      if (generation != _sourceGeneration || (isCancelled?.call() ?? false)) {
        return;
      }
      resetStopSequence();
      final playlist = _activePlaylist;
      if (playlist == null) {
        await _player.seek(position);
        return;
      }
      final seekIndex = chunkIndex ?? _player.currentIndex ?? 0;
      if (seekIndex < 0 || seekIndex >= playlist.children.length) {
        throw StateError('Audio for the selected word is still buffering.');
      }
      await _player.seek(position, index: seekIndex);
    });
  }

  @override
  Future<void> fastForward() =>
      _player.seek(_player.position + const Duration(seconds: 15));

  @override
  Future<void> rewind() =>
      _player.seek(_player.position - const Duration(seconds: 15));

  void _broadcastState(PlaybackEvent event) {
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
