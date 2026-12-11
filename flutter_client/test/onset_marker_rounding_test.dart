import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';

void main() {
  test('onset markers round up so they cannot fire before the word starts', () {
    expect(AudioPlayer.androidOnsetMarkerMillis(Duration.zero), 0);
    expect(
        AudioPlayer.androidOnsetMarkerMillis(const Duration(microseconds: 1)),
        1);
    expect(
        AudioPlayer.androidOnsetMarkerMillis(
            const Duration(microseconds: 257900)),
        258);
    expect(
        AudioPlayer.androidOnsetMarkerMillis(
            const Duration(microseconds: 258000)),
        258);
  });
}
