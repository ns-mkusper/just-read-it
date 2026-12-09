import 'package:flutter_test/flutter_test.dart';
import 'package:just_read_it/services/markdown_detection.dart';

void main() {
  group('looksLikeMarkdown', () {
    const signals = {
      'heading': '# Heading',
      'list': '- Item',
      'link': '[site](https://example.com)',
      'fence': '```dart\nprint(1);\n```',
      'emphasis': 'Some **bold** text',
      'table': '| Name | Value |\n| --- | --- |\n| A | B |',
    };

    test('requires two different kinds of signal', () {
      for (final entry in signals.entries) {
        expect(looksLikeMarkdown(entry.value), isFalse, reason: entry.key);
        expect(looksLikeMarkdown('${entry.value}\n${entry.value}'), isFalse,
            reason: 'repeated ${entry.key}');
      }
      final entries = signals.entries.toList();
      for (var i = 0; i < entries.length; i++) {
        for (var j = i + 1; j < entries.length; j++) {
          expect(
            looksLikeMarkdown('${entries[i].value}\n${entries[j].value}'),
            isTrue,
            reason: '${entries[i].key} and ${entries[j].key}',
          );
        }
      }
    });

    test('recognizes common variants of each signal', () {
      const examples = [
        '  #### Heading\n1. First',
        '# Heading\n  + Item',
        '# Heading\n* Item',
        '# Heading\n2) Item',
        '# Heading\n[reference](https://example.com/path)',
        '# Heading\n~~~python\nprint(1)\n~~~',
        '# Heading\n_italic_ and __bold__',
        '# Heading\n**bold**',
        '# Heading\nName | Count | Price\n:--- | ---: | :---:\nA | 1 | 2',
        '# Heading\r\n```\r\ncode\r\n```',
        '# Heading\r\n| A | B |\r\n| --- | --- |',
      ];
      for (final text in examples) {
        expect(looksLikeMarkdown(text), isTrue, reason: text);
      }
    });

    test('repeated variants of the same signal still count only once', () {
      const examples = [
        '# First\n## Second',
        '- First\n* Second\n1. Third',
        '[one](https://one.test) and [two](https://two.test)',
        '```\ncode\n```\n~~~\ncode\n~~~',
        '**bold** _italic_ __strong__',
        '| A | B |\n| --- | --- |\n\n| C | D |\n| --- | --- |',
      ];
      for (final text in examples) {
        expect(looksLikeMarkdown(text), isFalse, reason: text);
      }
    });

    test('ignores ordinary prose and incomplete or incidental syntax', () {
      const examples = [
        '',
        'Plain text with a hyphen - and an asterisk *.',
        '5 * 3 - 2 = 13',
        'A #hashtag and item-number 1. in a sentence.',
        '#No heading\n-\n*\n1.',
        '    # Indented code\n    - Not a list',
        '[not a link] (https://example.com) and [unfinished](url',
        'Use snake_case_words and file_name.txt.',
        'Unpaired **bold and _italic markers',
        '**** and __ are empty markers',
        'A | B\nnot a table | just text',
        '---\n***',
        r'\[escaped](url) and \_escaped_',
      ];
      for (final text in examples) {
        expect(looksLikeMarkdown(text), isFalse, reason: text);
      }
    });

    test('incidental syntax does not become a second signal', () {
      const examples = [
        '# Heading\n5 * 3 - 2',
        '# Heading\nfile_name and snake_case_value',
        '# Heading\n[not a link] and (not a link)',
        '# Heading\nA | B\nC | D',
        '# Heading\n**unclosed and _unclosed',
        '# Heading\n    - indented code',
        '# Heading\n-\n*',
      ];
      for (final text in examples) {
        expect(looksLikeMarkdown(text), isFalse, reason: text);
      }
    });
  });
}
