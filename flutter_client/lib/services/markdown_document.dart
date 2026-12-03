import 'package:collection/collection.dart';
import 'package:dart_markdown/dart_markdown.dart' as md;

enum MarkdownRunKind { copied, decoded, generated }

enum MarkdownBlockKind {
  paragraph,
  heading,
  listItem,
  tableRow,
  codeBlock,
  other
}

enum MarkdownStyleKind { heading, emphasis, strong, strikethrough, link, code }

/// Half-open UTF-16 code-unit range in the string identified by its field.
class MarkdownRange {
  const MarkdownRange(this.start, this.end)
      : assert(start >= 0),
        assert(end >= start);

  final int start;
  final int end;

  bool get isEmpty => start == end;

  @override
  bool operator ==(Object other) =>
      other is MarkdownRange && start == other.start && end == other.end;

  @override
  int get hashCode => Object.hash(start, end);

  @override
  String toString() => '[$start, $end)';
}

/// A provenance atom. Generated speech may point to a display anchor, but never
/// claims that the generated words were present in the source.
class MarkdownRun {
  const MarkdownRun({
    required this.kind,
    this.sourceRange,
    this.displayRange,
    this.speechRange,
    this.displayAnchor,
  })  : _linearDisplayAnchor = false,
        _codeOrdinal = false;

  const MarkdownRun._linearAnchor({
    required this.speechRange,
    required this.displayAnchor,
  })  : kind = MarkdownRunKind.generated,
        sourceRange = null,
        displayRange = null,
        _linearDisplayAnchor = true,
        _codeOrdinal = false;

  const MarkdownRun._codeOrdinal({
    required this.displayRange,
    required this.speechRange,
  })  : kind = MarkdownRunKind.generated,
        sourceRange = null,
        displayAnchor = null,
        _linearDisplayAnchor = false,
        _codeOrdinal = true;

  final MarkdownRunKind kind;
  final MarkdownRange? sourceRange;
  final MarkdownRange? displayRange;
  final MarkdownRange? speechRange;
  final MarkdownRange? displayAnchor;
  final bool _linearDisplayAnchor;
  final bool _codeOrdinal;
}

class MarkdownStyle {
  const MarkdownStyle(this.kind, this.displayRange, {this.headingLevel});

  final MarkdownStyleKind kind;
  final MarkdownRange displayRange;
  final int? headingLevel;
}

class MarkdownBlock {
  const MarkdownBlock({
    required this.kind,
    required this.sourceRange,
    required this.displayRange,
    required this.speechRange,
    required this.pauseBefore,
    required this.pauseAfter,
  });

  final MarkdownBlockKind kind;
  final MarkdownRange sourceRange;
  final MarkdownRange displayRange;
  final MarkdownRange speechRange;
  final Duration pauseBefore;
  final Duration pauseAfter;
}

/// Immutable projections of one source snapshot. Parsing throws [FormatException]
/// rather than returning invented provenance for unsupported parser output.
class MarkdownDocument {
  MarkdownDocument._({
    required this.source,
    required this.displayText,
    required this.speech,
    required List<MarkdownRun> runs,
    required List<MarkdownStyle> styles,
    required List<MarkdownBlock> blocks,
  })  : runs = List.unmodifiable(runs),
        styles = List.unmodifiable(styles),
        blocks = List.unmodifiable(blocks) {
    var speechEnd = 0;
    var displayEnd = 0;
    for (final run in runs) {
      final spoken = run.speechRange;
      if (spoken != null) {
        if (spoken.start < speechEnd) {
          throw StateError('Markdown speech runs are not ordered');
        }
        speechEnd = spoken.end;
      }
      final shown = run.displayRange;
      if (shown != null) {
        if (shown.start < displayEnd) {
          throw StateError('Markdown display runs overlap or are not ordered');
        }
        displayEnd = shown.end;
      }
    }
    _speechRuns =
        List.unmodifiable(runs.where((run) => run.speechRange != null));
    _directRuns = List.unmodifiable(runs
        .where((run) => run.displayRange != null && run.speechRange != null));
    _anchorSpans = _buildAnchorSpans(runs);
    _codeTargets = _buildCodeTargets(blocks);
  }

