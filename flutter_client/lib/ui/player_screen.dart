import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../services/audio_handler.dart';
import '../services/markdown_document.dart';
import '../services/model_repository.dart';
import '../services/text_analysis.dart';
import '../services/tts_service.dart';
import 'components.dart';

class PlayerScreen extends ConsumerStatefulWidget {
  const PlayerScreen({super.key, required this.text});

  final String text;

  @override
  ConsumerState<PlayerScreen> createState() => _PlayerScreenState();
}

class _PlayerScreenState extends ConsumerState<PlayerScreen> {
  var _isPlaying = true;
  var _isRestartingForPitch = false;
  var _hasObservedPlayback = false;
  var _sessionReady = false;
  var _awaitingCurrentSession = false;
  StreamSubscription<bool>? _playingSub;
  StreamSubscription<PlaybackState>? _playbackStateSub;
  late final Future<void> _startup;
  Future<void> _transportActions = Future<void>.value();
  var _seekIntent = 0;
  var _transportIntent = 0;
  TtsAudioHandler? _audioHandler;
  var _revealPosition = 0;
  ({int wordIndex, TextRange range})? _stoppedPosition;
  var _stoppedPositionGeneration = 0;
  String? _fallbackBoundaryText;
  List<TextWordBoundary>? _fallbackBoundaries;
  MarkdownDocument? _boundaryDocument;
  List<TextWordBoundary> _markdownBoundaries = const [];
  var _showPlaybackSettings = false;
  double? _seekbarDragWord;

