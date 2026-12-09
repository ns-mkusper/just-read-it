import 'text_analysis.dart';

/// Raw Android onRangeStart arguments. Some Android file-synthesis
/// implementations deliver these in a different order than the documented API.
class AndroidSpeechRange {
  const AndroidSpeechRange(this.start, this.end, this.frame);

  final int start;
  final int end;
  final int frame;
}

/// Returns original engine ranges and source-audio onsets without estimating
/// word positions. End is the next marker or WAV duration as a bound, not an
/// observed word end; an unsafe text gap marks that bound unreliable for
/// highlighting. Disagreement on offsets or the source interval omits a range.
List<SpokenWordTiming> androidWordTimings({
  required String text,
  required List<AndroidSpeechRange> ranges,
  required int sampleRate,
  required Duration duration,
}) {
  if (text.isEmpty ||
      ranges.isEmpty ||
      sampleRate <= 0 ||
      duration <= Duration.zero) {
    return const [];
  }

  final codePointOffsets = <int>[0];
  var offset = 0;
  for (final rune in text.runes) {
    offset += rune > 0xffff ? 2 : 1;
    codePointOffsets.add(offset);
  }
  final candidates = <List<SpokenWordTiming>>[];
  for (final permuted in [false, true]) {
    for (final codePoints in [false, true]) {
      final decoded = <({int start, int end, Duration time})>[];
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
        final time = Duration(microseconds: frame * 1000000 ~/ sampleRate);
        if (start < lastEnd ||
            (decoded.isNotEmpty && time <= decoded.last.time)) {
          valid = false;
          break;
        }
        lastFrame = frame;
        lastEnd = end;
        decoded.add((start: start, end: end, time: time));
      }
      if (!valid) continue;
      candidates.add([
        for (var i = 0; i < decoded.length; i++)
          SpokenWordTiming(
            textStart: decoded[i].start,
            textEnd: decoded[i].end,
            start: decoded[i].time,
            end: i + 1 < decoded.length ? decoded[i + 1].time : duration,
            hasReliableEnd: _isSafeTextGap(
              text,
              decoded[i].end,
              i + 1 < decoded.length ? decoded[i + 1].start : text.length,
            ),
          ),
      ]);
    }
  }
  if (candidates.isEmpty) return const [];
  final result = <SpokenWordTiming>[];
  for (var i = 0; i < ranges.length; i++) {
    final range = candidates.first[i];
    if (candidates.every((candidate) =>
        candidate[i].textStart == range.textStart &&
        candidate[i].textEnd == range.textEnd &&
        candidate[i].start == range.start &&
        candidate[i].end == range.end)) {
      result.add(SpokenWordTiming(
        textStart: range.textStart,
        textEnd: range.textEnd,
        start: range.start,
        end: range.end,
        hasReliableEnd:
            candidates.every((candidate) => candidate[i].hasReliableEnd),
      ));
    }
  }
  return result;
}

final _safeGap = RegExp(r'^\s*$', unicode: true);

bool _isSafeTextGap(String text, int start, int end) =>
    _safeGap.hasMatch(text.substring(start, end));

bool _splitsSurrogatePair(String text, int offset) {
  if (offset <= 0 || offset >= text.length) return false;
  final before = text.codeUnitAt(offset - 1);
  final after = text.codeUnitAt(offset);
  return before >= 0xd800 &&
      before <= 0xdbff &&
      after >= 0xdc00 &&
      after <= 0xdfff;
}