  factory MarkdownDocument.parse(String source) =>
      _MarkdownBuilder(source).build();

  final String source;
  final String displayText;
  final String speech;
  final List<MarkdownRun> runs;
  final List<MarkdownStyle> styles;
  final List<MarkdownBlock> blocks;

  // Emission order makes speech and direct display runs disjoint and ordered.
  // Generated anchors can overlap, so they have a separate interval index.
  late final List<MarkdownRun> _speechRuns;
  late final List<MarkdownRun> _directRuns;
  late final List<_IndexedTarget> _anchorSpans;
  late final List<_IndexedTarget> _codeTargets;

  List<MarkdownRange> displayRangesForSpeech(MarkdownRange speechRange) =>
      _rangesForSpeech(speechRange, display: true);

  List<MarkdownRange> sourceRangesForSpeech(MarkdownRange speechRange) =>
      _rangesForSpeech(speechRange, display: false);

  List<MarkdownRange> _rangesForSpeech(MarkdownRange query,
      {required bool display}) {
    if (query.start < 0 ||
        query.end > speech.length ||
        query.isEmpty ||
        _splitsPair(speech, query.start) ||
        _splitsPair(speech, query.end)) {
      return const [];
    }
    final result = <MarkdownRange>[];
    var low = 0;
    var high = _speechRuns.length;
    while (low < high) {
      final middle = (low + high) ~/ 2;
      if (_speechRuns[middle].speechRange!.end <= query.start) {
        low = middle + 1;
      } else {
        high = middle;
      }
    }
    for (var i = low; i < _speechRuns.length; i++) {
      final run = _speechRuns[i];
      final spoken = run.speechRange!;
      if (spoken.start >= query.end) break;
      final target =
          display ? (run.displayRange ?? run.displayAnchor) : run.sourceRange;
      if (target == null || target.isEmpty) continue;
      if ((run.kind == MarkdownRunKind.copied ||
              (display && run._linearDisplayAnchor)) &&
          target.end - target.start == spoken.end - spoken.start) {
        final start = query.start > spoken.start ? query.start : spoken.start;
        final end = query.end < spoken.end ? query.end : spoken.end;
        result.add(MarkdownRange(target.start + start - spoken.start,
            target.start + end - spoken.start));
      } else {
        result.add(target);
      }
    }
    return List.unmodifiable(result);
  }

  /// Returns null for unmapped display text. When a display anchor has several
  /// spoken occurrences, returns the first speech offset; the audio layer must
  /// still verify that it has a source timing for that occurrence.
  /// A code-block tap moves to the first subsequent spoken block, never to an
  /// invented code timing.
  int? speechOffsetForDisplay(int displayOffset) {
    if (displayOffset < 0 ||
        displayOffset >= displayText.length ||
        _splitsPair(displayText, displayOffset)) {
      return null;
    }
    final code = _targetAt(_codeTargets, displayOffset);

    var low = 0;
    var high = _directRuns.length;
    while (low < high) {
      final middle = (low + high) ~/ 2;
      if (_directRuns[middle].displayRange!.end <= displayOffset) {
        low = middle + 1;
      } else {
        high = middle;
      }
    }
    if (low < _directRuns.length) {
      final run = _directRuns[low];
      final shown = run.displayRange!;
      if (shown.start <= displayOffset && (code == null || run._codeOrdinal)) {
        final spoken = run.speechRange!;
        return run.kind == MarkdownRunKind.copied &&
                shown.end - shown.start == spoken.end - spoken.start
            ? spoken.start + displayOffset - shown.start
            : spoken.start;
      }
    }
    if (code != null) return code.speechOffset;
    return _targetAt(_anchorSpans, displayOffset)?.at(displayOffset);
  }
}

class _IndexedTarget {
  const _IndexedTarget(this.range, this.speechOffset, {this.linearBias});
  final MarkdownRange range;
  final int? speechOffset;
  final int? linearBias;

