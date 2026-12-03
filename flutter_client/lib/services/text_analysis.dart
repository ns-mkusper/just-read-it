import 'dart:math';

import 'package:flutter/services.dart';

/// Represents the character range for a single word token.
class TextWordBoundary {
  const TextWordBoundary({
    required this.index,
    required this.start,
    required this.end,
  });

  final int index;
  final int start;
  final int end;
}

/// Represents the playback window for a single word.
///
/// [start] and [end] are positions on the whole media item's advertised
/// timeline. [localStart] and [localEnd] are positions inside [chunkIndex]. For
/// single-file playback these values are identical. For chunked queue playback,
/// seeking must use the chunk-local values so just_audio jumps to the selected
/// queued audio item instead of treating the offset as part of the current item.
class WordCue {
  const WordCue({
    required this.wordIndex,
    required this.start,
    required this.end,
    this.chunkIndex = 0,
    this.hasSourceTiming = false,
    Duration? localStart,
    Duration? localEnd,
  })  : localStart = localStart ?? start,
        localEnd = localEnd ?? end;

  final int wordIndex;
  final Duration start;
  final Duration end;
  final int chunkIndex;
  final Duration localStart;
  final Duration localEnd;

  /// Whether the start came from synthesis rather than an estimate.
  final bool hasSourceTiming;

  bool contains(Duration position) {
    return position >= start && position < end;
  }
}

class SpokenWordTiming {
  const SpokenWordTiming({
    required this.textStart,
    required this.textEnd,
    required this.start,
    required this.end,
    this.hasReliableEnd = true,
  });

  final int textStart;
  final int textEnd;

  /// Source-reported onset, independent of whether an end is known.
  final Duration start;

  /// The source interval end, or a measured upper bound when the end is unknown.
  final Duration end;

  /// Whether [end] can be used as the end of an active highlight.
  final bool hasReliableEnd;
}

/// Exact text offsets and source timings for one queued synthesis request.
class SourceTimingChunk {
  SourceTimingChunk({
    required this.textStart,
    required this.textLength,
    List<SpokenWordTiming> timings = const [],
  }) : timings = List.unmodifiable(timings);

  final int textStart;
  final int textLength;
  final List<SpokenWordTiming> timings;
}

/// Reject ambiguous or malformed source sequences rather than guessing.
List<SpokenWordTiming> validatedSourceTimings({
  required String text,
  required Duration duration,
  required List<SpokenWordTiming> timings,
}) {
  var previousTextEnd = 0;
  var previousEnd = Duration.zero;
  for (final timing in timings) {
    if (timing.textStart < previousTextEnd ||
        timing.textEnd <= timing.textStart ||
        timing.textEnd > text.length ||
        _splitsUtf16Pair(text, timing.textStart) ||
        _splitsUtf16Pair(text, timing.textEnd) ||
        timing.start < previousEnd ||
        timing.end <= timing.start ||
        timing.end > duration) {
      return const [];
    }
    previousTextEnd = timing.textEnd;
    previousEnd = timing.end;
  }
  return List.unmodifiable(timings);
}

bool _splitsUtf16Pair(String text, int offset) {
  if (offset <= 0 || offset >= text.length) return false;
  final before = text.codeUnitAt(offset - 1);
  final after = text.codeUnitAt(offset);
  return before >= 0xd800 &&
      before <= 0xdbff &&
      after >= 0xdc00 &&
      after <= 0xdfff;
}

/// The source range active at this chunk-local position, or null when no
/// reliable highlight interval covers it.
TextRange? sourceRangeAtPosition(SourceTimingChunk chunk, Duration position) {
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
  if (!timing.hasReliableEnd || position >= timing.end) return null;
  return TextRange(
      start: chunk.textStart + timing.textStart,
      end: chunk.textStart + timing.textEnd);
}

