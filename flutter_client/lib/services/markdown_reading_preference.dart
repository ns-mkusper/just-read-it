import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import 'document_repository.dart';

/// How Markdown should be prepared for speech, independently of the voice.
enum MarkdownReadingMode { formatted, literal }

final markdownReadingPreferenceRepositoryProvider =
    Provider<MarkdownReadingPreferenceRepository>((ref) {
  return MarkdownReadingPreferenceRepository(
    directory: ref.read(documentDirectoryProvider.future),
  );
});

final markdownReadingModeProvider =
    StateNotifierProvider<MarkdownReadingModeNotifier, MarkdownReadingMode>(
  (ref) {
    final notifier = MarkdownReadingModeNotifier(
      ref.watch(markdownReadingPreferenceRepositoryProvider),
    );
    unawaited(notifier.load());
    return notifier;
  },
);

class MarkdownReadingPreferenceRepository {
  MarkdownReadingPreferenceRepository({required Future<Directory> directory})
      : _directory = directory;

  final Future<Directory> _directory;
  static const fileName = 'markdown_reading_preference.json';

  Future<MarkdownReadingMode> load() async {
    try {
      final file = await _file();
      if (!await file.exists()) return MarkdownReadingMode.formatted;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is Map && decoded['mode'] == 'literal') {
        return MarkdownReadingMode.literal;
      }
    } on FormatException {
      // Treat malformed or unrecognized preferences as the default.
    } on FileSystemException {
      // A missing or unreadable preference must not prevent opening the app.
    }
    return MarkdownReadingMode.formatted;
  }

  Future<void> save(MarkdownReadingMode mode) async {
    final file = await _file();
    await file.writeAsString(jsonEncode({'mode': mode.name}));
  }

  Future<File> _file() async {
    final directory = await _directory;
    await directory.create(recursive: true);
    return File(p.join(directory.path, fileName));
  }
}

class MarkdownReadingModeNotifier extends StateNotifier<MarkdownReadingMode> {
  MarkdownReadingModeNotifier(this._repository)
      : super(MarkdownReadingMode.formatted);

  final MarkdownReadingPreferenceRepository _repository;
  bool _hasLocalChange = false;
  Future<void> _pendingSave = Future<void>.value();
  Future<void>? _loading;

  /// Completes when the persisted value has been loaded (or a local change won).
  Future<void> get ready => load();

  Future<void> load() => _loading ??= _load();

  Future<void> _load() async {
    final mode = await _repository.load();
    if (mounted && !_hasLocalChange) state = mode;
  }

  /// Updates the visible state immediately and completes when it is saved.
  Future<void> setMode(MarkdownReadingMode mode) {
    _hasLocalChange = true;
    state = mode;
    // Preserve write order, even if an earlier save failed.
    _pendingSave = _pendingSave
        .catchError((Object _) {})
        .then((_) => _repository.save(mode));
    return _pendingSave;
  }
}
