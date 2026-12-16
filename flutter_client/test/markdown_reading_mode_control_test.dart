import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_read_it/services/markdown_reading_preference.dart';
import 'package:just_read_it/ui/components.dart';

void main() {
  testWidgets('Formatting switch toggles the setting in one tap',
      (tester) async {
    final repository = _MemoryRepository();
    final container = ProviderContainer(overrides: [
      markdownReadingPreferenceRepositoryProvider.overrideWithValue(repository),
    ]);
    addTearDown(container.dispose);
    final semantics = tester.ensureSemantics();

    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: FormattingModeControl())),
    ));
    await tester.pumpAndSettle();
    expect(find.text('Formatting'), findsOneWidget);
    expect(find.text('Read as formatted'), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('Formatting')), findsWidgets);

    await tester.tap(find.byKey(const Key('markdown.reading_mode')));
    await tester.pumpAndSettle();
    expect(container.read(markdownReadingModeProvider),
        MarkdownReadingMode.literal);
    expect(repository.mode, MarkdownReadingMode.literal);
    expect(find.text('Read literally'), findsOneWidget);
    await tester.tap(find.byKey(const Key('markdown.reading_mode')));
    await tester.pumpAndSettle();
    expect(container.read(markdownReadingModeProvider),
        MarkdownReadingMode.formatted);
    semantics.dispose();
  });
}

class _MemoryRepository extends MarkdownReadingPreferenceRepository {
  _MemoryRepository() : super(directory: Future.value(Directory.systemTemp));

  MarkdownReadingMode mode = MarkdownReadingMode.formatted;

  @override
  Future<MarkdownReadingMode> load() async => mode;

  @override
  Future<void> save(MarkdownReadingMode value) async => mode = value;
}