/// Returns the source range with the latest start at or before [position].
///
/// Timings must be ordered and validated. Ends do not affect this lookup; the
/// caller handles stop, seek, and chunk changes.
TextRange? sourceRangeAtOrBeforePosition(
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
  return TextRange(
      start: chunk.textStart + timing.textStart,
      end: chunk.textStart + timing.textEnd);
}

int? firstWordForSourceRange(TextRange range, List<TextWordBoundary> words) {
  var low = 0;
  var high = words.length;
  while (low < high) {
    final mid = (low + high) ~/ 2;
    if (words[mid].end <= range.start) {
      low = mid + 1;
    } else {
      high = mid;
    }
  }
  return low < words.length && words[low].start < range.end ? low : null;
}

/// A tap is seekable only when one source range covers the whole display word.
/// The onset remains seekable even if the end of the interval is unknown.
SpokenWordTiming? sourceTimingForWord(
    SourceTimingChunk chunk, TextWordBoundary word) {
  final start = word.start - chunk.textStart;
  final end = word.end - chunk.textStart;
  SpokenWordTiming? match;
  for (final timing in chunk.timings) {
    if (timing.textStart <= start && timing.textEnd >= end) {
      if (match != null) return null;
      match = timing;
    }
  }
  return match;
}

/// Replaces estimated cues with ordered timings from the synthesized audio.
/// With [allowPartial], missing starts are interpolated between source anchors
/// and chunk boundaries; those starts remain estimates.
List<WordCue> alignChunkWordCues({
  required List<WordCue> cues,
  required List<String> chunks,
  required List<List<SpokenWordTiming>> timings,
  bool allowPartial = false,
}) {
  final result = List<WordCue>.of(cues);
  final cuesByChunk = <int, List<WordCue>>{};
  for (final cue in cues) {
    cuesByChunk.putIfAbsent(cue.chunkIndex, () => []).add(cue);
  }
  for (var chunkIndex = 0;
      chunkIndex < chunks.length && chunkIndex < timings.length;
      chunkIndex++) {
    final chunkCues = cuesByChunk[chunkIndex] ?? const <WordCue>[];
    final boundaries = computeWordBoundaries(chunks[chunkIndex]);
    if (chunkCues.isEmpty || chunkCues.length != boundaries.length) continue;
    final starts = List<Duration?>.filled(boundaries.length, null);
    var valid = true;
    if (allowPartial) {
      for (final timing in timings[chunkIndex]) {
        if (timing.textStart < 0 ||
            timing.textEnd <= timing.textStart ||
            timing.textEnd > chunks[chunkIndex].length ||
            timing.end <= timing.start ||
            timing.end > chunkCues.last.localEnd) {
          valid = false;
          break;
        }
        final matches = <int>[
          for (var i = 0; i < boundaries.length; i++)
            if (timing.textStart < boundaries[i].end &&
                timing.textEnd > boundaries[i].start)
              i,
        ];
        if (matches.length != 1 || starts[matches.single] != null) {
          valid = false;
          break;
        }
        starts[matches.single] = timing.start;
      }
    } else {
      for (var i = 0; i < boundaries.length; i++) {
        final boundary = boundaries[i];
        final matches = timings[chunkIndex].where((timing) =>
            timing.textStart < boundary.end && timing.textEnd > boundary.start);
        if (matches.isEmpty) break;
        starts[i] = matches.first.start;
      }
    }
    if (!valid ||
        starts.every((start) => start == null) ||
        (!allowPartial && starts.any((start) => start == null))) {
      continue;
    }
    final sourceStarts = starts.map((start) => start != null).toList();
    Duration? lastAnchor;
    for (final start in starts) {
      if (start == null) continue;
      if (start < Duration.zero ||
          start >= chunkCues.last.localEnd ||
          (lastAnchor != null && start <= lastAnchor)) {
        valid = false;
        break;
      }
      lastAnchor = start;
    }
    if (!valid) continue;

    // Fill each run between anchors. Before the first anchor, start at zero;
    // after the last one, use the chunk end as the right-hand boundary.
    var leftIndex = -1;
    var leftMicros = 0;
    for (var rightIndex = 0; rightIndex <= starts.length; rightIndex++) {
      if (rightIndex < starts.length && starts[rightIndex] == null) continue;
      final rightMicros = rightIndex == starts.length
          ? chunkCues.last.localEnd.inMicroseconds
          : starts[rightIndex]!.inMicroseconds;
      final firstMissing = leftIndex + 1;
      final missing = rightIndex - firstMissing;
      if (missing > 0) {
        final intervals = leftIndex < 0 ? missing : missing + 1;
        final available = rightMicros - leftMicros;
        if (available < intervals) {
          valid = false;
          break;
        }
        for (var j = 0; j < missing; j++) {
          final step = leftIndex < 0 ? j : j + 1;
          starts[firstMissing + j] = Duration(
            microseconds: leftMicros + available * step ~/ intervals,
          );
        }
      }
      leftIndex = rightIndex;
      leftMicros = rightMicros;
    }
    if (!valid) continue;
    for (var i = 0; i < starts.length; i++) {
      if (starts[i] == null ||
          starts[i]! < Duration.zero ||
          starts[i]! >= chunkCues.last.localEnd ||
          (i > 0 && starts[i]! <= starts[i - 1]!)) {
        valid = false;
        break;
      }
    }
    if (!valid) continue;
    final globalOffset = chunkCues.first.start - chunkCues.first.localStart;
    for (var i = 0; i < chunkCues.length; i++) {
      final previous = chunkCues[i];
      final end =
          i + 1 < starts.length ? starts[i + 1]! : chunkCues.last.localEnd;
      result[previous.wordIndex] = WordCue(
        wordIndex: previous.wordIndex,
        chunkIndex: chunkIndex,
        start: globalOffset + starts[i]!,
        end: globalOffset + end,
        localStart: starts[i],
        localEnd: end,
        hasSourceTiming: sourceStarts[i],
      );
    }
  }
  return result;
}