  @override
  void initState() {
    super.initState();
    _startup = Future.microtask(() async {
      try {
        ref.read(playbackDesiredProvider.notifier).state = true;
        final audioHandler = await ref.read(audioHandlerProvider);
        _attachPlaybackState(audioHandler);
        await ref.read(ttsServiceProvider).speak(widget.text);
        _sessionReady = true;
        if (mounted &&
            _awaitingCurrentSession &&
            ref.read(markdownSessionProvider) == null) {
          setState(() => _awaitingCurrentSession = false);
        }
      } catch (err) {
        if (!mounted) return;
        setState(() => _isPlaying = false);
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('Playback failed: $err')));
      }
    });
  }

  @override
  void dispose() {
    unawaited(_playingSub?.cancel());
    unawaited(_playbackStateSub?.cancel());
    super.dispose();
  }

  void _attachPlaybackState(TtsAudioHandler audioHandler) {
    _audioHandler = audioHandler;
    _playingSub ??= audioHandler.playingStream().listen((playing) {
      if (!mounted) return;
      if (playing) {
        if (audioHandler.playbackDesired) {
          ref.read(playbackDesiredProvider.notifier).state = true;
        }
        _hasObservedPlayback = true;
      } else if (!_hasObservedPlayback) {
        return;
      }
      setState(() {
        _isPlaying = playing;
        if (playing && audioHandler.playbackDesired) {
          _stoppedPosition = null;
          _stoppedPositionGeneration++;
        }
      });
    });
    _playbackStateSub ??= audioHandler.playbackState.listen((state) {
      if (!mounted) return;
      if (state.playing) {
        _hasObservedPlayback = true;
      }
      final isStoppedState =
          state.processingState == AudioProcessingState.completed ||
              state.processingState == AudioProcessingState.idle;
      if (!_hasObservedPlayback && !state.playing) {
        return;
      }
      if (state.playing && audioHandler.playbackDesired) {
        _stoppedPosition = null;
        _stoppedPositionGeneration++;
      }
      if (isStoppedState) {
        setState(() => _isPlaying = false);
      } else {
        setState(() => _isPlaying = state.playing);
      }
    });
  }

  Future<void> _queueTransport(Future<void> Function() action) {
    final next = _transportActions.then((_) => action());
    _transportActions = next.catchError((Object _) {});
    return next;
  }

  Future<void> _togglePause() async {
    final shouldResume = !_isPlaying;
    final intent = ++_transportIntent;
    if (shouldResume) {
      _audioHandler?.resetStopSequence();
      _hasObservedPlayback = true;
      _stoppedPosition = null;
      _stoppedPositionGeneration++;
    }
    setState(() => _isPlaying = shouldResume);
    _audioHandler?.setPlaybackDesired(shouldResume);
    ref.read(playbackDesiredProvider.notifier).state = shouldResume;
    if (!shouldResume) {
      _seekIntent++;
      ref.read(ttsCancelSeekSignalProvider.notifier).state++;
    }
    ref.read(ttsStatusProvider.notifier).state =
        shouldResume ? 'Playing' : 'Paused';
    try {
      await _queueTransport(() async {
        await _startup;
        if (!mounted) return;
        final audioHandler = await ref.read(audioHandlerProvider);
        if (shouldResume) audioHandler.resetStopSequence();
        if (intent != _transportIntent) return;
        if (shouldResume) {
          ref.read(playbackDesiredProvider.notifier).state = true;
          setState(() => _isPlaying = true);
          unawaited(audioHandler.play().catchError((Object err) {
            if (!mounted) return;
            setState(() => _isPlaying = false);
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text('Playback failed: $err')),
            );
          }));
        } else {
          await audioHandler.pause();
        }
      });
    } catch (err) {
      if (!mounted) return;
      setState(() => _isPlaying = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Playback failed: $err')),
      );
    }
  }

  Future<void> _seekToWord(int wordIndex) async {
    final currentDocument = ref.read(markdownSessionProvider);
    if (_awaitingCurrentSession ||
        (currentDocument != null && currentDocument.source != widget.text)) {
      return;
    }
    _audioHandler?.resetStopSequence();
    _stoppedPositionGeneration++;
    if (_stoppedPosition != null) setState(() => _stoppedPosition = null);
    final intent = ++_seekIntent;
    ref.read(ttsCancelSeekSignalProvider.notifier).state++;
    try {
      await _queueTransport(() async {
        await _startup;
        if (!mounted) return;
        final nextDocument = ref.read(markdownSessionProvider);
        if (_awaitingCurrentSession ||
            !identical(currentDocument, nextDocument) ||
            (nextDocument != null && nextDocument.source != widget.text)) {
          return;
        }
        _audioHandler?.resetStopSequence();
        if (intent != _seekIntent) return;
        await ref.read(ttsServiceProvider).seekToWord(wordIndex);
      });
    } catch (err) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Seek failed: $err')));
    }
  }

  Future<void> _stopPlayback() async {
    final requestedChunk = _sessionReady ? _audioHandler?.currentIndex : null;
    _seekIntent++;
    final transportIntent = ++_transportIntent;
    final stoppedPositionGeneration = ++_stoppedPositionGeneration;
    _audioHandler?.setPlaybackDesired(false);
    ref.read(playbackDesiredProvider.notifier).state = false;
    ref.read(ttsCancelSeekSignalProvider.notifier).state++;
    _hasObservedPlayback = false;
    setState(() => _isPlaying = false);
    ref.read(ttsStatusProvider.notifier).state = 'Stopped';

    TtsAudioHandler? activeHandler;
    try {
      await _queueTransport(() async {
        await _startup;
        if (!mounted) return;
        final audioHandler = await ref.read(audioHandlerProvider);
        activeHandler = audioHandler;
        final chunk =
            await audioHandler.stopForUser(preferredChunk: requestedChunk);
        if (!mounted) return;
        if (transportIntent != _transportIntent ||
            ref.read(playbackDesiredProvider)) {
          return;
        }
        final managed = ref.read(sourceHighlightManagedProvider);
        final cues = ref.read(wordCuesProvider);
        final offsets = ref.read(wordChunkOffsetsProvider);
        final counts = ref.read(wordChunkWordCountsProvider);
        final int? index = managed
            ? (chunk >= 0 &&
                    chunk < offsets.length &&
                    chunk < counts.length &&
                    counts[chunk] > 0
                ? offsets[chunk]
                : null)
            : (cues.isEmpty
                ? null
                : wordIndexForChunkPosition(
                    chunkIndex: chunk,
                    position: audioHandler.position,
                    cues: cues,
                  ));
        final session = ref.read(markdownSessionProvider);
        final document = session?.source == widget.text ? session : null;
        final boundaries = document == null
            ? ref.read(wordBoundariesProvider)
            : computeWordBoundaries(document.speech);
        final effectiveBoundaries = boundaries.isNotEmpty || document != null
            ? boundaries
            : (_fallbackBoundaryText == widget.text
                ? _fallbackBoundaries ?? computeWordBoundaries(widget.text)
                : computeWordBoundaries(widget.text));
        final marker = !_awaitingCurrentSession &&
                (session == null || document != null) &&
                index != null &&
                index >= 0 &&
                index < effectiveBoundaries.length &&
                stoppedPositionGeneration == _stoppedPositionGeneration
            ? (
                wordIndex: index,
                range: TextRange(
                  start: effectiveBoundaries[index].start,
                  end: effectiveBoundaries[index].end,
                ),
              )
            : null;
        if (!managed && index != null) {
          ref.read(currentWordIndexProvider.notifier).state = index;
        }
        ref.read(ttsStatusProvider.notifier).state = 'Stopped';
        setState(() {
          _isPlaying = false;
          if (stoppedPositionGeneration == _stoppedPositionGeneration) {
            _stoppedPosition = marker;
          }
          if (marker != null || !managed) _revealPosition++;
        });
      });
    } catch (err) {
      if (!mounted) return;
      final playing = activeHandler?.isPlaying ?? false;
      setState(() => _isPlaying = playing);
      ref.read(ttsStatusProvider.notifier).state =
          playing ? 'Playing' : 'Paused';
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Playback stop failed: $err')));
    }
  }

  Future<void> _restartPlaybackForPitchChange() async {
    if (_isRestartingForPitch || !_isPlaying) return;
    _isRestartingForPitch = true;
    try {
      await _queueTransport(() async {
        await _startup;
        if (!mounted) return;
        _sessionReady = false;
        ref.read(ttsStopSignalProvider.notifier).state++;
        final audioHandler = await ref.read(audioHandlerProvider);
        await audioHandler.hardStop();
        if (!mounted) return;
        if (ref.read(playbackDesiredProvider)) {
          _hasObservedPlayback = true;
          setState(() => _isPlaying = true);
        }
        ref.read(currentWordIndexProvider.notifier).state = 0;
        await ref.read(ttsServiceProvider).speak(widget.text);
        _sessionReady = true;
        if (mounted &&
            _awaitingCurrentSession &&
            ref.read(markdownSessionProvider) == null) {
          setState(() => _awaitingCurrentSession = false);
        }
      });
    } catch (err) {
      if (!mounted) return;
      setState(() => _isPlaying = false);
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Playback failed: $err')));
    } finally {
      _isRestartingForPitch = false;
    }
  }

  Future<void> _applyPlaybackConfigChange(
    TtsConfig? previous,
    TtsConfig next,
  ) async {
    if (previous == null) return;
    final audioHandler = await ref.read(audioHandlerProvider);
    if (previous.rate != next.rate) {
      await audioHandler.setPlaybackSpeed(next.rate);
    }
    if (previous.pitch != next.pitch) {
      await _restartPlaybackForPitchChange();
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<TtsConfig>(ttsConfigProvider, (previous, next) {
      unawaited(_applyPlaybackConfigChange(previous, next));
    });
    ref.listen<String>(ttsStatusProvider, (previous, next) {
      if (next != 'Stopped' && _stoppedPosition != null) {
        _stoppedPosition = null;
        _stoppedPositionGeneration++;
      }
    });

    final wordIndex = ref.watch(currentWordIndexProvider);
    final sourceManaged = ref.watch(sourceHighlightManagedProvider);
    final sourceRange = ref.watch(currentSourceHighlightProvider);
    final voiceBackend = ref.watch(
      ttsConfigProvider.select((config) => config.voice.backend),
    );
    final approximateTiming = ref.watch(wordTimingApproximateProvider);
    final session = ref.watch(markdownSessionProvider);
    final staleSession = session != null && session.source != widget.text;
    if (staleSession) {
      _awaitingCurrentSession = true;
    } else if (session != null || _sessionReady) {
      _awaitingCurrentSession = false;
    }
    final document = staleSession ? null : session;
    final markdownHighlights = ref.watch(currentMarkdownHighlightsProvider);
    if (!identical(_boundaryDocument, document)) {
      _boundaryDocument = document;
      _markdownBoundaries =
          document == null ? const [] : computeWordBoundaries(document.speech);
    }
    final boundaries = ref.watch(wordBoundariesProvider);
    if (document == null &&
        (boundaries.isEmpty || _awaitingCurrentSession) &&
        _fallbackBoundaryText != widget.text) {
      _fallbackBoundaryText = widget.text;
      _fallbackBoundaries = computeWordBoundaries(widget.text);
    }
    final effectiveBoundaries = document != null
        ? _markdownBoundaries
        : boundaries.isEmpty || _awaitingCurrentSession
            ? _fallbackBoundaries!
            : boundaries;
    final status = ref.watch(ttsStatusProvider);
    final stoppedPosition = status == 'Stopped' ? _stoppedPosition : null;
    final totalWords = effectiveBoundaries.length;
    final anchorIndex = stoppedPosition?.wordIndex ?? wordIndex;
    final activeWordIndex =
        totalWords == 0 ? 0 : anchorIndex.clamp(0, totalWords - 1).toInt();
    final anchor =
        totalWords == 0 ? null : effectiveBoundaries[activeWordIndex];
    final fallbackRange =
        anchor == null ? null : TextRange(start: anchor.start, end: anchor.end);
    final requestedRange = stoppedPosition == null && !_awaitingCurrentSession
        ? (sourceManaged ? sourceRange : fallbackRange)
        : null;
    final activeRange = requestedRange != null &&
            requestedRange.start >= 0 &&
            requestedRange.end > requestedRange.start &&
            requestedRange.end <= widget.text.length
        ? requestedRange
        : null;
    final markerRange = _awaitingCurrentSession ? null : stoppedPosition?.range;
    final positionRange = markerRange != null &&
            markerRange.start >= 0 &&
            markerRange.end > markerRange.start &&
            markerRange.end <= widget.text.length
        ? markerRange
        : null;
    final displayRange = positionRange ?? activeRange;
    final currentWordText = displayRange == null
        ? ''
        : widget.text.substring(displayRange.start, displayRange.end);
    final markdownWord = document == null ||
            anchor == null ||
            (sourceManaged &&
                stoppedPosition == null &&
                markdownHighlights.isEmpty)
        ? ''
        : document.speech.substring(anchor.start, anchor.end);
    final showUnavailable = document == null
        ? sourceManaged && sourceRange == null
        : sourceManaged && markdownHighlights.isEmpty;
    final showApproximate = !sourceManaged &&
        (voiceBackend != TtsEngineBackend.fliteClassic || approximateTiming);
    final detailStyle = Theme.of(context).textTheme.bodySmall;
    final seekbarMax = totalWords > 1 ? (totalWords - 1).toDouble() : 1.0;
    final seekbarValue = (_seekbarDragWord ?? activeWordIndex.toDouble())
        .clamp(0.0, seekbarMax)
        .toDouble();
    return Scaffold(
      appBar: AppBar(),
      bottomNavigationBar: SafeArea(
        minimum: const EdgeInsets.fromLTRB(16, 8, 16, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Slider(
              key: const Key('player.seekbar'),
              value: seekbarValue,
              max: seekbarMax,
              semanticFormatterCallback: (value) =>
                  'Word ${value.round() + 1} of $totalWords',
              onChanged: totalWords > 1 && !_awaitingCurrentSession
                  ? (value) => setState(() => _seekbarDragWord = value)
                  : null,
              onChangeEnd: totalWords > 1 && !_awaitingCurrentSession
                  ? (value) {
                      setState(() => _seekbarDragWord = null);
                      unawaited(_seekToWord(value.round()));
                    }
                  : null,
            ),
            const SizedBox(height: 4),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    key: const Key('player.pause'),
                    onPressed: _togglePause,
                    icon: Icon(_isPlaying ? Icons.pause : Icons.play_arrow),
                    label: Text(_isPlaying ? 'Pause' : 'Play'),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: FilledButton.icon(
                    key: const Key('player.stop'),
                    onPressed: _stopPlayback,
                    icon: const Icon(Icons.stop),
                    label: const Text('Stop'),
                  ),
                ),
                const SizedBox(width: 4),
                IconButton(
                  key: const Key('player.settings_toggle'),
                  tooltip: _showPlaybackSettings
                      ? 'Hide playback settings'
                      : 'Show playback settings',
                  isSelected: _showPlaybackSettings,
                  onPressed: () => setState(
                      () => _showPlaybackSettings = !_showPlaybackSettings),
                  icon: const Icon(Icons.tune),
                ),
              ],
            ),
            if (_showPlaybackSettings) ...[
              const SizedBox(height: 12),
              const PlaybackPreferenceControls(),
            ],
          ],
        ),
      ),
      body: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              status,
              key: const Key('player.status'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodyMedium,
            ),
            const SizedBox(height: 4),
            SizedBox(
              width: double.infinity,
              child: Stack(
                key: const Key('player.detail.line'),
                children: [
                  ExcludeSemantics(
                    child: Opacity(
                      opacity: 0,
                      child: Text('Ag', maxLines: 1, style: detailStyle),
                    ),
                  ),
                  Positioned.fill(
                    child: Row(
                      children: [
                        if (showUnavailable || showApproximate)
                          Flexible(
                            flex: 2,
                            child: Text(
                              showUnavailable
                                  ? 'No timed word currently available.'
                                  : 'Word timing is approximate.',
                              key: Key(showUnavailable
                                  ? 'player.source_timing_unavailable'
                                  : 'player.approximate_timing'),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: detailStyle,
                            ),
                          ),
                        if ((showUnavailable || showApproximate) &&
                            (document == null ? currentWordText : markdownWord)
                                .isNotEmpty)
                          const SizedBox(width: 8),
                        if ((document == null ? currentWordText : markdownWord)
                            .isNotEmpty)
                          Expanded(
                            child: Text(
                              '${stoppedPosition == null ? 'Reading' : 'Position'}: ${document == null ? currentWordText : markdownWord}',
                              key: const Key('player.current_word'),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: detailStyle,
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
            Expanded(
              child: document != null
                  ? _MarkdownHighlightedText(
                      key: const Key('player.markdown.text'),
                      document: document,
                      activeIndex: activeWordIndex,
                      boundaries: effectiveBoundaries,
                      highlights: stoppedPosition == null
                          ? markdownHighlights
                          : const [],
                      speechRange: sourceRange,
                      position: stoppedPosition?.range,
                      revealPosition: _revealPosition,
                      onWordTap: _seekToWord,
                    )
                  : _HighlightedText(
                      key: const Key('player.highlight.text'),
                      text: widget.text,
                      activeIndex: activeWordIndex,
                      activeRange: activeRange,
                      positionRange: positionRange,
                      revealPosition: _revealPosition,
                      boundaries: effectiveBoundaries,
                      onWordTap: _awaitingCurrentSession ? null : _seekToWord,
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

class _MarkdownHighlightedText extends StatefulWidget {
  const _MarkdownHighlightedText({
    super.key,
    required this.document,
    required this.activeIndex,
    required this.boundaries,
    required this.highlights,
    required this.speechRange,
    required this.position,
    required this.revealPosition,
    required this.onWordTap,
  });

  final MarkdownDocument document;
  final int activeIndex;
  final List<TextWordBoundary> boundaries;
  final List<TextRange> highlights;
  final TextRange? speechRange;
  final TextRange? position;
  final int revealPosition;
  final ValueChanged<int> onWordTap;

  @override
  State<_MarkdownHighlightedText> createState() =>
      _MarkdownHighlightedTextState();
}

class _MarkdownHighlightedTextState extends State<_MarkdownHighlightedText> {
  final _controller = ScrollController();
  static final _sentenceEnding = RegExp(r'''[.!?…]+["'’”\)\]\}]*(?=\s|$)''');
  TextSpan? _span;
  List<int> _sentenceEnds = const [];
  List<MarkdownBlock> _displayBlocks = const [];
  List<MarkdownBlock> _speechBlocks = const [];

  @override
  void initState() {
    super.initState();
    _indexSentences();
    WidgetsBinding.instance.addPostFrameCallback((_) => _reveal());
  }

  void _indexSentences() {
    _sentenceEnds = _sentenceEnding
        .allMatches(widget.document.displayText)
        .map((match) => match.end)
        .toList(growable: false);
    _displayBlocks = widget.document.blocks
        .where((block) => !block.displayRange.isEmpty)
        .toList(growable: false);
    _speechBlocks = widget.document.blocks
        .where((block) =>
            !block.speechRange.isEmpty && !block.displayRange.isEmpty)
        .toList(growable: false);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _span = null;
  }

  @override
  void didUpdateWidget(covariant _MarkdownHighlightedText oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.document, widget.document)) {
      _span = null;
      _indexSentences();
    }
    if (!identical(oldWidget.document, widget.document) ||
        oldWidget.activeIndex != widget.activeIndex ||
        !identical(oldWidget.highlights, widget.highlights) ||
        oldWidget.speechRange != widget.speechRange ||
        oldWidget.position != widget.position ||
        oldWidget.revealPosition != widget.revealPosition) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _reveal());
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  List<TextRange> _validRanges(List<TextRange> ranges) => ranges
      .where((range) =>
          range.start >= 0 &&
          range.end > range.start &&
          range.end <= widget.document.displayText.length)
      .toList();

  List<TextRange> _mapSpeech(TextRange? speech) {
    if (speech == null ||
        speech.start < 0 ||
        speech.end <= speech.start ||
        speech.end > widget.document.speech.length) {
      return const [];
    }
    return widget.document
        .displayRangesForSpeech(MarkdownRange(speech.start, speech.end))
        .map((range) => TextRange(start: range.start, end: range.end))
        .toList();
  }

  List<TextRange> get _anchorRanges {
    if (widget.position != null) return _mapSpeech(widget.position);
    final highlights = _validRanges(widget.highlights);
    if (highlights.isNotEmpty) return highlights;
    if (widget.activeIndex < 0 ||
        widget.activeIndex >= widget.boundaries.length) {
      return const [];
    }
    final word = widget.boundaries[widget.activeIndex];
    return _mapSpeech(TextRange(start: word.start, end: word.end));
  }

  MarkdownBlock? _blockAtOffset(List<MarkdownBlock> blocks, int offset,
      {required bool speech}) {
    var low = 0;
    var high = blocks.length;
    while (low < high) {
      final mid = low + ((high - low) >> 1);
      final range = speech ? blocks[mid].speechRange : blocks[mid].displayRange;
      if (range.start <= offset) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    if (low == 0) return null;
    final block = blocks[low - 1];
    final range = speech ? block.speechRange : block.displayRange;
    return offset < range.end ? block : null;
  }

  int _sentenceAfter(int offset) {
    var low = 0;
    var high = _sentenceEnds.length;
    while (low < high) {
      final mid = low + ((high - low) >> 1);
      if (_sentenceEnds[mid] <= offset) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    return low;
  }

  TextRange? get _followRange {
    final ranges = _anchorRanges;
    TextRange? speech = widget.position ?? widget.speechRange;
    if (speech == null &&
        widget.activeIndex >= 0 &&
        widget.activeIndex < widget.boundaries.length) {
      final word = widget.boundaries[widget.activeIndex];
      speech = TextRange(start: word.start, end: word.end);
    }
    if (speech != null) {
      final block = _blockAtOffset(_speechBlocks, speech.start, speech: true);
      if (block?.kind == MarkdownBlockKind.tableRow) {
        final row = block!.displayRange;
        for (final range in ranges) {
          if (range.start < row.end && range.end > row.start) {
            return TextRange(
                start: range.start.clamp(row.start, row.end - 1),
                end: range.end.clamp(row.start + 1, row.end));
          }
        }
        return TextRange(start: row.start, end: row.end);
      }
    }
    return ranges.isEmpty ? null : ranges.first;
  }

  RenderParagraph? _paragraph(RenderObject? object) {
    if (object is RenderParagraph) return object;
    RenderParagraph? result;
    object?.visitChildren((child) => result ??= _paragraph(child));
    return result;
  }

  void _reveal() {
    if (!mounted || !_controller.hasClients) return;
    final range = _followRange;
    final paragraph = _paragraph(context.findRenderObject());
    if (range == null || paragraph == null) return;
    final viewport = RenderAbstractViewport.maybeOf(paragraph);
    if (viewport == null) return;
    final textPosition = TextPosition(offset: range.start);
    final caret = paragraph.getOffsetForCaret(textPosition, Rect.zero);
    final height = paragraph.getFullHeightForCaret(textPosition);
    final rect = Rect.fromLTWH(caret.dx, caret.dy, 1, height);
    final top = viewport.getOffsetToReveal(paragraph, 0, rect: rect).offset;
    final bottom = viewport.getOffsetToReveal(paragraph, 1, rect: rect).offset;
    final position = _controller.position;
    if (position.pixels >= bottom && position.pixels <= top) return;
    final target = position.pixels < bottom ? bottom : top;
    _controller.jumpTo(target
        .clamp(position.minScrollExtent, position.maxScrollExtent)
        .toDouble());
  }

  void _tap(TapUpDetails details) {
    final paragraph = _paragraph(context.findRenderObject());
    if (paragraph == null) return;
    final local = paragraph.globalToLocal(details.globalPosition);
    final offset = paragraph.getPositionForOffset(local).offset;
    for (final candidate in [offset, offset - 1]) {
      if (candidate < 0 || candidate >= widget.document.displayText.length) {
        continue;
      }
      final boxes = paragraph.getBoxesForSelection(
          TextSelection(baseOffset: candidate, extentOffset: candidate + 1));
      if (!boxes.any((box) => box.toRect().contains(local))) continue;
      final speechOffset = widget.document.speechOffsetForDisplay(candidate);
      if (speechOffset == null) continue;
      var low = 0;
      var high = widget.boundaries.length;
      while (low < high) {
        final mid = low + ((high - low) >> 1);
        if (widget.boundaries[mid].end <= speechOffset) {
          low = mid + 1;
        } else {
          high = mid;
        }
      }
      if (low < widget.boundaries.length) {
        widget.onWordTap(widget.boundaries[low].index);
      }
      return;
    }
  }

  TextSpan _buildSpan(BuildContext context) {
    final text = widget.document.displayText;
    final styles = widget.document.styles
        .where((style) =>
            style.displayRange.start >= 0 &&
            style.displayRange.end <= text.length &&
            style.displayRange.end > style.displayRange.start)
        .toList();
    final points = <int>{0, text.length};
    final starts = <int, List<MarkdownStyle>>{};
    final ends = <int, List<MarkdownStyle>>{};
    for (final style in styles) {
      points.add(style.displayRange.start);
      points.add(style.displayRange.end);
      (starts[style.displayRange.start] ??= []).add(style);
      (ends[style.displayRange.end] ??= []).add(style);
    }
    final offsets = points.toList()..sort();
    final theme = Theme.of(context);
    final base = theme.textTheme.bodyLarge;
    final children = <TextSpan>[];
    final activeStyles = <MarkdownStyle>{};
    for (var i = 0; i + 1 < offsets.length; i++) {
      final start = offsets[i];
      final end = offsets[i + 1];
      activeStyles.removeAll(ends[start] ?? const []);
      activeStyles.addAll(starts[start] ?? const []);
      var style = const TextStyle();
      final decorations = <TextDecoration>[];
      for (final item in activeStyles) {
        switch (item.kind) {
          case MarkdownStyleKind.heading:
            final level = (item.headingLevel ?? 1).clamp(1, 6);
            style = style.merge(TextStyle(
              fontSize: (base?.fontSize ?? 16) * (1.7 - (level - 1) * .12),
              fontWeight: FontWeight.bold,
            ));
          case MarkdownStyleKind.emphasis:
            style = style.merge(const TextStyle(fontStyle: FontStyle.italic));
          case MarkdownStyleKind.strong:
            style = style.merge(const TextStyle(fontWeight: FontWeight.bold));
          case MarkdownStyleKind.strikethrough:
            decorations.add(TextDecoration.lineThrough);
          case MarkdownStyleKind.link:
            style = style.merge(TextStyle(color: theme.colorScheme.primary));
            decorations.add(TextDecoration.underline);
          case MarkdownStyleKind.code:
            style = style.merge(TextStyle(
                fontFamily: 'monospace',
                backgroundColor: theme.colorScheme.surfaceContainerHighest));
        }
      }
      if (decorations.isNotEmpty) {
        style = style
            .merge(TextStyle(decoration: TextDecoration.combine(decorations)));
      }
      children.add(TextSpan(text: text.substring(start, end), style: style));
    }
    return TextSpan(style: base, children: children);
  }

  @override
  Widget build(BuildContext context) {
    final text = widget.document.displayText;
    final anchors = _anchorRanges;
    var start = 0;
    var end = 0;
    if (anchors.isNotEmpty) {
      final active = anchors.first;
      final next = _sentenceAfter(active.start);
      final block = _blockAtOffset(_displayBlocks, active.start, speech: false);
      final blockStart = block?.displayRange.start ?? 0;
      final blockEnd = block?.displayRange.end ?? text.length;
      start =
          (next == 0 ? 0 : _sentenceEnds[next - 1]).clamp(blockStart, blockEnd);
      end = (next == _sentenceEnds.length ? text.length : _sentenceEnds[next])
          .clamp(blockStart, blockEnd);
      while (start < active.start && text[start].trim().isEmpty) {
        start++;
      }
      while (end > active.end && text[end - 1].trim().isEmpty) {
        end--;
      }
    }
    final highlights = _validRanges(widget.highlights);
    final position = _mapSpeech(widget.position);
    _span ??= _buildSpan(context);
    return SingleChildScrollView(
      controller: _controller,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapUp: _tap,
          child: _HighlightLayer(
            sentence: TextSelection(baseOffset: start, extentOffset: end),
            word: null,
            words: highlights
                .map((range) => TextSelection(
                    baseOffset: range.start, extentOffset: range.end))
                .toList(),
            position: position.isEmpty
                ? null
                : TextSelection(
                    baseOffset: position.first.start,
                    extentOffset: position.first.end),
            colors: Theme.of(context).colorScheme,
            child: RichText(
                key: const Key('player.highlight.rich_text'), text: _span!),
          ),
        ),
      ),
    );
  }
}

class _HighlightedText extends StatefulWidget {
  const _HighlightedText({
    super.key,
    required this.text,
    required this.activeIndex,
    required this.activeRange,
    required this.positionRange,
    required this.revealPosition,
    required this.boundaries,
    required this.onWordTap,
  });

  final String text;
  final int activeIndex;
  final TextRange? activeRange;
  final TextRange? positionRange;
  final int revealPosition;
  final List<TextWordBoundary> boundaries;
  final ValueChanged<int>? onWordTap;

  @override
  State<_HighlightedText> createState() => _HighlightedTextState();
}

class _HighlightedTextState extends State<_HighlightedText> {
  final _scrollController = ScrollController();
  static final _sentenceEnding = RegExp(r'''[.!?…]+["'’”\)\]\}]*(?=\s|$)''');
  List<int> _sentenceEnds = const [];
  TextSpan? _baseSpan;

  @override
  void initState() {
    super.initState();
    _indexSentences();
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _revealActiveWord(forceAnchor: true),
    );
  }

  void _indexSentences() {
    _sentenceEnds = _sentenceEnding
        .allMatches(widget.text)
        .map((match) => match.end)
        .toList(growable: false);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _baseSpan = null;
  }

  @override
  void didUpdateWidget(covariant _HighlightedText oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.text != widget.text) _indexSentences();
    if (oldWidget.text != widget.text ||
        !identical(oldWidget.boundaries, widget.boundaries)) {
      _baseSpan = null;
    }
    final explicitlyReveal = oldWidget.revealPosition != widget.revealPosition;
    final followAnchor = oldWidget.activeIndex != widget.activeIndex &&
        widget.activeRange == null &&
        widget.positionRange == null;
    if (explicitlyReveal ||
        followAnchor ||
        oldWidget.activeRange != widget.activeRange ||
        oldWidget.positionRange != widget.positionRange) {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _revealActiveWord(forceAnchor: explicitlyReveal || followAnchor),
      );
    }
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  void _revealActiveWord({bool forceAnchor = false}) {
    if (!mounted || !_scrollController.hasClients) {
      return;
    }
    final paragraph = _findRenderParagraph(context.findRenderObject());
    if (paragraph == null) return;
    final viewport = RenderAbstractViewport.maybeOf(paragraph);
    if (viewport == null) return;
    final anchor = forceAnchor && widget.boundaries.isNotEmpty
        ? widget.boundaries[widget.activeIndex]
        : null;
    final range = widget.positionRange ??
        widget.activeRange ??
        (anchor == null
            ? null
            : TextRange(start: anchor.start, end: anchor.end));
    if (range == null) return;
    final textPosition = TextPosition(offset: range.start);
    final caret = paragraph.getOffsetForCaret(textPosition, Rect.zero);
    final height = paragraph.getFullHeightForCaret(textPosition);
    final position = _scrollController.position;
    final rect = Rect.fromLTWH(caret.dx, caret.dy, 1, height);
    final topOffset =
        viewport.getOffsetToReveal(paragraph, 0.0, rect: rect).offset;
    final bottomOffset =
        viewport.getOffsetToReveal(paragraph, 1.0, rect: rect).offset;
    final current = position.pixels;
    if (current >= bottomOffset && current <= topOffset) return;
    final target = current < bottomOffset ? bottomOffset : topOffset;
    final offset = target
        .clamp(position.minScrollExtent, position.maxScrollExtent)
        .toDouble();
    if (offset != current) _scrollController.jumpTo(offset);
  }

  void _handleTapUp(TapUpDetails details) {
    final paragraph = _findRenderParagraph(context.findRenderObject());
    if (paragraph == null) return;
    final localPosition = paragraph.globalToLocal(details.globalPosition);
    final offset = paragraph.getPositionForOffset(localPosition).offset;
    // The text position is a caret, so a tap on the right half of a glyph can
    // resolve to the offset immediately after the word.
    for (final candidate in [offset, offset - 1]) {
      final wordIndex = _wordIndexAtTextOffset(candidate);
      if (wordIndex == null) continue;
      final boundary = widget.boundaries[wordIndex];
      final boxes = paragraph.getBoxesForSelection(
        TextSelection(baseOffset: boundary.start, extentOffset: boundary.end),
      );
      if (boxes.any((box) => box.toRect().contains(localPosition))) {
        widget.onWordTap?.call(wordIndex);
        return;
      }
    }
  }

  int? _wordIndexAtTextOffset(int offset) {
    var low = 0;
    var high = widget.boundaries.length - 1;
    while (low <= high) {
      final mid = low + ((high - low) >> 1);
      final boundary = widget.boundaries[mid];
      if (offset < boundary.start) {
        high = mid - 1;
      } else if (offset >= boundary.end) {
        low = mid + 1;
      } else {
        return boundary.index;
      }
    }
    return null;
  }

  RenderParagraph? _findRenderParagraph(RenderObject? object) {
    if (object is RenderParagraph) return object;
    RenderParagraph? result;
    object?.visitChildren((child) {
      result ??= _findRenderParagraph(child);
    });
    return result;
  }

  @override
  Widget build(BuildContext context) {
    if (widget.boundaries.isEmpty && widget.activeRange == null) {
      return SingleChildScrollView(
        child: Text(widget.text, style: Theme.of(context).textTheme.bodyLarge),
      );
    }
    final active = widget.boundaries.isEmpty
        ? widget.activeRange!
        : TextRange(
            start: widget.boundaries[widget.activeIndex].start,
            end: widget.boundaries[widget.activeIndex].end,
          );
    var low = 0;
    var high = _sentenceEnds.length;
    while (low < high) {
      final mid = low + ((high - low) >> 1);
      if (_sentenceEnds[mid] <= active.start) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    var sentenceStart = low == 0 ? 0 : _sentenceEnds[low - 1];
    var sentenceEnd =
        low == _sentenceEnds.length ? widget.text.length : _sentenceEnds[low];
    while (sentenceStart < active.start &&
        widget.text[sentenceStart].trim().isEmpty) {
      sentenceStart++;
    }
    while (sentenceEnd > active.end &&
        widget.text[sentenceEnd - 1].trim().isEmpty) {
      sentenceEnd--;
    }

    final colors = Theme.of(context).colorScheme;
    if (_baseSpan == null) {
      final spans = <TextSpan>[];
      final wordStyle = TextStyle(color: colors.primary);
      var cursor = 0;
      for (final boundary in widget.boundaries) {
        if (cursor < boundary.start) {
          spans.add(
              TextSpan(text: widget.text.substring(cursor, boundary.start)));
        }
        spans.add(TextSpan(
          text: widget.text.substring(boundary.start, boundary.end),
          style: wordStyle,
        ));
        cursor = boundary.end;
      }
      if (cursor < widget.text.length) {
        spans.add(TextSpan(text: widget.text.substring(cursor)));
      }
      _baseSpan = TextSpan(
        style: Theme.of(context).textTheme.bodyLarge,
        children: spans,
      );
    }
    return SingleChildScrollView(
      controller: _scrollController,
      child: MouseRegion(
        cursor: widget.onWordTap == null
            ? SystemMouseCursors.basic
            : SystemMouseCursors.click,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapUp: widget.onWordTap == null ? null : _handleTapUp,
          child: _HighlightLayer(
            sentence: TextSelection(
                baseOffset: sentenceStart, extentOffset: sentenceEnd),
            word: widget.activeRange == null
                ? null
                : TextSelection(
                    baseOffset: widget.activeRange!.start,
                    extentOffset: widget.activeRange!.end,
                  ),
            position: widget.positionRange == null
                ? null
                : TextSelection(
                    baseOffset: widget.positionRange!.start,
                    extentOffset: widget.positionRange!.end,
                  ),
            colors: colors,
            child: RichText(
              key: const Key('player.highlight.rich_text'),
              text: _baseSpan!,
            ),
          ),
        ),
      ),
    );
  }
}

class _HighlightLayer extends SingleChildRenderObjectWidget {
  const _HighlightLayer({
    required this.sentence,
    required this.word,
    required this.position,
    this.words = const [],
    required this.colors,
    required super.child,
  });

  final TextSelection sentence;
  final TextSelection? word;
  final TextSelection? position;
  final List<TextSelection> words;
  final ColorScheme colors;

  @override
  HighlightRenderBox createRenderObject(BuildContext context) =>
      HighlightRenderBox(
          sentence: sentence,
          word: word,
          words: words,
          position: position,
          colors: colors);

  @override
  void updateRenderObject(
      BuildContext context, HighlightRenderBox renderObject) {
    renderObject
      ..sentence = sentence
      ..word = word
      ..words = words
      ..position = position
      ..colors = colors;
  }
}

@visibleForTesting
class HighlightRenderBox extends RenderProxyBox {
  HighlightRenderBox({
    required TextSelection sentence,
    required TextSelection? word,
    required TextSelection? position,
    List<TextSelection> words = const [],
    required ColorScheme colors,
  })  : _sentence = sentence,
        _word = word,
        _words = words,
        _position = position,
        _colors = colors;

  TextSelection _sentence;
  TextSelection? _word;
  List<TextSelection> _words;
  TextSelection? _position;
  ColorScheme _colors;
  _HighlightShape? _sentenceShape;

  TextSelection get sentence => _sentence;
  TextSelection? get word => _word;
  List<TextSelection> get words => _words;
  TextSelection? get position => _position;
  ColorScheme get colors => _colors;

  set sentence(TextSelection value) {
    if (_sentence == value) return;
    _sentence = value;
    _sentenceShape = null;
    markNeedsPaint();
  }

  set word(TextSelection? value) {
    if (_word == value) return;
    _word = value;
    markNeedsPaint();
  }

  set words(List<TextSelection> value) {
    if (identical(_words, value)) return;
    _words = value;
    markNeedsPaint();
  }

  set position(TextSelection? value) {
    if (_position == value) return;
    _position = value;
    markNeedsPaint();
  }

  set colors(ColorScheme value) {
    if (_colors == value) return;
    _colors = value;
    markNeedsPaint();
  }

  @override
  void performLayout() {
    super.performLayout();
    _sentenceShape = null;
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final paragraph = child;
    if (paragraph is! RenderParagraph) {
      super.paint(context, offset);
      return;
    }
    final sentenceShape = _sentenceShape ??=
        _HighlightShape(paragraph.getBoxesForSelection(_sentence));
    final wordShape = _word == null
        ? null
        : _HighlightShape(paragraph.getBoxesForSelection(_word!));
    final wordShapes = _words
        .map((selection) =>
            _HighlightShape(paragraph.getBoxesForSelection(selection)))
        .toList();
    final positionShape = _position == null
        ? null
        : _HighlightShape(paragraph.getBoxesForSelection(_position!));
    final canvas = context.canvas;
    void paintBackground(_HighlightShape shape, Color color) {
      canvas.save();
      canvas.translate(offset.dx, offset.dy);
      canvas.drawPath(shape.path, Paint()..color = color);
      canvas.restore();
    }

    // Keep the paragraph's layout and semantics unchanged; repaint the same
    // paragraph through selection clips to apply contrasting foreground colors.
    paintBackground(sentenceShape, _colors.primaryContainer);
    if (wordShape != null) paintBackground(wordShape, _colors.primary);
    for (final shape in wordShapes) {
      paintBackground(shape, _colors.primary);
    }
    context.paintChild(paragraph, offset);

    void paintForeground(_HighlightShape shape, Color color) {
      if (shape.bounds == null) return;
      canvas.save();
      canvas.translate(offset.dx, offset.dy);
      canvas.clipPath(shape.path);
      canvas.saveLayer(shape.bounds!,
          Paint()..colorFilter = ColorFilter.mode(color, BlendMode.srcIn));
      canvas.translate(-offset.dx, -offset.dy);
      context.paintChild(paragraph, offset);
      canvas.restore();
      canvas.restore();
    }

    paintForeground(sentenceShape, _colors.onPrimaryContainer);
    if (wordShape != null) paintForeground(wordShape, _colors.onPrimary);
    for (final shape in wordShapes) {
      paintForeground(shape, _colors.onPrimary);
    }
    if (positionShape != null) {
      canvas.save();
      canvas.translate(offset.dx, offset.dy);
      canvas.drawPath(
        positionShape.path,
        Paint()
          ..color = _colors.primary
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2,
      );
      canvas.restore();
    }
  }
}

class _HighlightShape {
  _HighlightShape(List<TextBox> boxes) {
    for (final box in boxes) {
      final rect = box.toRect();
      path.addRect(rect);
      bounds = bounds == null ? rect : bounds!.expandToInclude(rect);
    }
  }

  final path = Path();
  Rect? bounds;
}
