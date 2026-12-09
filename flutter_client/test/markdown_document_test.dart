import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:just_read_it/services/markdown_document.dart';

void main() {
  test('formats structure, styles and pause metadata', () {
    final doc = MarkdownDocument.parse('# Heading\n\n- *one*\n- ~~two~~');
    expect(doc.displayText, 'Heading\none\ntwo');
    expect(doc.speech, 'Heading\none\ntwo');
    expect(doc.blocks.map((b) => b.kind), [
      MarkdownBlockKind.heading,
      MarkdownBlockKind.listItem,
      MarkdownBlockKind.listItem
    ]);
    expect(doc.blocks.first.pauseBefore, const Duration(milliseconds: 900));
    expect(doc.blocks.first.pauseAfter, const Duration(milliseconds: 300));
    expect(
        doc.styles.map((s) => s.kind),
        containsAll([
          MarkdownStyleKind.heading,
          MarkdownStyleKind.emphasis,
          MarkdownStyleKind.strikethrough
        ]));
    expect(
        doc.styles
            .singleWhere((s) => s.kind == MarkdownStyleKind.heading)
            .headingLevel,
        1);
  });

  test(
      'maps repeated text, escapes, entities and supplementary code points exactly',
      () {
    const source = '😀 same \\* &amp; same';
    final doc = MarkdownDocument.parse(source);
    expect(doc.speech, '😀 same * & same');
    final star = doc.speech.indexOf('*');
    expect(doc.sourceRangesForSpeech(MarkdownRange(star, star + 1)),
        [MarkdownRange(source.indexOf(r'\*'), source.indexOf(r'\*') + 2)]);
    final amp = doc.speech.indexOf('&');
    expect(doc.sourceRangesForSpeech(MarkdownRange(amp, amp + 1)),
        [MarkdownRange(source.indexOf('&amp;'), source.indexOf('&amp;') + 5)]);
    final last = doc.speech.lastIndexOf('same');
    expect(doc.sourceRangesForSpeech(MarkdownRange(last, last + 4)), [
      MarkdownRange(source.lastIndexOf('same'), source.lastIndexOf('same') + 4)
    ]);
    expect(doc.speechOffsetForDisplay(doc.displayText.indexOf('same', 3)), 3);
    expect(doc.speechOffsetForDisplay(1), isNull); // middle of surrogate pair
  });

  test('maps normalized CRLF and CR back to original UTF-16 offsets', () {
    const source = '😀 First\r\nline\r# Next';
    final doc = MarkdownDocument.parse(source);
    expect(doc.displayText, '😀 First line\nNext');
    final line = doc.speech.indexOf('line');
    expect(doc.sourceRangesForSpeech(MarkdownRange(line, line + 4)),
        [MarkdownRange(source.indexOf('line'), source.indexOf('line') + 4)]);
    final space = doc.speech.indexOf(' line');
    expect(doc.sourceRangesForSpeech(MarkdownRange(space, space + 1)),
        [MarkdownRange(source.indexOf('\r\n'), source.indexOf('\r\n') + 2)]);
  });

  test('image prefix is generated and labeled links omit the URL', () {
    const source = '![**cat**](img.png) [site](https://example.org/path)';
    final doc = MarkdownDocument.parse(source);
    expect(doc.displayText, 'cat site');
    expect(doc.speech, 'Image: cat site');
    final prefix = doc.runs.firstWhere((r) => r.speechRange?.start == 0);
    expect(prefix.kind, MarkdownRunKind.generated);
    expect(prefix.sourceRange, isNull);
    expect(prefix.displayAnchor, const MarkdownRange(0, 3));
    expect(doc.styles.map((s) => s.kind), contains(MarkdownStyleKind.link));
    expect(doc.styles.map((s) => s.kind), contains(MarkdownStyleKind.strong));
  });

  test('tables retain escaped and literal backslashes with row boundaries', () {
    const source = '| A | B |\n|---|---|\n| `\\|` | \\z |';
    final doc = MarkdownDocument.parse(source);
    expect(doc.displayText, 'A | B\n| | \\z');
    expect(doc.speech, 'A: |, B: \\z');
    expect(doc.blocks.map((b) => b.kind),
        [MarkdownBlockKind.tableRow, MarkdownBlockKind.tableRow]);
    final pipe = doc.speech.indexOf('|');
    expect(doc.sourceRangesForSpeech(MarkdownRange(pipe, pipe + 1)),
        [MarkdownRange(source.indexOf(r'\|'), source.indexOf(r'\|') + 2)]);
  });

  test('code blocks are visible but their contents are not spoken', () {
    final doc =
        MarkdownDocument.parse('Before\n\n```dart\nprint(1);\n```\n\nAfter');
    expect(doc.displayText, 'Before\nprint(1);\n\nAfter');
    expect(doc.speech, 'Before\nCode block, skipped\nAfter');
    final code = doc.displayText.indexOf('print');
    expect(doc.speechOffsetForDisplay(code), doc.speech.indexOf('After'));
    final block =
        doc.blocks.singleWhere((b) => b.kind == MarkdownBlockKind.codeBlock);
    expect(doc.speech.substring(block.speechRange.start, block.speechRange.end),
        'Code block, skipped');
    expect(doc.sourceRangesForSpeech(block.speechRange), isEmpty);
    expect(MarkdownDocument.parse('```\ncode\n```').speechOffsetForDisplay(0),
        isNull);
  });

  test('nested lists remain separate blocks and preserve reading order', () {
    final doc = MarkdownDocument.parse('- one\n  - nested\n- two');
    expect(doc.displayText, 'one\nnested\ntwo');
    expect(doc.speech, 'one\nnested\ntwo');
    expect(doc.blocks.map((block) => block.kind), [
      MarkdownBlockKind.listItem,
      MarkdownBlockKind.listItem,
      MarkdownBlockKind.listItem
    ]);
  });

  test('inline code is literal, including table backslashes', () {
    final doc = MarkdownDocument.parse('| head |\n|---|\n| `\\\\*` |');
    expect(doc.displayText, 'head\n\\\\*');
    expect(doc.speech, 'head: \\\\*');
    expect(doc.styles.map((style) => style.kind),
        contains(MarkdownStyleKind.code));
  });

  test('reference link and nested image retain exact label sources', () {
    const source =
        '[repeat][id] ![**repeat**][id]\n\n[id]: https://example.org';
    final doc = MarkdownDocument.parse(source);
    expect(doc.displayText, 'repeat repeat');
    expect(doc.speech, 'repeat Image: repeat');
    final imageText = doc.speech.lastIndexOf('repeat');
    final sourceText = source.lastIndexOf('repeat');
    expect(doc.sourceRangesForSpeech(MarkdownRange(imageText, imageText + 6)),
        [MarkdownRange(sourceText, sourceText + 6)]);
  });

  test('entity decoder does not absorb preceding text or split Unicode', () {
    const source = '😀 &bogus &amp; &#x1F642; &#xD800;';
    final doc = MarkdownDocument.parse(source);
    expect(doc.speech, '😀 &bogus & 🙂 �');
    final amp = doc.speech.indexOf('&', doc.speech.indexOf('bogus') + 5);
    expect(doc.sourceRangesForSpeech(MarkdownRange(amp, amp + 1)),
        [MarkdownRange(source.indexOf('&amp;'), source.indexOf('&amp;') + 5)]);
    final emoji = doc.speech.indexOf('🙂');
    expect(doc.sourceRangesForSpeech(MarkdownRange(emoji, emoji + 2)), [
      MarkdownRange(
          source.indexOf('&#x1F642;'), source.indexOf('&#x1F642;') + 9)
    ]);
    expect(doc.sourceRangesForSpeech(MarkdownRange(emoji, emoji + 1)), isEmpty);
  });

  test('autolinks display the URL but speak a generated domain', () {
    const source = 'Visit https://example.org/path now';
    final doc = MarkdownDocument.parse(source);
    expect(doc.displayText, source);
    expect(doc.speech, 'Visit link to example.org now');
    final domain = doc.speech.indexOf('example.org');
    expect(
        doc.sourceRangesForSpeech(MarkdownRange(domain, domain + 11)), isEmpty);
    expect(doc.speechOffsetForDisplay(source.indexOf('https:')),
        doc.speech.indexOf('link to'));
    expect(doc.displayRangesForSpeech(MarkdownRange(domain, domain + 11)),
        [MarkdownRange(source.indexOf('https:'), source.indexOf(' now'))]);
  });

  test('code nested in a list remains visible and unspoken', () {
    final doc =
        MarkdownDocument.parse('- item\n\n  ```\n  code\n  ```\n\n  after');
    expect(doc.speech, 'item\nCode block, skipped\nafter');
    expect(doc.displayText, 'item\ncode\n\nafter');
    expect(doc.speechOffsetForDisplay(doc.displayText.indexOf('code')),
        doc.speech.indexOf('after'));
  });

  test('inline code maps a normalized CRLF to the original line ending', () {
    const source = 'start `a\r\nb` end';
    final doc = MarkdownDocument.parse(source);
    expect(doc.speech, 'start a b end');
    final space = doc.speech.indexOf(' b');
    expect(doc.sourceRangesForSpeech(MarkdownRange(space, space + 1)),
        [MarkdownRange(source.indexOf('\r\n'), source.indexOf('\r\n') + 2)]);
  });

  test('long fixture keeps every run in bounds with exact copied provenance',
      () {
    final source =
        File('test/fixtures/long_markdown_fixture.md').readAsStringSync();
    final doc = MarkdownDocument.parse(source);
    expect(doc.speech, isNotEmpty);
    for (final run in doc.runs) {
      final src = run.sourceRange;
      final display = run.displayRange;
      final speech = run.speechRange;
      if (run.kind == MarkdownRunKind.generated) expect(src, isNull);
      if (src != null) expect(src.end, lessThanOrEqualTo(source.length));
      if (display != null) {
        expect(display.end, lessThanOrEqualTo(doc.displayText.length));
      }
      if (speech != null) {
        expect(speech.end, lessThanOrEqualTo(doc.speech.length));
      }
      if (run.kind == MarkdownRunKind.copied && src != null) {
        final original = source.substring(src.start, src.end);
        if (display != null) {
          expect(
              doc.displayText.substring(display.start, display.end), original);
        }
        if (speech != null) {
          expect(doc.speech.substring(speech.start, speech.end), original);
        }
      }
    }
  });

  test('ordered lists speak rendered ordinals, even when source markers repeat',
      () {
    final doc = MarkdownDocument.parse('3. first\n1. second');
    expect(doc.speech, '3. first\n4. second');
    expect(doc.displayText, '3. first\n4. second');
    final secondNumber = doc.speech.indexOf('4.');
    expect(
        doc.sourceRangesForSpeech(
            MarkdownRange(secondNumber, secondNumber + 2)),
        isEmpty);
  });

  test('empty alt images are skipped and HTML tags and footnotes are removed',
      () {
    final doc = MarkdownDocument.parse(
        '<b>word</b> ![ ](x) tail[^n][^n]\n\n[^n]: note');
    expect(doc.speech, 'word  tail');
    expect(doc.displayText, 'word  tail');
  });

  test('HTML blocks retain text and exact source mapping without tags', () {
    const source = '<div>\nhello &amp; world\n</div>';
    final doc = MarkdownDocument.parse(source);
    expect(doc.speech, ' hello & world ');
    final word = doc.speech.indexOf('hello');
    expect(doc.sourceRangesForSpeech(MarkdownRange(word, word + 5)),
        [MarkdownRange(source.indexOf('hello'), source.indexOf('hello') + 5)]);
  });

  test('horizontal rules contribute silence only', () {
    final doc = MarkdownDocument.parse('one\n\n---\n\ntwo');
    expect(doc.speech, 'one\ntwo');
    final rule =
        doc.blocks.singleWhere((b) => b.kind == MarkdownBlockKind.other);
    expect(rule.speechRange.isEmpty, isTrue);
    expect(rule.pauseAfter, greaterThan(Duration.zero));
  });

  test('table headers are generated speech anchored to the shown header', () {
    final doc = MarkdownDocument.parse(
        '| City | Temp |\n|---|---|\n| Oslo | 5 |\n| Rome | 9 |');
    expect(doc.speech, 'City: Oslo, Temp: 5\nCity: Rome, Temp: 9');
    final header = doc.speech.lastIndexOf('City');
    expect(
        doc.sourceRangesForSpeech(MarkdownRange(header, header + 4)), isEmpty);
    expect(doc.displayRangesForSpeech(MarkdownRange(header, header + 4)),
        [const MarkdownRange(0, 4)]);
    // A repeated generated header deterministically seeks to its first utterance.
    expect(doc.speechOffsetForDisplay(0), doc.speech.indexOf('City'));
    expect(doc.speechOffsetForDisplay(2), doc.speech.indexOf('City') + 2);
  });

  test('headings and rules nested in list items keep their block metadata', () {
    const source = '- item\n\n  # Heading\n\n  text\n\n  ---\n\n  after';
    final doc = MarkdownDocument.parse(source);
    expect(doc.displayText, 'item\nHeading\ntext\nafter');
    expect(doc.speech, 'item\nHeading\ntext\nafter');
    final heading =
        doc.blocks.singleWhere((b) => b.kind == MarkdownBlockKind.heading);
    expect(heading.pauseBefore, const Duration(milliseconds: 900));
    expect(heading.pauseAfter, const Duration(milliseconds: 300));
    expect(
        doc.styles
            .singleWhere((s) => s.kind == MarkdownStyleKind.heading)
            .displayRange,
        MarkdownRange(doc.displayText.indexOf('Heading'),
            doc.displayText.indexOf('Heading') + 7));
    final rule =
        doc.blocks.singleWhere((b) => b.kind == MarkdownBlockKind.other);
    expect(rule.pauseAfter, greaterThan(Duration.zero));
    expect(doc.source.substring(rule.sourceRange.start, rule.sourceRange.end),
        '---');
  });

  test('decoded and HTML-only empty image descriptions never generate speech',
      () {
    for (final source in ['![&#32;](x)', '![<b></b>](x)', '![&nbsp;](x)']) {
      final doc = MarkdownDocument.parse(source);
      expect(doc.speech, isEmpty, reason: source);
      expect(doc.displayText, isEmpty, reason: source);
      expect(doc.runs.where((r) => r.speechRange != null), isEmpty,
          reason: source);
    }
  });

  test('nested images have exactly one prefix and exact alt mappings', () {
    const source = '![outer ![inner](i)](o)';
    final doc = MarkdownDocument.parse(source);
    expect(doc.displayText, 'outer inner');
    expect(doc.speech, 'Image: outer inner');
    final prefix = doc.runs.where((run) =>
        run.kind == MarkdownRunKind.generated &&
        run.speechRange != null &&
        doc.speech.substring(run.speechRange!.start, run.speechRange!.end) ==
            'Image: ');
    expect(prefix, hasLength(1));
    final inner = doc.speech.indexOf('inner');
    expect(doc.sourceRangesForSpeech(MarkdownRange(inner, inner + 5)),
        [MarkdownRange(source.indexOf('inner'), source.indexOf('inner') + 5)]);
  });

  test('ftp and localhost bare URLs speak host and preserve display anchors',
      () {
    const source = 'ftp://example.org/a http://localhost:8080/path';
    final doc = MarkdownDocument.parse(source);
    expect(doc.displayText, source);
    expect(doc.speech, 'link to example.org link to localhost');
    expect(doc.speechOffsetForDisplay(source.indexOf('ftp:')), 0);
    expect(doc.speechOffsetForDisplay(source.indexOf('http:')),
        doc.speech.lastIndexOf('link to'));
    final host = doc.speech.lastIndexOf('localhost');
    expect(doc.sourceRangesForSpeech(MarkdownRange(host, host + 9)), isEmpty);
    expect(doc.displayRangesForSpeech(MarkdownRange(host, host + 9)),
        [MarkdownRange(source.indexOf('http:'), source.length)]);
  });

  test(
      'table header repeats use inline speech rules and preserve display mapping',
      () {
    const source =
        '| https://example.org/a | ![cat](x) |\n|---|---|\n| one | two |\n| three | four |';
    final doc = MarkdownDocument.parse(source);
    expect(doc.speech,
        'link to example.org: one, Image: cat: two\nlink to example.org: three, Image: cat: four');
    final domain = doc.speech.indexOf('example.org');
    final urlStart = doc.displayText.indexOf('https:');
    expect(doc.displayRangesForSpeech(MarkdownRange(domain, domain + 11)),
        [MarkdownRange(urlStart, urlStart + 'https://example.org/a'.length)]);
    final cat = doc.displayText.indexOf('cat');
    expect(doc.speechOffsetForDisplay(cat), doc.speech.indexOf('Image: '));
    final inner = doc.speech.indexOf('cat');
    expect(doc.displayRangesForSpeech(MarkdownRange(inner, inner + 3)),
        [MarkdownRange(cat, cat + 3)]);
  });

  test('URL schemes are case insensitive and punctuation is not swallowed', () {
    const source = '(FTP://Example.org/a), HTTP://LOCALHOST:8080/x!';
    final doc = MarkdownDocument.parse(source);
    expect(doc.displayText, source);
    expect(doc.speech, '(link to example.org), link to localhost!');
    final host = doc.speech.indexOf('example.org');
    expect(doc.displayRangesForSpeech(MarkdownRange(host, host + 11)),
        [MarkdownRange(source.indexOf('FTP:'), source.indexOf('),'))]);
  });

  test('an ordered item starting with a heading preserves its number', () {
    final doc = MarkdownDocument.parse('1. # Heading\n2. text');
    expect(doc.speech, '1. Heading\n2. text');
    expect(doc.displayText, '1. Heading\n2. text');
    final heading = doc.blocks
        .singleWhere((block) => block.kind == MarkdownBlockKind.heading);
    expect(heading.pauseBefore, const Duration(milliseconds: 900));
    expect(doc.styles.where((style) => style.kind == MarkdownStyleKind.heading),
        hasLength(1));
  });

  test('indexed lookups match linear mapping for every range and tap', () {
    final documents = [
      MarkdownDocument.parse(
          '😀 before \\* &amp; **bold**\n\n```\ncode\n```\n\nafter'),
      MarkdownDocument.parse('| ![one **two**](x) | https://example.org/x |\n'
          '|---|---|\n| a | b |\n| c | d |'),
      MarkdownDocument.parse('![one ![two](x)](y) then ftp://localhost:8080/x'),
      MarkdownDocument.parse('```\nfirst\n```\n\n```\nlast\n```'),
    ];
    for (final doc in documents) {
      for (var offset = 0; offset <= doc.displayText.length; offset++) {
        expect(doc.speechOffsetForDisplay(offset), _linearSeek(doc, offset),
            reason: 'display offset $offset in ${doc.source}');
      }
      for (var start = 0; start < doc.speech.length; start++) {
        for (var end = start + 1; end <= doc.speech.length; end++) {
          final query = MarkdownRange(start, end);
          expect(doc.displayRangesForSpeech(query),
              _linearRanges(doc, query, display: true),
              reason: 'display range $query in ${doc.source}');
          expect(doc.sourceRangesForSpeech(query),
              _linearRanges(doc, query, display: false),
              reason: 'source range $query in ${doc.source}');
        }
      }
    }
  });

  test('indexed lookups remain fast across a long formatted document', () {
    final source = List.generate(3000, (i) => 'item **$i**').join(' ');
    final doc = MarkdownDocument.parse(source);
    expect(doc.runs.length, greaterThan(5000));
    final watch = Stopwatch()..start();
    var resolved = 0;
    for (var i = 0; i < 12000; i++) {
      final speechOffset = (i * 37) % doc.speech.length;
      final displayOffset = (i * 53) % doc.displayText.length;
      resolved += doc
          .displayRangesForSpeech(MarkdownRange(speechOffset, speechOffset + 1))
          .length;
      if (doc.speechOffsetForDisplay(displayOffset) != null) resolved++;
    }
    watch.stop();
    expect(resolved, greaterThan(12000));
    expect(watch.elapsed, lessThan(const Duration(seconds: 2)),
        reason: '12000 range and seek lookups took ${watch.elapsed}');
  });

  test('many repeated table anchors retain fast first-occurrence lookup', () {
    final source =
        '| Header |\n|---|\n${List.filled(2000, '| value |').join('\n')}';
    final doc = MarkdownDocument.parse(source);
    expect(doc.speechOffsetForDisplay(0), 0);
    final watch = Stopwatch()..start();
    var sum = 0;
    for (var i = 0; i < 12000; i++) {
      sum += doc.speechOffsetForDisplay(i % 'Header'.length) ?? -1;
    }
    watch.stop();
    expect(sum, 30000);
    expect(watch.elapsed, lessThan(const Duration(seconds: 2)),
        reason: '12000 repeated-anchor lookups took ${watch.elapsed}');
  });

  test('repeated multiword headers map each word and tap precisely', () {
    final doc = MarkdownDocument.parse('| Hello world |\n|---|\n| x |\n| y |');
    expect(doc.speech, 'Hello world: x\nHello world: y');
    final firstWord = doc.speech.indexOf('world');
    final secondWord = doc.speech.lastIndexOf('world');
    final shownWord = doc.displayText.indexOf('world');
    final expected = [MarkdownRange(shownWord, shownWord + 5)];
    expect(doc.displayRangesForSpeech(MarkdownRange(firstWord, firstWord + 5)),
        expected);
    expect(
        doc.displayRangesForSpeech(MarkdownRange(secondWord, secondWord + 5)),
        expected);
    expect(doc.speechOffsetForDisplay(shownWord), firstWord);
    expect(doc.speechOffsetForDisplay(shownWord + 3), firstWord + 3);
    expect(doc.sourceRangesForSpeech(MarkdownRange(firstWord, firstWord + 5)),
        isEmpty);
  });

  test('repeated header mapping keeps UTF-16 surrogate boundaries', () {
    final doc = MarkdownDocument.parse('| 😀 Hello world |\n|---|\n| x |');
    final word = doc.speech.indexOf('world');
    final shown = doc.displayText.indexOf('world');
    expect(doc.displayRangesForSpeech(MarkdownRange(word, word + 5)),
        [MarkdownRange(shown, shown + 5)]);
    expect(doc.speechOffsetForDisplay(shown), word);
    expect(doc.speechOffsetForDisplay(1), isNull);
  });

  test(
      'decoded table-header entities remain atomic while surrounding words map precisely',
      () {
    final doc = MarkdownDocument.parse('| Hello &amp; world |\n|---|\n| x |');
    expect(doc.speech, 'Hello & world: x');
    expect(doc.displayText, 'Hello & world\nx');
    final world = doc.speech.indexOf('world');
    expect(doc.displayRangesForSpeech(MarkdownRange(world, world + 5)), [
      MarkdownRange(doc.displayText.indexOf('world'),
          doc.displayText.indexOf('world') + 5)
    ]);
    expect(doc.speechOffsetForDisplay(doc.displayText.indexOf('world')), world);
    final amp = doc.speech.indexOf('&');
    expect(doc.displayRangesForSpeech(MarkdownRange(amp, amp + 1)), [
      MarkdownRange(
          doc.displayText.indexOf('&'), doc.displayText.indexOf('&') + 1)
    ]);
  });

  test('HTML block resolves footnotes and autolinks using document context',
      () {
    const source = '<div>hello[^x] https://example.org/a</div>\n\n[^x]: note';
    final doc = MarkdownDocument.parse(source);
    expect(doc.displayText, 'hello https://example.org/a');
    expect(doc.speech, 'hello link to example.org');
    final hello = doc.speech.indexOf('hello');
    expect(doc.sourceRangesForSpeech(MarkdownRange(hello, hello + 5)),
        [MarkdownRange(source.indexOf('hello'), source.indexOf('hello') + 5)]);
    final host = doc.speech.indexOf('example.org');
    expect(doc.displayRangesForSpeech(MarkdownRange(host, host + 11)), [
      MarkdownRange(doc.displayText.indexOf('https:'), doc.displayText.length)
    ]);
  });

  test('ordered numbers survive first-child quotes, code and tables', () {
    final quote = MarkdownDocument.parse('1. > quote\n2. next');
    expect(quote.speech, '1. quote\n2. next');
    expect(quote.displayText, '1. quote\n2. next');
    final code = MarkdownDocument.parse('1. ```\n   code\n   ```\n2. next');
    expect(code.speech, '1. Code block, skipped\n2. next');
    expect(code.displayText, startsWith('1. code'));
    final table =
        MarkdownDocument.parse('1. | H |\n   |---|\n   | x |\n2. next');
    expect(table.speech, contains('1. '));
    expect(table.speech, contains('H: x'));
    expect(table.speech, endsWith('2. next'));
    expect(table.displayText, startsWith('1. H'));
  });

  test('bare IPv6 and single-label URLs are converted without guessing', () {
    const source = 'http://[::1]:8080/path http://example/a';
    final doc = MarkdownDocument.parse(source);
    expect(doc.displayText, source);
    expect(doc.speech, 'link to ::1 link to example');
    final ipv6 = doc.speech.indexOf('::1');
    expect(doc.sourceRangesForSpeech(MarkdownRange(ipv6, ipv6 + 3)), isEmpty);
    expect(doc.displayRangesForSpeech(MarkdownRange(ipv6, ipv6 + 3)),
        [MarkdownRange(0, source.indexOf(' '))]);
    for (final invalid in [
      'http://[::no]/x',
      'http:///path',
      'http://-bad.test'
    ]) {
      final invalidDoc = MarkdownDocument.parse(invalid);
      expect(invalidDoc.speech, invalid, reason: invalid);
      expect(invalidDoc.displayText, invalid, reason: invalid);
    }
  });

  test('numbered code ordinal seeks to its own speech, not the next block', () {
    final doc = MarkdownDocument.parse('1. ```\n   code\n   ```\n2. next');
    expect(doc.speech, '1. Code block, skipped\n2. next');
    final ordinal = doc.displayText.indexOf('1.');
    final code = doc.displayText.indexOf('code');
    final next = doc.speech.indexOf('2. next');
    expect(doc.speechOffsetForDisplay(ordinal), doc.speech.indexOf('1.'));
    expect(doc.speechOffsetForDisplay(ordinal + 1), doc.speech.indexOf('1.'));
    expect(doc.speechOffsetForDisplay(code), next);
    expect(doc.speechOffsetForDisplay(code + 3), next);
  });

  test('numbered terminal code keeps ordinal seekable without a next block',
      () {
    final doc = MarkdownDocument.parse('Before\n\n1. ```\n   code\n   ```');
    final ordinal = doc.displayText.indexOf('1.');
    final code = doc.displayText.indexOf('code');
    expect(doc.speechOffsetForDisplay(ordinal), doc.speech.indexOf('1.'));
    expect(doc.speechOffsetForDisplay(code), isNull);
  });

  test('all public collections are immutable', () {
    final doc = MarkdownDocument.parse('Hello');
    expect(() => doc.runs.clear(), throwsUnsupportedError);
    expect(() => doc.styles.clear(), throwsUnsupportedError);
    expect(() => doc.blocks.clear(), throwsUnsupportedError);
  });
}