/// A chunk is fully source-timed only if every one of its cues has an anchor.
Set<int> fullySourceTimedChunks(List<WordCue> cues) {
  final complete = <int, bool>{};
  for (final cue in cues) {
    complete[cue.chunkIndex] =
        (complete[cue.chunkIndex] ?? true) && cue.hasSourceTiming;
  }
  return {
    for (final entry in complete.entries)
      if (entry.value) entry.key
  };
}

/// A seek target that can be passed directly to the audio layer.
class WordSeekTarget {
  const WordSeekTarget({required this.position, this.chunkIndex});

  final Duration position;
  final int? chunkIndex;
}

List<TextWordBoundary> computeWordBoundaries(String text) {
  final length = text.length;
  var offset = 0;
  while (offset < length && _isTokenWhitespace(text.codeUnitAt(offset))) {
    offset++;
  }
  if (offset == length) return const [];

  final boundaries = <TextWordBoundary>[];
  while (offset < length) {
    var start = offset;
    while (offset < length && !_isTokenWhitespace(text.codeUnitAt(offset))) {
      offset++;
    }
    var end = offset;
    // All recognized speech characters are single UTF-16 code units. Scanning
    // only the token edges preserves internal punctuation without allocating a
    // substring or decoding every rune.
    while (start < end && !_isSpeechRune(text.codeUnitAt(start))) {
      start++;
    }
    if (start < end) {
      while (!_isSpeechRune(text.codeUnitAt(end - 1))) {
        end--;
      }
      boundaries.add(
        TextWordBoundary(index: boundaries.length, start: start, end: end),
      );
    }
    while (offset < length && _isTokenWhitespace(text.codeUnitAt(offset))) {
      offset++;
    }
  }
  return boundaries;
}

