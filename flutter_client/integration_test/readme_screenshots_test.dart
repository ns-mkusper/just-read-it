// Produces the README screenshots. Not part of CI: run it through
// tool/readme_screenshots.sh, which captures the real device screen with
// `adb screencap` whenever this test prints a JRI_README_SHOT marker.
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:just_read_it/main.dart' as app;
import 'package:path_provider/path_provider.dart';

const _sample = '''# The Night Ferry

The last ferry leaves the harbor at **ten past eleven**, and almost nobody rides it.

I like it for exactly that reason. The engines hum, the windows fog over, and the city slides away like a page turning in a quiet room.

- Bring a warm coat.
- Sit near the back.
- Listen for the bell.''';

// Words in the second paragraph: a frame showing one of them is mid-sentence,
// well past the start of playback.
const _midSentenceWords = {
  'engines',
  'hum',
  'windows',
  'fog',
  'over',
  'city',
  'slides',
  'away',
};

// How long each screen is held after its marker so the host can capture it.
const _hold = Duration(seconds: 4);

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('README screenshots', (tester) async {
    // Debug builds match the CI flow test; hide their DEBUG banner.
    WidgetsApp.debugAllowBannerOverride = false;
    await app.main();
    await tester.pump(const Duration(seconds: 2));
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(seconds: 2)));
    await tester.pump(const Duration(milliseconds: 500));

    // Import through the app's own dialog, like a user opening a file. Typing
    // into the editor races the restore of the saved note at startup.
    final file =
        File('${(await getTemporaryDirectory()).path}/the_night_ferry.md');
    await file.writeAsString(_sample, flush: true);
    await _openImportDialog(tester);
    await tester.enterText(find.byKey(const Key('import.path')), file.path);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump(const Duration(milliseconds: 300));
    if (find.byKey(const Key('import.path')).evaluate().isNotEmpty) {
      await tester.tap(find.byKey(const Key('import.confirm')),
          warnIfMissed: false);
    }
    final imported = Stopwatch()..start();
    while (!_editorText(tester).contains('The Night Ferry')) {
      if (imported.elapsed > const Duration(seconds: 30)) {
        await _shot('failure');
        fail('Import did not reach the editor: "${_editorText(tester)}"');
      }
      await tester.pump(const Duration(milliseconds: 200));
    }
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump(const Duration(seconds: 1));

    // From here the app draws its own frames, so the highlight moves exactly
    // as it does for a user. Only wait in real time; never pump.
    binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
    await _shot('editor');

    await tester.tap(find.byKey(const Key('player.launch')).hitTestable());
    String shown(String key) {
      final finder = find.byKey(Key(key));
      if (finder.evaluate().isEmpty) return '';
      return tester.widget<Text>(finder).data ?? '';
    }

    final waited = Stopwatch()..start();
    while (true) {
      final word = shown('player.current_word').replaceFirst('Reading: ', '');
      if (shown('player.status').startsWith('Playing') &&
          _midSentenceWords.contains(word.toLowerCase())) {
        break;
      }
      if (waited.elapsed > const Duration(minutes: 2)) {
        fail('Playback never reached the second paragraph; '
            'status="${shown('player.status')}" word="$word"');
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    await _shot('player');

    await tester.tap(find.byKey(const Key('player.stop')));
    await Future<void>.delayed(const Duration(milliseconds: 500));
  });
}

Future<void> _shot(String name) async {
  debugPrint('JRI_README_SHOT $name');
  await Future<void>.delayed(_hold);
}

Future<void> _openImportDialog(WidgetTester tester) async {
  final importPath = find.byKey(const Key('import.path'));
  final importButton = find.byKey(const Key('document.import'));
  for (var attempt = 0; attempt < 4; attempt++) {
    await tester.ensureVisible(importButton);
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(importButton, warnIfMissed: false);
    await tester.pump(const Duration(seconds: 1));
    if (importPath.evaluate().isNotEmpty) return;
  }
  fail('Import dialog did not open');
}

String _editorText(WidgetTester tester) => tester
    .widget<TextField>(find.byKey(const Key('editor.text')))
    .controller!
    .text;
