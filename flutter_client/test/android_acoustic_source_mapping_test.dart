import 'package:flutter_test/flutter_test.dart';
import 'package:just_read_it/services/text_analysis.dart';

import '../integration_test/android_acoustic_accuracy_test.dart' as diagnostic;

void main() {
  test('exports raw source chunks and chunk-local offsets without word cues',
      () {
    final chunks = [
      SourceTimingChunk(textStart: 0, textLength: 8, timings: [
        const SpokenWordTiming(
          textStart: 0,
          textEnd: 7,
          start: Duration(milliseconds: 50),
          end: Duration(milliseconds: 300),
        ),
      ]),
      SourceTimingChunk(textStart: 8, textLength: 5, timings: [
        const SpokenWordTiming(
          textStart: 0,
          textEnd: 5,
          start: Duration(milliseconds: 100),
          end: Duration(milliseconds: 200),
          hasReliableEnd: false,
        ),
      ]),
    ];
    expect(diagnostic.serializeSourceTimingChunks(chunks), [
      {
        'textStart': 0,
        'textLength': 8,
        'timings': [
          {
            'textStart': 0,
            'textEnd': 7,
            'startUs': 50000,
            'endUs': 300000,
            'hasReliableEnd': true,
          },
        ],
      },
      {
        'textStart': 8,
        'textLength': 5,
        'timings': [
          {
            'textStart': 0,
            'textEnd': 5,
            'startUs': 100000,
            'endUs': 200000,
            'hasReliableEnd': false,
          },
        ],
      },
    ]);
  });
}
