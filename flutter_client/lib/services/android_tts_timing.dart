import 'text_analysis.dart';

/// Raw Android onRangeStart arguments. Some Android file-synthesis
/// implementations deliver these in a different order than the documented API.
class AndroidSpeechRange {
  const AndroidSpeechRange(this.start, this.end, this.frame);

  final int start;
  final int end;
  final int frame;
}

/// Accept only unambiguous, complete word markers from the synthesized file.
/// A single marker spanning multiple words cannot supply individual seek points.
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
  final candidates = <List<SpokenWordTiming>>[];
  for (final permuted in [false, true]) {
    for (final codePoints in [false, true]) {
      final starts = List<Duration?>.filled(words.length, null);
      var valid = true;
      var lastFrame = -1;
      for (final range in ranges) {
        var start = permuted ? range.end : range.start;
        var end = permuted ? range.frame : range.end;
        final frame = permuted ? range.start : range.frame;
        if (start < 0 ||
            end <= start ||
            frame < lastFrame ||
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
        } else if (end > text.length) {
          valid = false;
          break;
        }
        int? matchingWord;
        for (var i = 0; i < words.length; i++) {
          if (start < words[i].end && end > words[i].start) {
            if (matchingWord != null) {
              valid = false;
              break;
            }
            matchingWord = i;
          }
        }
        if (!valid) break;
        if (matchingWord != null) {
          if (starts[matchingWord] != null) {
            valid = false;
            break;
          }
          starts[matchingWord] = Duration(
            microseconds: (frame * 1000000 ~/ sampleRate),
          );
        }
      }
      if (!valid || starts.any((start) => start == null)) continue;
      for (var i = 1; i < starts.length; i++) {
        if (starts[i]! <= starts[i - 1]!) valid = false;
      }
      if (!valid) continue;
      candidates.add([
        for (var i = 0; i < words.length; i++)
          SpokenWordTiming(
            textStart: words[i].start,
            textEnd: words[i].end,
            start: starts[i]!,
            end: i + 1 < words.length ? starts[i + 1]! : duration,
          ),
      ]);
    }
  }
  if (candidates.isEmpty) return const [];
  final chosen = candidates.first;
  for (final candidate in candidates.skip(1)) {
    for (var i = 0; i < chosen.length; i++) {
      if (candidate[i].start != chosen[i].start) return const [];
    }
  }
  return chosen;
}
