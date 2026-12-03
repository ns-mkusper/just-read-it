// Copyright (c) 2012, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import 'package:source_span/source_span.dart';
import '../assets/case_folding.dart';
import '../assets/html_entities.dart';
import '../ast.dart';
import '../line.dart';

/// One or more whitespace, for compressing.
final _oneOrMoreWhitespacePattern = RegExp('[ \n\r\t]+');

/// "Normalizes" a link label, according to the [CommonMark spec].
///
/// [CommonMark spec] https://spec.commonmark.org/0.30/#link-label
String normalizeLinkLabel(String label) {
  final text = label.trim().replaceAll(_oneOrMoreWhitespacePattern, ' ');
  final buffer = StringBuffer();
  for (var i = 0; i < text.length; i++) {
    buffer.write(caseFoldingMap[text[i]] ?? text[i]);
  }
  return buffer.toString();
}

/// Generates a valid HTML anchor from the inner text of [element].
// TODO(Zhiguang): Support unicode text.
String generateAnchorHash(List<Node> nodes) => nodes
    .map((e) => e.textContent
        .toLowerCase()
        .trim()
        .replaceAll(RegExp('[^a-z0-9 _-]'), '')
        .replaceAll(RegExp(r'\s'), '-'))
    .join();

/// Converts string to `List<Line>` lines.
List<Line> stringToLines(String text) {
  final lines = <Line>[];
  var offset = 0;
  var lineNumber = 0;
  while (offset < text.length) {
    final startOffset = offset;
    while (offset < text.length &&
        text.codeUnitAt(offset) != 0x0a &&
        text.codeUnitAt(offset) != 0x0d) {
      offset++;
    }
    final start = SourceLocation(startOffset, column: 0, line: lineNumber);
    final end =
        SourceLocation(offset, column: offset - startOffset, line: lineNumber);
    final content = SourceSpan(start, end, text.substring(startOffset, offset));
    SourceSpan? lineEnding;
    if (offset < text.length) {
      final endingStart = offset++;
      if (text.codeUnitAt(endingStart) == 0x0d &&
          offset < text.length &&
          text.codeUnitAt(offset) == 0x0a) {
        offset++;
      }
      lineEnding = SourceSpan(
          end,
          SourceLocation(offset, column: 0, line: lineNumber + 1),
          text.substring(endingStart, offset));
    }
    lines.add(Line(content, lineEnding: lineEnding));
    lineNumber++;
  }
  return lines;
}

int _validEntityCodePoint(int value) =>
    value == 0 || value > 0x10ffff || (value >= 0xd800 && value <= 0xdfff)
        ? 0xfffd
        : value;

///  Decodes HTML entity and numeric character references, for example decode
/// `&#35` to `#`.
String decodeHtmlCharacters(String input) {
  final pattern = RegExp(
    '&(?:([a-z0-9]+)|#([0-9]{1,7})|#x([a-f0-9]{1,6}));',
    caseSensitive: false,
  );

  return input.replaceAllMapped(pattern, (match) {
    final text = match[0]!;

    // Entity references, see
    // https://spec.commonmark.org/0.30/#entity-references.
    if (match[1] != null) {
      return htmlEntitiesMap[text] ?? text;
    }

    // Decimal numeric character references, see
    // https://spec.commonmark.org/0.30/#decimal-numeric-character-references.
    if (match[2] != null) {
      final value = int.parse(match[2]!);
      return String.fromCharCode(_validEntityCodePoint(value));
    }

    // Hexadecimal numeric character references, see
    // https://spec.commonmark.org/0.30/#hexadecimal-numeric-character-references.
    if (match[3] != null) {
      final value = int.parse(match[3]!, radix: 16);
      return String.fromCharCode(_validEntityCodePoint(value));
    }

    return text;
  });
}