  int? at(int offset) =>
      linearBias == null ? speechOffset : offset + linearBias!;
}

class _AnchorInterval {
  const _AnchorInterval(this.range, this.speechOffset, this.linear);
  final MarkdownRange range;
  final int speechOffset;
  final bool linear;
}

_IndexedTarget? _targetAt(List<_IndexedTarget> targets, int offset) {
  var low = 0;
  var high = targets.length;
  while (low < high) {
    final middle = (low + high) ~/ 2;
    if (targets[middle].range.end <= offset) {
      low = middle + 1;
    } else {
      high = middle;
    }
  }
  if (low == targets.length || targets[low].range.start > offset) return null;
  return targets[low];
}

// Sweep overlapping anchors into disjoint spans. The heap supplies the earliest
// speech offset for each span, even when a header is spoken many times.
List<_IndexedTarget> _buildAnchorSpans(List<MarkdownRun> runs) {
  final intervals = <_AnchorInterval>[];
  final boundaries = <int>[];
  for (final run in runs) {
    final anchor = run.displayAnchor;
    final spoken = run.speechRange;
    if (anchor == null || anchor.isEmpty || spoken == null) continue;
    intervals
        .add(_AnchorInterval(anchor, spoken.start, run._linearDisplayAnchor));
    boundaries.addAll([anchor.start, anchor.end]);
  }
  intervals.sort((a, b) => a.range.start.compareTo(b.range.start));
  boundaries.sort();
  final active = HeapPriorityQueue<_AnchorInterval>(
      (a, b) => a.speechOffset.compareTo(b.speechOffset));
  final result = <_IndexedTarget>[];
  var next = 0;
  for (var i = 0; i + 1 < boundaries.length; i++) {
    final start = boundaries[i];
    while (next < intervals.length && intervals[next].range.start <= start) {
      active.add(intervals[next++]);
    }
    while (active.isNotEmpty && active.first.range.end <= start) {
      active.removeFirst();
    }
    final end = boundaries[i + 1];
    if (end == start || active.isEmpty) continue;
    final speechOffset = active.first.speechOffset;
    final bias =
        active.first.linear ? speechOffset - active.first.range.start : null;
    if (result.isNotEmpty &&
        result.last.range.end == start &&
        result.last.speechOffset == speechOffset &&
        result.last.linearBias == bias) {
      result[result.length - 1] = _IndexedTarget(
          MarkdownRange(result.last.range.start, end), speechOffset,
          linearBias: bias);
    } else {
      result.add(_IndexedTarget(MarkdownRange(start, end), speechOffset,
          linearBias: bias));
    }
  }
  return List.unmodifiable(result);
}

List<_IndexedTarget> _buildCodeTargets(List<MarkdownBlock> blocks) {
  var previousEnd = 0;
  for (final block in blocks) {
    if (block.displayRange.start < previousEnd) {
      throw StateError('Markdown display blocks overlap or are not ordered');
    }
    previousEnd = block.displayRange.end;
  }
  final reversed = <_IndexedTarget>[];
  int? nextReadable;
  for (final block in blocks.reversed) {
    if (block.kind == MarkdownBlockKind.codeBlock) {
      if (!block.displayRange.isEmpty) {
        reversed.add(_IndexedTarget(block.displayRange, nextReadable));
      }
    } else if (!block.speechRange.isEmpty) {
      nextReadable = block.speechRange.start;
    }
  }
  return List.unmodifiable(reversed.reversed);
}

bool _isEntityToken(String token) {
  for (var i = 1; i < token.length - 1; i++) {
    final ch = token.codeUnitAt(i);
    if (!(ch >= 0x30 && ch <= 0x39) &&
        !(ch >= 0x41 && ch <= 0x5a) &&
        !(ch >= 0x61 && ch <= 0x7a) &&
        ch != 0x23) {
      return false;
    }
  }
  return true;
}

int _unitWidth(String text, int offset) {
  final unit = text.codeUnitAt(offset);
  if (unit >= 0xd800 && unit <= 0xdbff && offset + 1 < text.length) {
    final next = text.codeUnitAt(offset + 1);
    if (next >= 0xdc00 && next <= 0xdfff) return 2;
  }
  return 1;
}

