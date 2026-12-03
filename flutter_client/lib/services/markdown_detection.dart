/// Returns whether text contains at least two distinct Markdown signals.
///
/// This is a paste-detection heuristic, not a Markdown parser. Repeating a
/// single kind of syntax does not increase the signal count.
bool looksLikeMarkdown(String text) {
  var signals = 0;
  for (final pattern in _markdownSignals) {
    if (pattern.hasMatch(text) && ++signals >= 2) return true;
  }
  return false;
}

final _markdownSignals = <RegExp>[
  // ATX headings, with up to three spaces of indentation.
  RegExp(r'^[ ]{0,3}#{1,6}[ \t]+\S', multiLine: true),
  // Unordered or ordered list items, with nonempty content.
  RegExp(r'^[ ]{0,3}(?:[-+*]|\d{1,9}[.)])[ \t]+\S', multiLine: true),
  RegExp(r'(^|[^\\])\[[^\]\r\n]+\]\([^\s()]+\)', multiLine: true),
  RegExp(r'^[ ]{0,3}(?:`{3,}|~{3,})[^\r\n]*\r?$', multiLine: true),
  RegExp(
    r'(^|[^\\*])\*\*(?=[^\s*])(?:[^*\r\n]*?[^\s*])?\*\*'
    r'|(^|[^\w\\])__(?=[^\s_])(?:[^_\r\n]*?[^\s_])?__(?!\w)'
    r'|(^|[^\w\\])_(?=[^\s_])(?:[^_\r\n]*?[^\s_])?_(?!\w)',
    multiLine: true,
  ),
  // A header row and delimiter row distinguish tables from ordinary pipes.
  RegExp(
    r'^[ ]{0,3}\|?[^|\r\n]+\|[^\r\n]*\r?\n'
    r'[ ]{0,3}\|?[ \t]*:?-{3,}:?[ \t]*\|'
    r'(?:[ \t]*:?-{3,}:?[ \t]*\|)*'
    r'[ \t]*:?-{3,}:?[ \t]*\|?[ \t]*\r?$',
    multiLine: true,
  ),
];