// ECMAScript whitespace, matching the previous RegExp(r'\S+') tokenizer.
bool _isTokenWhitespace(int codeUnit) {
  if (codeUnit <= 0x20) {
    return codeUnit == 0x20 || (codeUnit >= 0x09 && codeUnit <= 0x0d);
  }
  if (codeUnit < 0x00a0) return false;
  return codeUnit == 0x00a0 ||
      codeUnit == 0x1680 ||
      (codeUnit >= 0x2000 && codeUnit <= 0x200a) ||
      codeUnit == 0x2028 ||
      codeUnit == 0x2029 ||
      codeUnit == 0x202f ||
      codeUnit == 0x205f ||
      codeUnit == 0x3000 ||
      codeUnit == 0xfeff;
}

bool _isSpeechRune(int rune) {
  return (rune >= 0x30 && rune <= 0x39) ||
      (rune >= 0x41 && rune <= 0x5a) ||
      (rune >= 0x61 && rune <= 0x7a) ||
      (rune >= 0xc0 && rune <= 0xd6) ||
      (rune >= 0xd8 && rune <= 0xf6) ||
      (rune >= 0xf8 && rune <= 0x2af);
}

List<WordCue> buildWordCues(int wordCount, Duration totalDuration) {
  if (wordCount <= 0 || totalDuration.inMicroseconds == 0) {
    return [];
  }
  return _buildCuesForWindow(
    wordOffset: 0,
    wordCount: wordCount,
    chunkIndex: 0,
    globalStart: Duration.zero,
    localStart: Duration.zero,
    duration: totalDuration,
  );
}

/// Builds a whole-document word timeline from actual per-chunk durations.
///
/// The previous highlighter treated every word as having the same duration
/// across the entire document. That drifts badly for chunked playback because
/// the media player reports a chunk-local position while each queued audio file
/// has its own measured duration. This timeline keeps the UI's global progress
/// and each queued item's seek/highlight position tied to measured audio
/// durations whenever they are available.
List<WordCue> buildChunkedWordCues({
  required List<int> chunkWordCounts,
  required List<Duration> chunkDurations,
  required Duration fallbackTotalDuration,
}) {
  if (chunkWordCounts.isEmpty) {
    return const [];
  }
  final totalWords = chunkWordCounts.fold<int>(0, (sum, count) => sum + count);
  if (totalWords <= 0) {
    return const [];
  }

  final cues = <WordCue>[];
  var wordOffset = 0;
  var globalStart = Duration.zero;
  for (var chunkIndex = 0; chunkIndex < chunkWordCounts.length; chunkIndex++) {
    final wordCount = chunkWordCounts[chunkIndex];
    if (wordCount <= 0) continue;
    final duration = chunkIndex < chunkDurations.length
        ? chunkDurations[chunkIndex]
        : estimateChunkDuration(
            chunkIndex: chunkIndex,
            chunkWordCounts: chunkWordCounts,
            fallbackTotalDuration: fallbackTotalDuration,
          );
    final safeDuration = duration > Duration.zero
        ? duration
        : estimateChunkDuration(
            chunkIndex: chunkIndex,
            chunkWordCounts: chunkWordCounts,
            fallbackTotalDuration: fallbackTotalDuration,
          );
    final chunkCues = _buildCuesForWindow(
      wordOffset: wordOffset,
      wordCount: wordCount,
      chunkIndex: chunkIndex,
      globalStart: globalStart,
      localStart: Duration.zero,
      duration: safeDuration,
    );
    cues.addAll(chunkCues);
    wordOffset += wordCount;
    globalStart += safeDuration;
  }
  return cues;
}