bool _splitsPair(String text, int offset) {
  if (offset <= 0 || offset >= text.length) return false;
  final a = text.codeUnitAt(offset - 1), b = text.codeUnitAt(offset);
  return a >= 0xd800 && a <= 0xdbff && b >= 0xdc00 && b <= 0xdfff;
}

class _TableHeader {
  const _TableHeader(this.speech, this.runs, this.range);
  final String speech;
  final List<MarkdownRun> runs;
  final MarkdownRange range;
}

class _MarkdownBuilder {
  _MarkdownBuilder(this.source)
      : offsets = <int>[],
        _escapes = <int>{} {
    final out = StringBuffer();
    offsets.add(0);
    for (var i = 0; i < source.length;) {
      final unit = source.codeUnitAt(i);
      if (unit == 13) {
        i++;
        if (i < source.length && source.codeUnitAt(i) == 10) i++;
        out.write('\n');
        offsets.add(i);
      } else {
        out.writeCharCode(unit);
        offsets.add(++i);
      }
    }
    normalized = out.toString();
  }

  _MarkdownBuilder._projection(_MarkdownBuilder other)
      : source = other.source,
        normalized = other.normalized,
        offsets = other.offsets,
        _escapes = other._escapes;

  final String source;
  late final String normalized;
  late final md.Markdown _markdown;
  final List<int> offsets;
  final _display = StringBuffer();
  final _speech = StringBuffer();
  final _runs = <MarkdownRun>[];
  final _styles = <MarkdownStyle>[];
  final _blocks = <MarkdownBlock>[];
  final Set<int> _escapes;

  MarkdownDocument build() {
    _markdown = md.Markdown(enableEmoji: false, enableFootnote: true);
    final nodes = _markdown.parse(normalized);
    for (final node in nodes) {
      _collectEscapes(node);
    }
    for (final node in nodes) {
      _visitBlock(node);
    }
    return MarkdownDocument._(
        source: source,
        displayText: _display.toString(),
        speech: _speech.toString(),
        runs: _runs,
        styles: _styles,
        blocks: _blocks);
  }

  MarkdownRange _sourceRange(int start, int end) {
    if (start < 0 ||
        end < start ||
        end >= offsets.length ||
        _splitsPair(normalized, start) ||
        _splitsPair(normalized, end)) {
      throw const FormatException(
          'Parser returned an invalid UTF-16 source range');
    }
    return MarkdownRange(offsets[start], offsets[end]);
  }