bool _testSplitsPair(String text, int offset) {
  if (offset <= 0 || offset >= text.length) return false;
  final before = text.codeUnitAt(offset - 1), after = text.codeUnitAt(offset);
  return before >= 0xd800 &&
      before <= 0xdbff &&
      after >= 0xdc00 &&
      after <= 0xdfff;
}

bool _testLinearHeader(MarkdownDocument doc, MarkdownRun run) {
  final anchor = run.displayAnchor, speech = run.speechRange;
  return run.kind == MarkdownRunKind.generated &&
      anchor != null &&
      speech != null &&
      doc.displayText.substring(anchor.start, anchor.end) ==
          doc.speech.substring(speech.start, speech.end);
}

List<MarkdownRange> _linearRanges(MarkdownDocument doc, MarkdownRange query,
    {required bool display}) {
  if (query.start < 0 ||
      query.end > doc.speech.length ||
      query.isEmpty ||
      _testSplitsPair(doc.speech, query.start) ||
      _testSplitsPair(doc.speech, query.end)) {
    return const [];
  }
  final result = <MarkdownRange>[];
  for (final run in doc.runs) {
    final speech = run.speechRange;
    if (speech == null ||
        speech.end <= query.start ||
        speech.start >= query.end) {
      continue;
    }
    final target =
        display ? (run.displayRange ?? run.displayAnchor) : run.sourceRange;
    if (target == null || target.isEmpty) continue;
    if ((run.kind == MarkdownRunKind.copied ||
            (display && _testLinearHeader(doc, run))) &&
        target.end - target.start == speech.end - speech.start) {
      final start = query.start > speech.start ? query.start : speech.start;
      final end = query.end < speech.end ? query.end : speech.end;
      result.add(MarkdownRange(target.start + start - speech.start,
          target.start + end - speech.start));
    } else {
      result.add(target);
    }
  }
  return result;
}

