import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:just_read_it/services/markdown_reading_preference.dart';

void main() {
  late Directory tempDir;
  late MarkdownReadingPreferenceRepository repository;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('markdown_preference_');
    repository =
        MarkdownReadingPreferenceRepository(directory: Future.value(tempDir));
  });

  tearDown(() async {
    await tempDir.delete(recursive: true);
  });

  test('defaults to formatted and persists both modes across sessions',
      () async {
    expect(await repository.load(), MarkdownReadingMode.formatted);
    final first = MarkdownReadingModeNotifier(repository);
    await first.load();
    await first.setMode(MarkdownReadingMode.literal);
    first.dispose();

    final second = MarkdownReadingModeNotifier(repository);
    await second.load();
    expect(second.state, MarkdownReadingMode.literal);
    await second.setMode(MarkdownReadingMode.formatted);
    second.dispose();
    expect(await repository.load(), MarkdownReadingMode.formatted);
  });

  test('invalid and unknown stored values use formatted', () async {
    final file =
        File('${tempDir.path}/${MarkdownReadingPreferenceRepository.fileName}');
    for (final value in ['not json', 'null', '{"mode":"unknown"}', '{}']) {
      await file.writeAsString(value);
      expect(await repository.load(), MarkdownReadingMode.formatted);
    }
  });

  test('local changes win over an in-flight load', () async {
    final controlled = _ControlledRepository(tempDir);
    final notifier = MarkdownReadingModeNotifier(controlled);
    final load = notifier.load();
    expect(identical(load, notifier.ready), isTrue);
    final save = notifier.setMode(MarkdownReadingMode.literal);
    controlled.loaded.complete(MarkdownReadingMode.formatted);
    await load;
    await save;
    expect(notifier.state, MarkdownReadingMode.literal);
    notifier.dispose();
  });

  test('rapid saves are ordered and recover after a failed save', () async {
    final controlled = _ControlledRepository(tempDir)..failFirstSave = true;
    final notifier = MarkdownReadingModeNotifier(controlled);
    final first = notifier.setMode(MarkdownReadingMode.literal);
    final firstFailure =
        expectLater(first, throwsA(isA<FileSystemException>()));
    final second = notifier.setMode(MarkdownReadingMode.formatted);
    await firstFailure;
    await second;
    expect(controlled.saved,
        [MarkdownReadingMode.literal, MarkdownReadingMode.formatted]);
    expect(notifier.state, MarkdownReadingMode.formatted);
    notifier.dispose();
  });
}

class _ControlledRepository extends MarkdownReadingPreferenceRepository {
  _ControlledRepository(Directory directory)
      : super(directory: Future.value(directory));

  final loaded = Completer<MarkdownReadingMode>();
  final saved = <MarkdownReadingMode>[];
  bool failFirstSave = false;

  @override
  Future<MarkdownReadingMode> load() => loaded.future;

  @override
  Future<void> save(MarkdownReadingMode mode) async {
    saved.add(mode);
    if (failFirstSave && saved.length == 1) {
      throw const FileSystemException('save failed');
    }
  }
}