  void _collectEscapes(md.Node node) {
    if (node is md.Element) {
      for (final marker in node.markers) {
        if (marker.text == r'\') _escapes.add(marker.start.offset);
      }
      for (final md.Node child in node.children) {
        _collectEscapes(child);
      }
    }
  }

  void _emit(String value,
      {MarkdownRange? sourceRange,
      bool display = true,
      bool speak = true,
      MarkdownRunKind kind = MarkdownRunKind.copied,
      MarkdownRange? anchor,
      bool linearAnchor = false,
      bool codeOrdinal = false}) {
    if (value.isEmpty || (!display && !speak)) return;
    final d = display
        ? MarkdownRange(_display.length, _display.length + value.length)
        : null;
    final s = speak
        ? MarkdownRange(_speech.length, _speech.length + value.length)
        : null;
    if (linearAnchor &&
        (kind != MarkdownRunKind.generated ||
            sourceRange != null ||
            d != null ||
            s == null ||
            anchor == null ||
            anchor.end - anchor.start != value.length)) {
      throw StateError('Invalid linear Markdown display anchor');
    }
    if (codeOrdinal &&
        (kind != MarkdownRunKind.generated ||
            sourceRange != null ||
            d == null ||
            s == null ||
            anchor != null ||
            linearAnchor)) {
      throw StateError('Invalid Markdown code ordinal');
    }
    if (display) _display.write(value);
    if (speak) _speech.write(value);
    _runs.add(codeOrdinal
        ? MarkdownRun._codeOrdinal(displayRange: d, speechRange: s)
        : linearAnchor
            ? MarkdownRun._linearAnchor(speechRange: s, displayAnchor: anchor)
            : MarkdownRun(
                kind: kind,
                sourceRange: sourceRange,
                displayRange: d,
                speechRange: s,
                displayAnchor: anchor));
  }

  void _visitBlock(md.Node node, {String? leadingNumber}) {
    if (node is md.Text) {
      _block(node, MarkdownBlockKind.paragraph, leadingNumber: leadingNumber);
      return;
    }
    if (node is! md.Element) {
      throw const FormatException('Unknown Markdown node');
    }
    switch (node.type) {
      case 'linkReferenceDefinition':
      case 'footnoteReference':
      case 'blankLine':
        return;
      case 'thematicBreak':
        if (leadingNumber != null) {
          _block(node, MarkdownBlockKind.listItem,
              leadingNumber: leadingNumber);
        }
        _blocks.add(MarkdownBlock(
            kind: MarkdownBlockKind.other,
            sourceRange: _sourceRange(node.start.offset, node.end.offset),
            displayRange: MarkdownRange(_display.length, _display.length),
            speechRange: MarkdownRange(_speech.length, _speech.length),
            pauseBefore: Duration.zero,
            pauseAfter: const Duration(milliseconds: 400)));
        return;
      case 'htmlBlock':
        _htmlBlock(node, leadingNumber: leadingNumber);
        return;
      case 'table':
        _table(node, leadingNumber: leadingNumber);
        return;
      case 'paragraph':
        _block(node, MarkdownBlockKind.paragraph, leadingNumber: leadingNumber);
      case 'atxHeading':
      case 'setextHeading':
        _block(node, MarkdownBlockKind.heading, leadingNumber: leadingNumber);
      case 'listItem':
        _listItem(node, leadingNumber: leadingNumber);
      case 'tableRow':
        _block(node, MarkdownBlockKind.tableRow, leadingNumber: leadingNumber);
      case 'fencedCodeBlock':
      case 'indentedCodeBlock':
        _block(node, MarkdownBlockKind.codeBlock, leadingNumber: leadingNumber);
      default:
        var pending = leadingNumber;
        for (final md.Node child in node.children) {
          final previousCount = _blocks.length;
          _visitBlock(child, leadingNumber: pending);
          if (_blocks.length != previousCount) pending = null;
        }
    }
  }

  void _table(md.Element table, {String? leadingNumber}) {
    final headers = <_TableHeader>[];
    final heads = table.children
        .whereType<md.Element>()
        .where((n) => n.type == 'tableHead');
    final bodies = table.children
        .whereType<md.Element>()
        .where((n) => n.type == 'tableBody');
    final bodyRows = [
      for (final body in bodies) ...body.children.whereType<md.Element>()
    ];
    for (final head in heads) {
      for (final row in head.children.whereType<md.Element>()) {
        _block(row, MarkdownBlockKind.tableRow,
            displayOnly: bodyRows.isNotEmpty,
            collectHeaders: headers,
            leadingNumber: leadingNumber);
        leadingNumber = null;
      }
    }
    for (final row in bodyRows) {
      _block(row, MarkdownBlockKind.tableRow,
          rowHeaders: headers, leadingNumber: leadingNumber);
      leadingNumber = null;
    }
  }

  void _htmlBlock(md.Element block, {String? leadingNumber}) {
    final spans = <md.UnparsedContent>[];
    for (final child in block.children) {
      if (child is! md.Text) {
        throw const FormatException('HTML block has no source text');
      }
      spans.add(md.UnparsedContent.fromSpan(child));
    }
    final nodes = md.InlineParser(spans, _markdown).parse();
    for (final node in nodes) {
      _collectEscapes(node);
    }
    _block(block, MarkdownBlockKind.paragraph,
        contents: nodes, leadingNumber: leadingNumber);
  }

  void _listItem(md.Element item, {String? leadingNumber}) {
    final ownNumber = item.attributes['number'];
    var pending = leadingNumber == null
        ? ownNumber
        : ownNumber == null
            ? leadingNumber
            : '$leadingNumber. $ownNumber';
    final group = <md.Node>[];
    void flush() {
      if (group.isEmpty) return;
      _block(item, MarkdownBlockKind.listItem,
          contents: List.of(group), leadingNumber: pending);
      pending = null;
      group.clear();
    }

    for (final md.Node child in item.children) {
      if (child is md.Element && child.isBlock && child.type != 'paragraph') {
        flush();
        final previousCount = _blocks.length;
        _visitBlock(child, leadingNumber: pending);
        if (_blocks.length != previousCount) pending = null;
      } else {
        group.add(child);
      }
    }
    flush();
  }

  void _block(md.Node node, MarkdownBlockKind kind,
      {List<md.Node>? contents,
      bool displayOnly = false,
      String? leadingNumber,
      List<_TableHeader>? rowHeaders,
      List<_TableHeader>? collectHeaders}) {
    if (_blocks.isNotEmpty && _display.isNotEmpty) {
      _emit('\n', kind: MarkdownRunKind.generated, speak: false);
    }
    if ((!displayOnly || leadingNumber != null) && _speech.isNotEmpty) {
      _emit('\n', kind: MarkdownRunKind.generated, display: false);
    }
    final d = _display.length, s = _speech.length;
    if (leadingNumber != null) {
      _emit('$leadingNumber. ',
          kind: MarkdownRunKind.generated,
          codeOrdinal: kind == MarkdownBlockKind.codeBlock);
    }
    if (contents == null) {
      _inline(node,
          codeBlock: kind == MarkdownBlockKind.codeBlock,
          displayOnly: displayOnly,
          rowHeaders: rowHeaders,
          collectHeaders: collectHeaders);
    } else {
      for (var i = 0; i < contents.length; i++) {
        if (i > 0 &&
            contents[i] is md.Element &&
            (contents[i] as md.Element).type == 'paragraph') {
          _emit(' ', kind: MarkdownRunKind.generated);
        }
        _inline(contents[i], codeBlock: false);
      }
    }
    final dr = MarkdownRange(d, _display.length);
    if (kind == MarkdownBlockKind.codeBlock) {
      _emit('Code block, skipped',
          display: false,
          kind: MarkdownRunKind.generated,
          anchor: dr.isEmpty ? null : dr);
    }
    final sr = MarkdownRange(s, _speech.length);
    if (kind == MarkdownBlockKind.heading &&
        node is md.Element &&
        !dr.isEmpty) {
      _styles.add(MarkdownStyle(MarkdownStyleKind.heading, dr,
          headingLevel: int.tryParse(node.attributes['level'] ?? '')));
    }
    if (kind == MarkdownBlockKind.codeBlock && !dr.isEmpty) {
      _styles.add(MarkdownStyle(MarkdownStyleKind.code, dr));
    }
    _blocks.add(MarkdownBlock(
        kind: kind,
        sourceRange: _sourceRange(
            contents != null &&
                    contents.isNotEmpty &&
                    (node as md.Element).children.first != contents.first
                ? contents.first.start.offset
                : node.start.offset,
            contents != null && contents.isNotEmpty
                ? contents.last.end.offset
                : node.end.offset),
        displayRange: dr,
        speechRange: sr,
        pauseBefore: kind == MarkdownBlockKind.heading
            ? Duration(
                milliseconds: switch (int.tryParse(
                    (node as md.Element).attributes['level'] ?? '')) {
                1 => 900,
                2 => 750,
                _ => 600
              })
            : Duration.zero,
        pauseAfter: switch (kind) {
          MarkdownBlockKind.heading => const Duration(milliseconds: 300),
          MarkdownBlockKind.listItem ||
          MarkdownBlockKind.tableRow =>
            const Duration(milliseconds: 250),
          MarkdownBlockKind.codeBlock => Duration.zero,
          _ => const Duration(milliseconds: 400),
        }));
  }

  String _imageAltText(md.Node node, {bool inCode = false}) {
    if (node is md.Text) {
      return inCode
          ? node.textContent
          : md.decodeHtmlCharacters(node.textContent);
    }
    if (node is! md.Element ||
        node.type == 'rawHtml' ||
        node.type == 'footnote') {
      return '';
    }
    if (node.type == 'hardLineBreak' || node.type == 'softLineBreak') {
      return ' ';
    }
    return node.children
        .map((child) =>
            _imageAltText(child, inCode: inCode || node.type == 'codeSpan'))
        .join();
  }

  void _emitHeader(_TableHeader header) {
    for (final run in header.runs) {
      final speechRange = run.speechRange;
      if (speechRange == null) continue;
      final localAnchor = run.displayRange ?? run.displayAnchor;
      final anchor = localAnchor == null
          ? null
          : MarkdownRange(header.range.start + localAnchor.start,
              header.range.start + localAnchor.end);
      final linear = run.kind == MarkdownRunKind.copied &&
          run.displayRange != null &&
          run.displayRange!.end - run.displayRange!.start ==
              speechRange.end - speechRange.start;
      _emit(header.speech.substring(speechRange.start, speechRange.end),
          display: false,
          kind: MarkdownRunKind.generated,
          anchor: anchor,
          linearAnchor: linear);
    }
    _emit(': ',
        display: false, kind: MarkdownRunKind.generated, anchor: header.range);
  }

  void _inline(md.Node node,
      {required bool codeBlock,
      bool inlineCode = false,
      bool displayOnly = false,
      bool insideImage = false,
      List<_TableHeader>? rowHeaders,
      List<_TableHeader>? collectHeaders}) {
    if (node is md.Text) {
      _text(node,
          codeBlock: codeBlock,
          inlineCode: inlineCode,
          displayOnly: displayOnly);
      return;
    }
    if (node is! md.Element) {
      throw const FormatException('Unknown inline Markdown node');
    }
    if (node.type == 'rawHtml' || node.type == 'footnote') return;
    if (node.type == 'image' && _imageAltText(node).trim().isEmpty) return;
    if (node.type == 'hardLineBreak' || node.type == 'softLineBreak') {
      _emit(' ',
          sourceRange: _sourceRange(node.start.offset, node.end.offset),
          speak: !codeBlock && !displayOnly,
          kind: MarkdownRunKind.decoded);
      return;
    }
    final begin = _display.length;
    final isAutoLink =
        node.type == 'autolink' || node.type == 'autolinkExtension';
    final autoUri =
        isAutoLink ? Uri.tryParse(node.attributes['destination'] ?? '') : null;
    final autoDomain = autoUri != null &&
            (autoUri.scheme == 'http' ||
                autoUri.scheme == 'https' ||
                autoUri.scheme == 'ftp') &&
            autoUri.host.isNotEmpty
        ? autoUri.host
        : null;
    final isImage = node.type == 'image';
    final prefixIndex = isImage && !insideImage && !codeBlock && !displayOnly
        ? _runs.length
        : -1;
    if (prefixIndex >= 0) {
      _emit('Image: ', display: false, kind: MarkdownRunKind.generated);
    }
    for (var i = 0; i < node.children.length; i++) {
      if (node.type == 'tableRow' && i > 0) {
        _emit(' | ', speak: false, kind: MarkdownRunKind.generated);
        if (!displayOnly) {
          _emit(', ', display: false, kind: MarkdownRunKind.generated);
        }
      }
      if (rowHeaders != null &&
          i < rowHeaders.length &&
          !displayOnly &&
          rowHeaders[i].speech.trim().isNotEmpty) {
        _emitHeader(rowHeaders[i]);
      }
      final cellStart = _display.length;
      _inline(node.children[i],
          codeBlock: codeBlock,
          displayOnly: displayOnly || autoDomain != null,
          insideImage: insideImage || isImage,
          inlineCode: inlineCode || node.type == 'codeSpan');
      if (collectHeaders != null) {
        final cellRange = MarkdownRange(cellStart, _display.length);
        final preview = _MarkdownBuilder._projection(this);
        preview._inline(node.children[i], codeBlock: false);
        final expected =
            _display.toString().substring(cellRange.start, cellRange.end);
        if (preview._display.toString() != expected) {
          throw const FormatException(
              'Table header projection is inconsistent');
        }
        collectHeaders.add(_TableHeader(preview._speech.toString(),
            List.unmodifiable(preview._runs), cellRange));
      }
    }
    final range = MarkdownRange(begin, _display.length);
    if (prefixIndex >= 0 && !range.isEmpty) {
      final old = _runs[prefixIndex];
      _runs[prefixIndex] = MarkdownRun(
          kind: old.kind, speechRange: old.speechRange, displayAnchor: range);
    }
    if (autoDomain != null && !codeBlock && !displayOnly) {
      _emit('link to $autoDomain',
          display: false,
          kind: MarkdownRunKind.generated,
          anchor: range.isEmpty ? null : range);
    }
    if (!range.isEmpty) {
      final style = switch (node.type) {
        'emphasis' => MarkdownStyleKind.emphasis,
        'strongEmphasis' => MarkdownStyleKind.strong,
        'strikethrough' => MarkdownStyleKind.strikethrough,
        'link' || 'autolink' || 'autolinkExtension' => MarkdownStyleKind.link,
        'codeSpan' => MarkdownStyleKind.code,
        _ => null,
      };
      if (style != null) _styles.add(MarkdownStyle(style, range));
    }
  }

  void _text(md.Text node,
      {required bool codeBlock,
      required bool inlineCode,
      required bool displayOnly}) {
    final start = node.start.offset, end = node.end.offset;
    if (start < 0 ||
        end < start ||
        end > normalized.length ||
        normalized.substring(start, end) != node.text) {
      throw const FormatException(
          'Parser returned text without exact provenance');
    }
    if (node.textContent != node.text && !inlineCode) {
      throw const FormatException(
          'Parser returned transformed text without provenance');
    }
    var i = 0;
    while (i < node.text.length) {
      final absolute = start + i;
      if (_escapes.contains(absolute - 1)) {
        final width = _unitWidth(node.text, i);
        _emit(node.text.substring(i, i + width),
            sourceRange: _sourceRange(absolute - 1, absolute + width),
            speak: !codeBlock && !displayOnly,
            kind: MarkdownRunKind.decoded);
        i += width;
        continue;
      }
      final ch = node.text.codeUnitAt(i);
      if (ch == 10) {
        final range = _sourceRange(absolute, absolute + 1);
        _emit(codeBlock ? '\n' : ' ',
            sourceRange: range,
            speak: !codeBlock && !displayOnly,
            kind: codeBlock && range.end - range.start == 1
                ? MarkdownRunKind.copied
                : MarkdownRunKind.decoded);
        i++;
        continue;
      }
      if (ch == 38 && !inlineCode && !codeBlock) {
        final semicolon = node.text.indexOf(';', i + 1);
        if (semicolon >= 0 && semicolon - i <= 32) {
          final token = node.text.substring(i, semicolon + 1);
          final decoded =
              _isEntityToken(token) ? md.decodeHtmlCharacters(token) : token;
          if (decoded != token) {
            _emit(decoded,
                sourceRange: _sourceRange(absolute, start + semicolon + 1),
                kind: MarkdownRunKind.decoded,
                speak: !displayOnly);
            i = semicolon + 1;
            continue;
          }
        }
      }
      var j = i + _unitWidth(node.text, i);
      while (j < node.text.length &&
          node.text.codeUnitAt(j) != 10 &&
          (inlineCode || codeBlock || node.text.codeUnitAt(j) != 38) &&
          !_escapes.contains(start + j - 1)) {
        j += _unitWidth(node.text, j);
      }
      final range = _sourceRange(absolute, start + j);
      final value = node.text.substring(i, j);
      _emit(value,
          sourceRange: range,
          speak: !codeBlock && !displayOnly,
          kind: range.end - range.start == value.length
              ? MarkdownRunKind.copied
              : MarkdownRunKind.decoded);
      i = j;
    }
  }
}