List<WordCue> _buildCuesForWindow({
  required int wordOffset,
  required int wordCount,
  required int chunkIndex,
  required Duration globalStart,
  required Duration localStart,
  required Duration duration,
}) {
  if (wordCount <= 0 || duration.inMicroseconds == 0) {
    return const [];
  }
  final cues = <WordCue>[];
  final stepMicros = max(duration.inMicroseconds ~/ wordCount, 1);
  for (var i = 0; i < wordCount; i++) {
    final startMicros = i * stepMicros;
    final endMicros = min((i + 1) * stepMicros, duration.inMicroseconds);
    final localCueStart = localStart + Duration(microseconds: startMicros);
    final localCueEnd = localStart + Duration(microseconds: endMicros);
    cues.add(
      WordCue(
        wordIndex: wordOffset + i,
        start: globalStart + Duration(microseconds: startMicros),
        end: globalStart + Duration(microseconds: endMicros),
        chunkIndex: chunkIndex,
        localStart: localCueStart,
        localEnd: localCueEnd,
      ),
    );
  }
  if (cues.isNotEmpty) {
    final last = cues.last;
    cues[cues.length - 1] = WordCue(
      wordIndex: last.wordIndex,
      start: last.start,
      end: globalStart + duration,
      chunkIndex: last.chunkIndex,
      localStart: last.localStart,
      localEnd: localStart + duration,
    );
  }
  return cues;
}

int wordIndexForPosition(Duration position, List<WordCue> cues) {
  if (cues.isEmpty) {
    return 0;
  }
  var low = 0;
  var high = cues.length - 1;
  while (low <= high) {
    final mid = low + ((high - low) >> 1);
    final cue = cues[mid];
    if (position < cue.start) {
      high = mid - 1;
    } else if (position >= cue.end) {
      low = mid + 1;
    } else {
      return cue.wordIndex;
    }
  }
  if (position < cues.first.start) {
    return cues.first.wordIndex;
  }
  return cues.last.wordIndex;
}

int wordIndexForChunkPosition({
  required int chunkIndex,
  required Duration position,
  required List<WordCue> cues,
}) {
  if (cues.isEmpty) {
    return 0;
  }
  // Cues are ordered by chunk and then by local position. Avoid scanning and
  // allocating a list of every cue on each playback-position update.
  var low = 0;
  var high = cues.length;
  while (low < high) {
    final mid = low + ((high - low) >> 1);
    if (cues[mid].chunkIndex < chunkIndex) {
      low = mid + 1;
    } else {
      high = mid;
    }
  }
  final first = low;
  if (first == cues.length || cues[first].chunkIndex != chunkIndex) {
    return wordIndexForPosition(position, cues);
  }
  high = cues.length;
  while (low < high) {
    final mid = low + ((high - low) >> 1);
    if (cues[mid].chunkIndex <= chunkIndex) {
      low = mid + 1;
    } else {
      high = mid;
    }
  }
  final last = low - 1;
  low = first;
  high = last;
  while (low <= high) {
    final mid = low + ((high - low) >> 1);
    final cue = cues[mid];
    if (position < cue.localStart) {
      high = mid - 1;
    } else if (position >= cue.localEnd) {
      low = mid + 1;
    } else {
      return cue.wordIndex;
    }
  }
  return position < cues[first].localStart
      ? cues[first].wordIndex
      : cues[last].wordIndex;
}

WordSeekTarget? seekTargetForWord(int wordIndex, List<WordCue> cues) {
  if (cues.isEmpty) {
    return null;
  }
  final clamped = wordIndex.clamp(cues.first.wordIndex, cues.last.wordIndex);
  for (final cue in cues) {
    if (cue.wordIndex == clamped) {
      return WordSeekTarget(
        position: cue.localStart,
        chunkIndex: cue.chunkIndex,
      );
    }
  }
  return WordSeekTarget(
    position: cues.last.localStart,
    chunkIndex: cues.last.chunkIndex,
  );
}

Duration estimateChunkDuration({
  required int chunkIndex,
  required List<int> chunkWordCounts,
  required Duration fallbackTotalDuration,
}) {
  final totalWords = chunkWordCounts.fold<int>(0, (sum, count) => sum + count);
  if (totalWords <= 0 || fallbackTotalDuration <= Duration.zero) {
    return const Duration(seconds: 15);
  }
  final safeIndex = chunkIndex.clamp(0, chunkWordCounts.length - 1);
  final estimatedMs = fallbackTotalDuration.inMilliseconds *
      chunkWordCounts[safeIndex] /
      totalWords;
  return Duration(milliseconds: estimatedMs.round().clamp(1000, 600000));
}
