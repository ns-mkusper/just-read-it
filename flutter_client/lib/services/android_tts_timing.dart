import 'text_analysis.dart';

/// Raw Android onRangeStart arguments. Some Android file-synthesis
/// implementations deliver these in a different order than the documented API.
class AndroidSpeechRange {
  const AndroidSpeechRange(this.start, this.end, this.frame);

  final int start;
  final int end;
  final int frame;
}

/// Returns individual word markers on which every valid interpretation agrees.
/// Missing and multiword ranges are left unresolved; invalid sequences are
/// rejected rather than used as anchors.
List<SpokenWordTiming> androidWordTimings({
  required String text,
  required List<AndroidSpeechRange> ranges,
  required int sampleRate,
  required Duration duration,
}) {
  final words = computeWordBoundaries(text);
  if (words.isEmpty ||
      ranges.isEmpty ||
      sampleRate <= 0 ||
      duration <= Duration.zero) {
    return const [];
  }

  // Some engines report UTF-16 offsets, others report Unicode code points.
  final codePointOffsets = <int>[0];
  var offset = 0;
  for (final rune in text.runes) {
    offset += rune > 0xffff ? 2 : 1;
    codePointOffsets.add(offset);
  }
  final candidates = <List<Duration?>>[];
  for (final permuted in [false, true]) {
    for (final codePoints in [false, true]) {
      final starts = List<Duration?>.filled(words.length, null);
      var valid = true;
      var lastFrame = -1;
      var lastEnd = 0;
      for (final range in ranges) {
        var start = permuted ? range.end : range.start;
        var end = permuted ? range.frame : range.end;
        final frame = permuted ? range.start : range.frame;
        if (start < 0 ||
            end <= start ||
            frame <= lastFrame ||
            frame < 0 ||
            frame * 1000000 >= duration.inMicroseconds * sampleRate) {
          valid = false;
          break;
        }
        lastFrame = frame;
        if (codePoints) {
          if (end >= codePointOffsets.length) {
            valid = false;
            break;
          }
          start = codePointOffsets[start];
          end = codePointOffsets[end];
        } else if (end > text.length ||
            _splitsSurrogatePair(text, start) ||
            _splitsSurrogatePair(text, end)) {
          valid = false;
          break;
        }
        if (start < lastEnd) {
          valid = false;
          break;
        }
        lastEnd = end;
        final matchingWords = <int>[];
        for (var i = 0; i < words.length; i++) {
          if (start < words[i].end && end > words[i].start) {
            matchingWords.add(i);
          }
        }
        if (matchingWords.length == 1) {
          final word = matchingWords.single;
          if (starts[word] != null) {
            valid = false;
            break;
          }
          starts[word] = Duration(
            microseconds: (frame * 1000000 ~/ sampleRate),
          );
        }
      }
      if (!valid) continue;
      Duration? previous;
      for (final start in starts) {
        if (start == null) continue;
        if (previous != null && start <= previous) {
          valid = false;
          break;
        }
        previous = start;
      }
      if (valid) candidates.add(starts);
    }
  }
  if (candidates.isEmpty) return const [];
  final agreed = List<Duration?>.filled(words.length, null);
  for (var i = 0; i < words.length; i++) {
    final start = candidates.first[i];
    if (start != null &&
        candidates.every((candidate) => candidate[i] == start)) {
      agreed[i] = start;
    }
  }
  final timedWords = <int>[
    for (var i = 0; i < words.length; i++)
      if (agreed[i] != null) i,
  ];
  return [
    for (var i = 0; i < timedWords.length; i++)
      SpokenWordTiming(
        textStart: words[timedWords[i]].start,
        textEnd: words[timedWords[i]].end,
        start: agreed[timedWords[i]]!,
        end: i + 1 < timedWords.length ? agreed[timedWords[i + 1]]! : duration,
      ),
  ];
}

bool _splitsSurrogatePair(String text, int offset) {
  if (offset <= 0 || offset >= text.length) return false;
  final before = text.codeUnitAt(offset - 1);
  final after = text.codeUnitAt(offset);
  return before >= 0xd800 &&
      before <= 0xdbff &&
      after >= 0xdc00 &&
      after <= 0xdfff;
}
