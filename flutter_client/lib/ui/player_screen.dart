import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../services/audio_handler.dart';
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
  StreamSubscription<bool>? _playingSub;
  StreamSubscription<PlaybackState>? _playbackStateSub;
  late final Future<void> _startup;
  Future<void> _transportActions = Future<void>.value();
  var _seekIntent = 0;
  var _transportIntent = 0;
  TtsAudioHandler? _audioHandler;
  var _revealPosition = 0;
  String? _fallbackBoundaryText;
  List<TextWordBoundary>? _fallbackBoundaries;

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
      setState(() => _isPlaying = playing);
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
    _audioHandler?.resetStopSequence();
    final intent = ++_seekIntent;
    ref.read(ttsCancelSeekSignalProvider.notifier).state++;
    try {
      await _queueTransport(() async {
        await _startup;
        if (!mounted) return;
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
    _transportIntent++;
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
        final cues = ref.read(wordCuesProvider);
        if (cues.isNotEmpty) {
          ref.read(currentWordIndexProvider.notifier).state =
              wordIndexForChunkPosition(
            chunkIndex: chunk,
            position: audioHandler.position,
            cues: cues,
          );
        }
        ref.read(ttsStatusProvider.notifier).state = 'Stopped';
        setState(() {
          _isPlaying = false;
          _revealPosition++;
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

    final wordIndex = ref.watch(currentWordIndexProvider);
    final voiceBackend = ref.watch(
      ttsConfigProvider.select((config) => config.voice.backend),
    );
    final approximateTiming = ref.watch(wordTimingApproximateProvider);
    final boundaries = ref.watch(wordBoundariesProvider);
    if (boundaries.isEmpty && _fallbackBoundaryText != widget.text) {
      _fallbackBoundaryText = widget.text;
      _fallbackBoundaries = computeWordBoundaries(widget.text);
    }
    final effectiveBoundaries =
        boundaries.isEmpty ? _fallbackBoundaries! : boundaries;
    final status = ref.watch(ttsStatusProvider);
    final totalWords = effectiveBoundaries.length;
    final activeWordIndex =
        totalWords == 0 ? 0 : wordIndex.clamp(0, totalWords - 1).toInt();
    final currentWord = totalWords == 0 ? 0 : activeWordIndex + 1;
    final currentWordText = totalWords == 0
        ? ''
        : widget.text.substring(
            effectiveBoundaries[activeWordIndex].start,
            effectiveBoundaries[activeWordIndex].end,
          );
    final progressValue = totalWords == 0
        ? 0.0
        : (currentWord / totalWords).clamp(0.0, 1.0).toDouble();
    return Scaffold(
      appBar: AppBar(title: const Text('Streaming Playback')),
      bottomNavigationBar: SafeArea(
        minimum: const EdgeInsets.fromLTRB(16, 8, 16, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'Word $currentWord of $totalWords',
              key: const Key('player.progress'),
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 6),
            LinearProgressIndicator(
              key: const Key('player.seekbar'),
              value: progressValue,
              minHeight: 6,
              borderRadius: BorderRadius.circular(999),
            ),
            const SizedBox(height: 12),
            const PlaybackPreferenceControls(),
            const SizedBox(height: 12),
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
              ],
            ),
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
              style: Theme.of(context).textTheme.bodyMedium,
            ),
            if (voiceBackend != TtsEngineBackend.fliteClassic ||
                approximateTiming) ...[
              const SizedBox(height: 4),
              Text(
                'Word timing is approximate.',
                key: const Key('player.approximate_timing'),
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
            if (currentWordText.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(
                'Reading: $currentWordText',
                key: const Key('player.current_word'),
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
            const SizedBox(height: 12),
            Expanded(
              child: _HighlightedText(
                key: const Key('player.highlight.text'),
                text: widget.text,
                activeIndex: activeWordIndex,
                revealPosition: _revealPosition,
                boundaries: effectiveBoundaries,
                onWordTap: _seekToWord,
              ),
            ),
          ],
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
    required this.revealPosition,
    required this.boundaries,
    required this.onWordTap,
  });

  final String text;
  final int activeIndex;
  final int revealPosition;
  final List<TextWordBoundary> boundaries;
  final ValueChanged<int> onWordTap;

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
    if (oldWidget.revealPosition != widget.revealPosition ||
        oldWidget.activeIndex != widget.activeIndex) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _revealActiveWord());
    }
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  void _revealActiveWord() {
    if (!mounted ||
        !_scrollController.hasClients ||
        widget.boundaries.isEmpty) {
      return;
    }
    final paragraph = _findRenderParagraph(context.findRenderObject());
    if (paragraph == null) return;
    final viewport = RenderAbstractViewport.maybeOf(paragraph);
    if (viewport == null) return;
    final boundary = widget.boundaries[widget.activeIndex];
    final boxes = paragraph.getBoxesForSelection(
      TextSelection(baseOffset: boundary.start, extentOffset: boundary.end),
    );
    if (boxes.isEmpty) return;
    final position = _scrollController.position;
    final rect = boxes.first.toRect();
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
        widget.onWordTap(wordIndex);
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
    if (widget.boundaries.isEmpty) {
      return SingleChildScrollView(
        child: Text(widget.text, style: Theme.of(context).textTheme.bodyLarge),
      );
    }
    final active = widget.boundaries[widget.activeIndex];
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
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapUp: _handleTapUp,
          child: _HighlightLayer(
            sentence: TextSelection(
                baseOffset: sentenceStart, extentOffset: sentenceEnd),
            word: TextSelection(
                baseOffset: active.start, extentOffset: active.end),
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
    required this.colors,
    required super.child,
  });

  final TextSelection sentence;
  final TextSelection word;
  final ColorScheme colors;

  @override
  HighlightRenderBox createRenderObject(BuildContext context) =>
      HighlightRenderBox(sentence: sentence, word: word, colors: colors);

  @override
  void updateRenderObject(
      BuildContext context, HighlightRenderBox renderObject) {
    renderObject
      ..sentence = sentence
      ..word = word
      ..colors = colors;
  }
}

@visibleForTesting
class HighlightRenderBox extends RenderProxyBox {
  HighlightRenderBox({
    required TextSelection sentence,
    required TextSelection word,
    required ColorScheme colors,
  })  : _sentence = sentence,
        _word = word,
        _colors = colors;

  TextSelection _sentence;
  TextSelection _word;
  ColorScheme _colors;
  _HighlightShape? _sentenceShape;

  TextSelection get sentence => _sentence;
  TextSelection get word => _word;
  ColorScheme get colors => _colors;

  set sentence(TextSelection value) {
    if (_sentence == value) return;
    _sentence = value;
    _sentenceShape = null;
    markNeedsPaint();
  }

  set word(TextSelection value) {
    if (_word == value) return;
    _word = value;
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
    final wordShape = _HighlightShape(paragraph.getBoxesForSelection(_word));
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
    paintBackground(wordShape, _colors.primary);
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
    paintForeground(wordShape, _colors.onPrimary);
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
