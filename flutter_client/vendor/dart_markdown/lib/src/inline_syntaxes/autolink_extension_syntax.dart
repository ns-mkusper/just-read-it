// Copyright (c) 2022, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

import '../ast.dart';
import '../charcode.dart';
import '../helpers/extensions.dart';
import '../parsers/inline_parser.dart';
import '../syntax.dart';

/// Matches autolinks like `http://foo.com` and `foo@bar.com`.
class AutolinkExtensionSyntax extends InlineSyntax {
  static const _linkPattern =
      // Autolinks can only come at the beginning of a line, after whitespace,
      // or any of the delimiting characters *, _, ~, and (.
      r'(?<=^|[\s*_~(>])'

      // Explicit URL schemes may use single-label hosts and bracketed IPv6.
      // Validate the authority with Uri before consuming the match.
      r'(?:(?:(?:https?|ftp):\/\/)[^\s<]+'
      r'|www\.(?:[-_a-z0-9]+\.)*(?:[-a-z0-9]+\.[-a-z0-9]+)[^\s<]*)'

      // Trailing punctuation (specifically, ?, !, ., ,, :, *, _, and ~) will
      // not be considered part of the autolink, though they may be included in
      // the interior of the link. See
      // https://github.github.com/gfm/#extended-autolink-path-validation.
      '(?<![?!.,:*_~])';

  // An extended email autolink, see
  // https://github.github.com/gfm/#extended-email-autolink.
  static const _emailPattern =
      r'[-_.+a-z0-9]+@(?:[-_a-z0-9]+\.)+[-_a-z0-9]*[a-z0-9](?![-_])';

  AutolinkExtensionSyntax({
    bool enableLink = true,
    bool enableEmail = true,
  })  : assert(enableLink == true || enableEmail == true),
        super(RegExp(
          '(${enableLink ? _linkPattern : ''})'
          '|(${enableEmail ? _emailPattern : ''})',
          multiLine: true,
          caseSensitive: false,
        ));

  @override
  InlineElement? parse(InlineParser parser, Match match) {
    final text = match.match;

    int consumeLength;
    var isEmail = false;
    if (match[2] == null) {
      consumeLength = _getConsumeLength(text);
    } else {
      consumeLength = text.length;
      isEmail = true;
    }

    var destination = text.substring(0, consumeLength);
    if (isEmail) {
      destination = 'mailto:$destination';
    } else if (!destination
        .startsWith(RegExp(r'(https?|ftp):\/\/', caseSensitive: false))) {
      destination = 'http://$destination';
    }
    if (!isEmail && !_validUrl(destination)) return null;
    final spans = parser.consumeBy(consumeLength);
    final children = spans.map(Text.fromSpan).toList();
    return InlineElement(
      'autolinkExtension',
      children: children,
      start: children.first.start,
      end: children.last.end,
      attributes: {'destination': destination},
    );
  }

  bool _validUrl(String destination) {
    final uri = Uri.tryParse(destination);
    if (uri == null || !uri.hasAuthority || uri.host.isEmpty) return false;
    final host = uri.host;
    if (host.contains(':')) return true; // Uri validates bracketed IPv6.
    if (host.length > 253) return false;
    for (final label in host.split('.')) {
      if (label.isEmpty ||
          label.length > 63 ||
          label.startsWith('-') ||
          label.endsWith('-')) {
        return false;
      }
      for (final char in label.codeUnits) {
        if (!(char >= 0x30 && char <= 0x39) &&
            !(char >= 0x41 && char <= 0x5a) &&
            !(char >= 0x61 && char <= 0x7a) &&
            char != 0x2d &&
            char != 0x5f) {
          return false;
        }
      }
    }
    return true;
  }

  int _getConsumeLength(String text) {
    var spareLength = 0;

    // When an autolink ends in `)`, see
    // https://github.github.com/gfm/#example-624.
    if (text.endsWith(')')) {
      final match = RegExp(r'(\(.*)?(\)+)$').firstMatch(text)!;

      if (match[1] == null) {
        spareLength = match[2]!.length;
      } else {
        final segment = match.match;
        var parenCount = 0;
        for (var i = 0; i < segment.length; i++) {
          final char = segment.codeUnitAt(i);
          if (char == $lparen) {
            parenCount++;
          } else if (char == $rparen) {
            parenCount--;
          }
        }
        if (parenCount < 0) {
          spareLength = parenCount.abs();
        }
      }
    }
    // If an autolink ends in a semicolon `;`, see
    // https://github.github.com/gfm/#example-626
    else if (text.endsWith(';')) {
      final match = RegExp(r'&[0-9a-z]+;$').firstMatch(text);
      if (match != null) {
        spareLength = match.match.length;
      }
    }

    return text.length - spareLength;
  }
}