int? _linearSeek(MarkdownDocument doc, int offset) {
  if (offset < 0 ||
      offset >= doc.displayText.length ||
      _testSplitsPair(doc.displayText, offset)) {
    return null;
  }
  for (final block in doc.blocks) {
    if (block.kind == MarkdownBlockKind.codeBlock &&
        block.displayRange.start <= offset &&
        offset < block.displayRange.end) {
      for (final next in doc.blocks) {
        if (next.displayRange.start >= block.displayRange.end &&
            next.kind != MarkdownBlockKind.codeBlock &&
            !next.speechRange.isEmpty) {
          return next.speechRange.start;
        }
      }
      return null;
    }
  }
  int? result;
  for (final run in doc.runs) {
    final display = run.displayRange, speech = run.speechRange;
    if (display == null ||
        speech == null ||
        display.start > offset ||
        display.end <= offset) {
      continue;
    }
    final value = run.kind == MarkdownRunKind.copied &&
            display.end - display.start == speech.end - speech.start
        ? speech.start + offset - display.start
        : speech.start;
    if (result != null && result != value) return null;
    result = value;
  }
  if (result != null) return result;
  int? earliest;
  for (final run in doc.runs) {
    final anchor = run.displayAnchor, speech = run.speechRange;
    if (anchor == null ||
        speech == null ||
        anchor.start > offset ||
        anchor.end <= offset) {
      continue;
    }
    if (earliest == null || speech.start < earliest) {
      earliest = speech.start;
      result = _testLinearHeader(doc, run)
          ? speech.start + offset - anchor.start
          : speech.start;
    }
  }
  return result;
}
