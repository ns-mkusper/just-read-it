import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_read_it/services/document_repository.dart';
import 'package:just_read_it/services/markdown_reading_preference.dart';
import 'package:just_read_it/ui/editor_screen.dart';

const _field = Key('editor.text');
const _banner = Key('markdown.paste_banner');
const _remove = Key('markdown.remove_formatting');
const _undo = Key('markdown.undo_formatting');

void main() {
  late _DraftRepository draft;
  late _PreferenceRepository preference;
  late ProviderContainer container;

  setUp(() {
    draft = _DraftRepository();
    preference = _PreferenceRepository();
    container = ProviderContainer(overrides: [
      documentRepositoryProvider.overrideWithValue(draft),
      markdownReadingPreferenceRepositoryProvider.overrideWithValue(preference),
    ]);
  });

  tearDown(() => container.dispose());

  Future<void> pumpEditor(WidgetTester tester) async {
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: EditorScreen()),
    ));
    await tester.pumpAndSettle();
  }

  TextEditingController controller(WidgetTester tester) =>
      tester.widget<TextField>(find.byKey(_field)).controller!;

  Future<void> press(WidgetTester tester, Key key) async {
    await tester.ensureVisible(find.byKey(key));
    await tester.tap(find.byKey(key));
    await tester.pump();
  }

  testWidgets(
      'detects insertion, cleans code display and undoes with persistence',
      (tester) async {
    await pumpEditor(tester);
    await container
        .read(markdownReadingModeProvider.notifier)
        .setMode(MarkdownReadingMode.literal);
    const source = '# Title\n\n```dart\nprint("hello");\nprint("next");\n```';
    await tester.enterText(find.byKey(_field), source);
    await tester.pump();
    expect(find.byKey(_banner), findsOneWidget);
    expect(controller(tester).text, source);
    expect(container.read(markdownReadingModeProvider),
        MarkdownReadingMode.literal);
    await tester.pump(const Duration(milliseconds: 300));
    expect(draft.document.text, source);

    await press(tester, _remove);
    expect(controller(tester).text, 'Title\nprint("hello");\nprint("next");\n');
    expect(find.byKey(_undo), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 300));
    expect(draft.document.text, controller(tester).text);
    expect(preference.mode, MarkdownReadingMode.literal);

    await press(tester, _undo);
    expect(controller(tester).text, source);
    expect(find.byKey(_banner), findsNothing);
    await tester.pump(const Duration(milliseconds: 300));
    expect(draft.document.text, source);
    await tester.pumpWidget(const SizedBox());
    await pumpEditor(tester);
    expect(controller(tester).text, source);
    expect(find.byKey(_banner), findsNothing);
  });

  testWidgets('actual clipboard paste can be dismissed without modifying text',
      (tester) async {
    await pumpEditor(tester);
    await tester.showKeyboard(find.byKey(_field));
    const source = '# Heading\n- **item**';
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData') return {'text': source};
      return null;
    });
    addTearDown(() =>
        messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    final editable = tester.state<EditableTextState>(find.byType(EditableText));
    final paste = editable.pasteText(SelectionChangedCause.toolbar);
    await tester.pumpAndSettle();
    await paste;
    expect(find.byKey(_banner), findsOneWidget);
    expect(controller(tester).text, source);
    await tester.ensureVisible(find.byTooltip('Dismiss'));
    await tester.tap(find.byTooltip('Dismiss'));
    await tester.pump();
    expect(find.byKey(_banner), findsNothing);
    expect(controller(tester).text, source);
  });

  testWidgets('composition disables an existing conversion until committed',
      (tester) async {
    await pumpEditor(tester);
    await tester.enterText(find.byKey(_field), '# Heading\n- **item**');
    await tester.pump();
    final value = controller(tester).value;
    tester.testTextInput.updateEditingValue(value.copyWith(
      composing: const TextRange(start: 0, end: 2),
    ));
    await tester.pump();
    expect(tester.widget<TextButton>(find.byKey(_remove)).onPressed, isNull);
    expect(controller(tester).text, value.text);
    tester.testTextInput.updateEditingValue(value);
    await tester.pump();
    expect(tester.widget<TextButton>(find.byKey(_remove)).onPressed, isNotNull);
  });

  testWidgets(
      'selection replacement cleans the document and undo restores value',
      (tester) async {
    await pumpEditor(tester);
    await tester.enterText(find.byKey(_field), 'before REPLACE after');
    controller(tester).selection =
        const TextSelection(baseOffset: 7, extentOffset: 14);
    await tester.pump();
    const inserted = '# H\n\n- **item**';
    tester.testTextInput.updateEditingValue(const TextEditingValue(
      text: 'before $inserted after',
      selection: TextSelection.collapsed(offset: 22),
    ));
    await tester.pump();
    expect(find.byKey(_banner), findsOneWidget);
    controller(tester).selection =
        const TextSelection(baseOffset: 2, extentOffset: 5);
    await tester.pump();
    final original = controller(tester).value;
    await press(tester, _remove);
    expect(controller(tester).text, 'before # H\nitem after');
    await press(tester, _undo);
    expect(controller(tester).text, original.text);
    expect(controller(tester).selection, original.selection);
  });

  testWidgets('cleans existing and pasted Markdown and restores the full value',
      (tester) async {
    const existing = '# Existing\n\n**Earlier**';
    const inserted = '\n\n## New\n\n- *Item*';
    const originalText = '$existing$inserted';
    draft.document = const ReaderDocument(title: 'Note', text: existing);
    await pumpEditor(tester);
    await container
        .read(markdownReadingModeProvider.notifier)
        .setMode(MarkdownReadingMode.literal);
    expect(find.byKey(_banner), findsNothing);
    await tester.showKeyboard(find.byKey(_field));
    controller(tester).selection =
        const TextSelection.collapsed(offset: existing.length);
    tester.testTextInput.updateEditingValue(const TextEditingValue(
      text: originalText,
      selection: TextSelection.collapsed(offset: originalText.length),
    ));
    await tester.pump();
    expect(find.byKey(_banner), findsOneWidget);
    expect(controller(tester).text, originalText);
    controller(tester).selection =
        const TextSelection(baseOffset: 2, extentOffset: 7);
    await tester.pump();
    final original = controller(tester).value;

    await press(tester, _remove);
    expect(controller(tester).text, 'Existing\nEarlier\nNew\nItem');
    expect(container.read(markdownReadingModeProvider),
        MarkdownReadingMode.literal);
    await tester.pump(const Duration(milliseconds: 300));
    expect(draft.document.text, 'Existing\nEarlier\nNew\nItem');

    await press(tester, _undo);
    expect(controller(tester).value, original);
    expect(preference.mode, MarkdownReadingMode.literal);
    await tester.pump(const Duration(milliseconds: 300));
    expect(draft.document.text, originalText);
  });

  testWidgets('single signals, incremental typing and selection do not trigger',
      (tester) async {
    await pumpEditor(tester);
    await tester.enterText(find.byKey(_field), '# First\n# Second');
    await tester.pump();
    expect(find.byKey(_banner), findsNothing);
    await tester.enterText(find.byKey(_field), '# First\n# Second\n- item');
    await tester.pump();
    expect(find.byKey(_banner), findsNothing);
    controller(tester).selection = const TextSelection.collapsed(offset: 0);
    await tester.pump();
    expect(find.byKey(_banner), findsNothing);
    await tester.enterText(find.byKey(_field), 'plain text with a - dash');
    await tester.pump();
    expect(find.byKey(_banner), findsNothing);
  });

  testWidgets(
      'composition never offers a conversion and later edits invalidate undo',
      (tester) async {
    await pumpEditor(tester);
    await tester.showKeyboard(find.byKey(_field));
    tester.testTextInput.updateEditingValue(const TextEditingValue(
      text: '# Header\n- item',
      selection: TextSelection.collapsed(offset: 14),
      composing: TextRange(start: 0, end: 14),
    ));
    await tester.pump();
    expect(find.byKey(_banner), findsNothing);
    tester.testTextInput.updateEditingValue(const TextEditingValue(
      text: '# Header\n- item',
      selection: TextSelection.collapsed(offset: 14),
    ));
    await tester.pump();
    expect(find.byKey(_banner), findsNothing);
    await tester.enterText(find.byKey(_field), '# New\n- **item**');
    await tester.pump();
    await press(tester, _remove);
    expect(find.byKey(_undo), findsOneWidget);
    await tester.enterText(find.byKey(_field), 'New\nitem!');
    await tester.pump();
    expect(find.byKey(_undo), findsNothing);
    expect(controller(tester).text, 'New\nitem!');
  });
}

class _DraftRepository extends DocumentRepository {
  ReaderDocument document =
      const ReaderDocument(title: 'Untitled note', text: '');

  @override
  Future<ReaderDocument> loadDraft() async => document;

  @override
  Future<void> saveDraft(ReaderDocument value) async => document = value;
}

class _PreferenceRepository extends MarkdownReadingPreferenceRepository {
  _PreferenceRepository()
      : super(directory: Future.value(Directory.systemTemp));

  MarkdownReadingMode mode = MarkdownReadingMode.formatted;

  @override
  Future<MarkdownReadingMode> load() async => mode;

  @override
  Future<void> save(MarkdownReadingMode value) async => mode = value;
}
