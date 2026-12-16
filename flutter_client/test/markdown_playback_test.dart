import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:just_read_it/api.dart' as bridge;
import 'package:just_read_it/services/audio_handler.dart';
import 'package:just_read_it/services/markdown_reading_preference.dart';
import 'package:just_read_it/services/model_repository.dart';
import 'package:just_read_it/services/tts_preferences_repository.dart';
import 'package:just_read_it/services/markdown_document.dart';
import 'package:just_read_it/services/text_analysis.dart';
import 'package:just_read_it/services/tts_service.dart';

void main() {
  test(
      'literal equivalence requires unchanged text, provenance and no structure',
      () {
    for (final source in ['Simple text.', 'Words and 42.']) {
      final doc = MarkdownDocument.parse(source);
      expect(markdownIsPlainSingleParagraph(doc), isTrue, reason: source);
      expect(markdownIsLiteralEquivalent(doc),
          doc.blocks.single.pauseAfter == Duration.zero,
          reason: source);
    }
    for (final source in [
      'First paragraph.\n\nSecond paragraph.',
      'A soft\nline break.',
    ]) {
      expect(markdownIsPlainProse(MarkdownDocument.parse(source)), isTrue,
          reason: source);
    }
    for (final source in [
      '# Heading',
      '**bold**',
      '- item',
      'one\n\n---\n\ntwo',
      r'escaped \*word',
      'First  \nSecond',
      '[visible](https://example.com)',
      '<span>visible</span>'
    ]) {
      expect(markdownIsPlainProse(MarkdownDocument.parse(source)), isFalse,
          reason: source);
      expect(
          markdownIsLiteralEquivalent(MarkdownDocument.parse(source)), isFalse,
          reason: source);
      expect(markdownIsPlainSingleParagraph(MarkdownDocument.parse(source)),
          isFalse,
          reason: source);
    }
  });

  testWidgets('plain text uses Piper literal cues and preserves word seeking',
      (tester) async {
    await tester.runAsync(() async {
      final dir = await Directory.systemTemp.createTemp('plain_piper_');
      final player = _Player();
      final handler =
          TtsAudioHandler(player: player, useNativeHighlightSnapshots: false);
      final spoken = <String>[];
      final container = ProviderContainer(overrides: [
        audioHandlerProvider.overrideWithValue(Future.value(handler)),
        markdownReadingPreferenceRepositoryProvider.overrideWithValue(
            MarkdownReadingPreferenceRepository(directory: Future.value(dir))),
        ttsPreferencesRepositoryProvider
            .overrideWithValue(TtsPreferencesRepository(directory: dir)),
        ttsServiceProvider.overrideWith((ref) => TtsService(
              ref,
              markdownSynthesisForTesting: (text, voice, backend) async =>
                  throw StateError(
                      'Plain text must not use the Markdown queue'),
              rustStreamForTesting: (text, request) {
                spoken.add(text);
                expect(request.backend, isA<bridge.EngineBackend_Piper>());
                return Stream.value(bridge.AudioChunk(
                    pcm: Int16List(2000)..fillRange(0, 2000, 257),
                    sampleRate: 1000,
                    startTextIdx: BigInt.zero,
                    wordTimings: const []));
              },
            )),
      ]);
      try {
        container.read(playbackDesiredProvider.notifier).state = false;
        container.read(ttsConfigProvider.notifier).selectVoice(
            const VoiceSelection(
                id: 'piper-test',
                displayName: 'Piper',
                backend: TtsEngineBackend.piper,
                modelPath: '/voice.onnx',
                configPath: '/voice.json'));
        await container.read(ttsServiceProvider).speak('Plain words');
        expect(spoken, ['Plain words']);
        expect(container.read(markdownSessionProvider), isNull);
        expect(container.read(sourceHighlightManagedProvider), isFalse);
        expect(container.read(wordCuesProvider), hasLength(2));
        // ignore: experimental_member_use
        final source = player.lastSource as StreamAudioSource;
        final response = await source.request();
        final bytes = BytesBuilder();
        await for (final data in response.stream) {
          bytes.add(data);
        }
        final wav = bytes.takeBytes();
        expect(wav.length, 44 + 4000 + 800);
        expect(wav.sublist(44, 48), [1, 1, 1, 1]);
        expect(wav.sublist(wav.length - 800), everyElement(0));
        expect(container.read(wordCuesProvider).last.end,
            const Duration(seconds: 2));
        await container.read(ttsServiceProvider).seekToWord(1);
        expect(player.seekPosition, isNotNull);
        expect(player.seekPosition!, greaterThan(Duration.zero));
        expect(container.read(currentWordIndexProvider), 1);

        await container
            .read(markdownReadingModeProvider.notifier)
            .setMode(MarkdownReadingMode.literal);
        await container.read(ttsServiceProvider).speak('Plain words');
        // ignore: experimental_member_use
        final literalSource = player.lastSource as StreamAudioSource;
        final literalResponse = await literalSource.request();
        final literalBytes = BytesBuilder();
        await for (final data in literalResponse.stream) {
          literalBytes.add(data);
        }
        expect(literalBytes.takeBytes().length, 44 + 4000);
        expect(container.read(wordCuesProvider), hasLength(2));

        await container
            .read(markdownReadingModeProvider.notifier)
            .setMode(MarkdownReadingMode.formatted);
        const multiline = 'First paragraph.\n\nSecond paragraph.';
        await container.read(ttsServiceProvider).speak(multiline);
        expect(spoken.last, multiline);
        expect(container.read(markdownSessionProvider), isNull);
        expect(container.read(sourceHighlightManagedProvider), isFalse);
        expect(container.read(wordCuesProvider), hasLength(4));
        await container.read(ttsServiceProvider).seekToWord(3);
        expect(container.read(currentWordIndexProvider), 3);
        expect(player.seekPosition, greaterThan(Duration.zero));
      } finally {
        container.dispose();
        player.dispose();
        await dir.delete(recursive: true);
      }
    });
  });

  testWidgets('formatted Piper queues PCM silence without invented word timing',
      (tester) async {
    await tester.runAsync(() async {
      final dir = await Directory.systemTemp.createTemp('markdown_piper_');
      final player = _Player();
      final handler =
          TtsAudioHandler(player: player, useNativeHighlightSnapshots: false);
      final seenText = <String>[];
      final backends = <bridge.EngineBackend?>[];
      final container = ProviderContainer(overrides: [
        audioHandlerProvider.overrideWithValue(Future.value(handler)),
        markdownReadingPreferenceRepositoryProvider.overrideWithValue(
            MarkdownReadingPreferenceRepository(directory: Future.value(dir))),
        ttsPreferencesRepositoryProvider
            .overrideWithValue(TtsPreferencesRepository(directory: dir)),
        ttsServiceProvider.overrideWith((ref) => TtsService(
              ref,
              markdownCacheForTesting: () async => dir,
              markdownSynthesisForTesting: (text, voice, backend) async {
                seenText.add(text);
                backends.add(backend);
                return _wav(sampleRate: 1000, pcm: [1, 2, 3, 4]);
              },
            )),
      ]);
      try {
        container.read(playbackDesiredProvider.notifier).state = false;
        container.read(ttsConfigProvider.notifier).selectVoice(
            const VoiceSelection(
                id: 'piper-test',
                displayName: 'Piper',
                backend: TtsEngineBackend.piper,
                modelPath: '/voice.onnx',
                configPath: '/voice.json'));
        await container.read(ttsServiceProvider).speak('# Heading\n\n- item');
        final deadline = DateTime.now().add(const Duration(seconds: 5));
        while (!handler.isWordChunkAvailable(1) &&
            DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(handler.isWordChunkAvailable(1), isTrue);
        expect(seenText, ['Heading', '\nitem']);
        expect(
            backends,
            everyElement(const bridge.EngineBackend.piper(
                bridge.PiperBackendConfig(
                    modelPath: '/voice.onnx', configPath: '/voice.json'))));
        expect(
            container.read(markdownSessionProvider)?.speech, 'Heading\nitem');
        expect(container.read(sourceHighlightManagedProvider), isTrue);
        expect(container.read(sourceTimingChunksProvider), hasLength(2));
        expect(
            container
                .read(sourceTimingChunksProvider)
                .every((c) => c.timings.isEmpty),
            isTrue);
        expect(container.read(wordCuesProvider), isEmpty);
        expect(container.read(currentMarkdownHighlightsProvider), isEmpty);
        expect(container.read(ttsStatusProvider),
            contains('No word seek/highlight'));
        container.read(ttsStatusProvider.notifier).state = 'Playing';
        expect(container.read(ttsStatusProvider),
            'No word seek/highlight (Playing)');
        await expectLater(
            container.read(ttsServiceProvider).seekToWord(0), throwsStateError);
        final file = dir
            .listSync()
            .whereType<File>()
            .singleWhere((f) => f.path.endsWith('_0.wav'));
        final bytes = await file.readAsBytes();
        expect(bytes.sublist(44, 44 + 1800), everyElement(0));
        expect(bytes.sublist(44 + 1800, 44 + 1804), [1, 2, 3, 4]);
      } finally {
        container.dispose();
        player.dispose();
        await dir.delete(recursive: true);
      }
    });
  });

  testWidgets('failed queued chunk immediately fails pending and later seeks',
      (tester) async {
    await tester.runAsync(() async {
      final dir = await Directory.systemTemp.createTemp('markdown_failure_');
      final player = _Player();
      final handler =
          TtsAudioHandler(player: player, useNativeHighlightSnapshots: false);
      final blocked = Completer<Uint8List>();
      final started = Completer<void>();
      final neverCancelled = Completer<void>();
      final container = ProviderContainer(overrides: [
        audioHandlerProvider.overrideWithValue(Future.value(handler)),
        markdownReadingPreferenceRepositoryProvider.overrideWithValue(
            MarkdownReadingPreferenceRepository(directory: Future.value(dir))),
        ttsPreferencesRepositoryProvider
            .overrideWithValue(TtsPreferencesRepository(directory: dir)),
        ttsServiceProvider.overrideWith((ref) => TtsService(
              ref,
              markdownCacheForTesting: () async => dir,
              markdownSynthesisForTesting: (text, voice, backend) {
                if (text.contains('item')) {
                  if (!started.isCompleted) started.complete();
                  return blocked.future;
                }
                return Future.value(_wav(sampleRate: 1000, pcm: [1, 2, 3, 4]));
              },
            )),
      ]);
      try {
        container.read(playbackDesiredProvider.notifier).state = false;
        container.read(ttsConfigProvider.notifier).selectVoice(
            const VoiceSelection(
                id: 'piper-test',
                displayName: 'Piper',
                backend: TtsEngineBackend.piper,
                modelPath: '/voice.onnx',
                configPath: '/voice.json'));
        final speech = container.read(ttsServiceProvider);
        await speech.speak('# Heading\n\n- item\n\nLast');
        await started.future;
        final matcher = throwsA(isA<StateError>().having((e) => e.message,
            'message', contains('Could not prepare audio chunk 2')));
        final firstWaiter = expectLater(
            handler.waitForWordChunk(1, neverCancelled.future), matcher);
        final laterWaiter = expectLater(
            handler.waitForWordChunk(2, neverCancelled.future), matcher);
        final seeking = expectLater(speech.seekToWord(1), matcher);
        await Future<void>.delayed(Duration.zero);
        expect(container.read(ttsStatusProvider), 'Buffering selected word...');
        blocked.completeError(StateError('injected failure'));
        await Future.wait([firstWaiter, laterWaiter, seeking])
            .timeout(const Duration(seconds: 2));
        expect(handler.isWordChunkAvailable(0), isTrue);
        expect(handler.isWordChunkAvailable(1), isFalse);
        await expectLater(
            handler.seekToWordTarget(Duration.zero, chunkIndex: 1), matcher);
        expect(container.read(ttsStatusProvider),
            'Could not prepare audio chunk 2.');
        await expectLater(speech.seekToWord(2), matcher);
        expect(container.read(ttsStatusProvider),
            'Could not prepare audio chunk 2.');
      } finally {
        container.dispose();
        player.dispose();
        await dir.delete(recursive: true);
      }
    });
  });

  testWidgets('old failed synthesis cannot poison a replacement queue',
      (tester) async {
    await tester.runAsync(() async {
      final dir = await Directory.systemTemp.createTemp('markdown_replace_');
      final player = _Player();
      final handler =
          TtsAudioHandler(player: player, useNativeHighlightSnapshots: false);
      final blocked = Completer<Uint8List>();
      final started = Completer<void>();
      final container = ProviderContainer(overrides: [
        audioHandlerProvider.overrideWithValue(Future.value(handler)),
        markdownReadingPreferenceRepositoryProvider.overrideWithValue(
            MarkdownReadingPreferenceRepository(directory: Future.value(dir))),
        ttsPreferencesRepositoryProvider
            .overrideWithValue(TtsPreferencesRepository(directory: dir)),
        ttsServiceProvider.overrideWith((ref) => TtsService(
              ref,
              markdownCacheForTesting: () async => dir,
              markdownSynthesisForTesting: (text, voice, backend) {
                if (text.contains('delayed')) {
                  if (!started.isCompleted) started.complete();
                  return blocked.future;
                }
                return Future.value(_wav(sampleRate: 1000, pcm: [1, 2, 3, 4]));
              },
            )),
      ]);
      try {
        container.read(playbackDesiredProvider.notifier).state = false;
        container.read(ttsConfigProvider.notifier).selectVoice(
            const VoiceSelection(
                id: 'piper-test',
                displayName: 'Piper',
                backend: TtsEngineBackend.piper,
                modelPath: '/voice.onnx',
                configPath: '/voice.json'));
        final speech = container.read(ttsServiceProvider);
        await speech.speak('# Old\n\n- delayed');
        await started.future;
        final oldGeneration = handler.queueGeneration;
        final oldCancellation = Completer<void>();
        final oldWaiting = handler.waitForWordChunk(1, oldCancellation.future);
        await speech.speak('# Fresh');
        expect(await oldWaiting.timeout(const Duration(seconds: 2)), isFalse);
        final currentGeneration = handler.queueGeneration;
        expect(currentGeneration, isNot(oldGeneration));
        blocked.completeError(StateError('old synthesis failed'));
        await Future<void>.delayed(const Duration(milliseconds: 20));
        handler.failWordChunksFrom(1,
            generation: oldGeneration, message: 'stale');
        expect(container.read(ttsStatusProvider), isNot(contains('failed')));
        expect(container.read(markdownSessionProvider)?.speech, 'Fresh');
        expect(handler.queueGeneration, currentGeneration);
        final neverCancelled = Completer<void>();
        final waiting = handler.waitForWordChunk(1, neverCancelled.future);
        await handler.appendFileToQueue(File('${dir.path}/later.wav'));
        expect(await waiting.timeout(const Duration(seconds: 2)), isTrue);
      } finally {
        container.dispose();
        player.dispose();
        await dir.delete(recursive: true);
      }
    });
  });

  testWidgets(
      'platform WAV fails before playback rather than omit required pauses',
      (tester) async {
    await tester.runAsync(() async {
      final dir = await Directory.systemTemp.createTemp('markdown_platform_');
      final player = _Player();
      final handler =
          TtsAudioHandler(player: player, useNativeHighlightSnapshots: false);
      final original = _wavWithCue();
      final seenText = <String>[];
      final container = ProviderContainer(overrides: [
        audioHandlerProvider.overrideWithValue(Future.value(handler)),
        markdownReadingPreferenceRepositoryProvider.overrideWithValue(
            MarkdownReadingPreferenceRepository(directory: Future.value(dir))),
        ttsPreferencesRepositoryProvider
            .overrideWithValue(TtsPreferencesRepository(directory: dir)),
        ttsServiceProvider.overrideWith((ref) => TtsService(
              ref,
              markdownCacheForTesting: () async => dir,
              platformSystemSupportedForTesting: true,
              markdownSynthesisForTesting: (text, voice, backend) async {
                seenText.add(text);
                expect(backend, isNull);
                return text.trim() == 'Intro'
                    ? _wav(sampleRate: 1000, pcm: [1, 2, 3, 4])
                    : original;
              },
            )),
      ]);
      try {
        container.read(playbackDesiredProvider.notifier).state = false;
        container.read(ttsConfigProvider.notifier).selectVoice(
            const VoiceSelection(
                id: 'android-system',
                displayName: 'System',
                backend: TtsEngineBackend.androidSystem));
        await expectLater(container.read(ttsServiceProvider).speak('# Heading'),
            throwsA(isA<MarkdownPauseInsertionException>()));
        expect(seenText, ['Heading']);
        expect(player.sourceCount, 0);
        expect(container.read(ttsStatusProvider),
            'Markdown pause failed (chunk 1).');
        expect(
            dir
                .listSync()
                .whereType<File>()
                .where((f) => f.path.endsWith('_0.wav')),
            isEmpty);

        seenText.clear();
        await container.read(ttsServiceProvider).speak('Intro\n\n# Heading');
        final deadline = DateTime.now().add(const Duration(seconds: 5));
        while (!container
                .read(ttsStatusProvider)
                .contains('Markdown pause failed') &&
            DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(player.sourceCount, 1);
        expect(handler.isWordChunkAvailable(1), isFalse);
        expect(seenText, ['Intro', '\nHeading']);
        expect(container.read(ttsStatusProvider),
            'Markdown pause failed (chunk 2).');
        expect(
            dir
                .listSync()
                .whereType<File>()
                .where((f) => f.path.endsWith('_1.wav')),
            isEmpty);
        container.read(ttsStatusProvider.notifier).state = 'Playing';
        expect(container.read(ttsStatusProvider),
            'Markdown pause failed (chunk 2).');
        container.read(ttsStatusProvider.notifier).state = 'Paused';
        expect(container.read(ttsStatusProvider),
            'Markdown pause failed (chunk 2).');
        container.read(ttsStatusProvider.notifier).state = 'Stopped';
        expect(container.read(ttsStatusProvider), 'Stopped');
      } finally {
        container.dispose();
        player.dispose();
        await dir.delete(recursive: true);
      }
    });
  });

  test('platform PCM inserts pauses without fabricating timings', () {
    final source = _wav(sampleRate: 1000, pcm: [1, 2, 3, 4]);
    final audio = preparePlatformMarkdownWav(source,
        before: const Duration(milliseconds: 3),
        after: const Duration(milliseconds: 2));
    expect(audio.timings, isEmpty);
    expect(audio.duration, const Duration(milliseconds: 7));
    expect(audio.bytes.sublist(44), [0, 0, 0, 0, 0, 0, 1, 2, 3, 4, 0, 0, 0, 0]);
  });

  test('extensible PCM gets real pauses and measured duration', () {
    final audio = preparePlatformMarkdownWav(_extensibleWav(),
        before: const Duration(milliseconds: 3),
        after: const Duration(milliseconds: 2));
    expect(audio.duration, const Duration(milliseconds: 7));
    expect(audio.speechStart, const Duration(milliseconds: 3));
    expect(audio.speechEnd, const Duration(milliseconds: 5));
    expect(audio.bytes.sublist(68), [0, 0, 0, 0, 0, 0, 1, 2, 3, 4, 0, 0, 0, 0]);
  });

  test('extensible float receives exact silent frames', () {
    final source = Uint8List.fromList(_extensibleWav());
    final data = ByteData.sublistView(source);
    data.setUint32(28, 4000, Endian.little);
    data.setUint16(32, 4, Endian.little);
    data.setUint16(34, 32, Endian.little);
    data.setUint16(38, 32, Endian.little);
    data.setUint32(44, 3, Endian.little);
    final audio = preparePlatformMarkdownWav(source,
        before: const Duration(milliseconds: 3),
        after: const Duration(milliseconds: 2));
    expect(audio.duration, const Duration(milliseconds: 6));
    expect(audio.bytes.sublist(68),
        [...List<int>.filled(12, 0), 1, 2, 3, 4, ...List<int>.filled(8, 0)]);
  });

  test('extensible duration works but stitching is explicitly unsupported',
      () async {
    final dir = await Directory.systemTemp.createTemp('extensible_stitch_');
    try {
      final input = File('${dir.path}/input.wav');
      final output = File('${dir.path}/output.wav');
      await input.writeAsBytes(_extensibleWav());
      expect(await wavDuration(input), const Duration(milliseconds: 2));
      await expectLater(stitchWavFiles([input], output), throwsStateError);
      expect(await output.exists(), isFalse);
    } finally {
      await dir.delete(recursive: true);
    }
  });

  test('unsupported WAV is rejected when any pause is required', () {
    final original = _wavWithCue();
    final unsupportedSubtype = Uint8List.fromList(_extensibleWav())..[44] = 6;
    for (final bytes in [original, unsupportedSubtype]) {
      expect(
          () => preparePlatformMarkdownWav(bytes,
              before: const Duration(milliseconds: 3), after: Duration.zero),
          throwsA(isA<MarkdownPauseInsertionException>()));
      expect(
          () => preparePlatformMarkdownWav(bytes,
              before: Duration.zero, after: const Duration(milliseconds: 3)),
          throwsA(isA<MarkdownPauseInsertionException>()));
      final unpaused = preparePlatformMarkdownWav(bytes,
          before: Duration.zero, after: Duration.zero);
      expect(unpaused.bytes, bytes);
      expect(unpaused.timings, isEmpty);
    }
    final malformed = Uint8List.fromList(_extensibleWav().sublist(0, 30));
    expect(
        () => preparePlatformMarkdownWav(malformed,
            before: Duration.zero, after: Duration.zero),
        throwsFormatException);
    expect(
        () => prepareMarkdownWav(_wav(sampleRate: 1, pcm: [1, 2]), const [],
            before: const Duration(milliseconds: 300), after: Duration.zero),
        throwsA(isA<MarkdownPauseInsertionException>()));
  });

  test('plans heading, list, rule and table pauses without losing speech', () {
    final doc = MarkdownDocument.parse(
        '# Heading\n\n- one\n- two\n\n---\n\n| A | B |\n|---|---|\n| yes | no |');
    final segments = buildMarkdownAudioSegments(doc, maxChars: 8);
    expect(segments.map((s) => s.text).join(), doc.speech);
    expect(segments.first.text, 'Heading');
    expect(segments.first.pauseBefore, const Duration(milliseconds: 900));
    expect(segments.first.pauseAfter, const Duration(milliseconds: 300));
    final rule = doc.blocks.singleWhere(
        (b) => b.speechRange.isEmpty && b.kind == MarkdownBlockKind.other);
    final item = segments.firstWhere((s) => s.text.contains('two'));
    final itemBlock = doc.blocks.firstWhere((b) =>
        b.kind == MarkdownBlockKind.listItem &&
        doc.speech.substring(b.speechRange.start, b.speechRange.end) == 'two');
    expect(item.pauseAfter, itemBlock.pauseAfter + rule.pauseAfter);
    final table = doc.blocks.last;
    final lastSegment = segments.last;
    expect(lastSegment.pauseAfter, table.pauseAfter);
    expect(segments.skip(1).any((s) => s.pauseAfter > Duration.zero), isTrue);
  });

  test('rule-only document produces a real silence plan', () {
    final doc = MarkdownDocument.parse('---');
    final segments = buildMarkdownAudioSegments(doc);
    expect(segments, hasLength(1));
    expect(segments.single.text, isEmpty);
    expect(segments.single.pauseBefore, const Duration(milliseconds: 400));
  });

  test('code skip, generated speech, repeated table text stay in source order',
      () {
    final doc = MarkdownDocument.parse(
        '![cat](x)\n\n```\nsecret\n```\n\n| Head |\n|---|\n| one |\n| two |');
    final segments = buildMarkdownAudioSegments(doc, maxChars: 12);
    expect(segments.map((s) => s.text).join(), doc.speech);
    expect(doc.speech, contains('Image: cat'));
    expect(doc.speech, contains('Code block, skipped'));
    expect(doc.speech, isNot(contains('secret')));
    expect(RegExp('Head').allMatches(doc.speech), hasLength(2));
    expect(segments.every((s) => s.text.trim().isNotEmpty), isTrue);
  });

  test('inserts actual samples and shifts only existing source markers', () {
    final source = _wav(sampleRate: 1000, pcm: [1, 2, 3, 4, 5, 6, 7, 8]);
    const markers = [
      SpokenWordTiming(
          textStart: 0,
          textEnd: 7,
          start: Duration(milliseconds: 1),
          end: Duration(milliseconds: 3),
          hasReliableEnd: false),
    ];
    final audio = prepareMarkdownWav(source, markers,
        before: const Duration(milliseconds: 3),
        after: const Duration(milliseconds: 2));
    expect(audio.bytes.sublist(44),
        [0, 0, 0, 0, 0, 0, 1, 2, 3, 4, 5, 6, 7, 8, 0, 0, 0, 0]);
    expect(audio.duration, const Duration(milliseconds: 9));
    expect(audio.speechStart, const Duration(milliseconds: 3));
    expect(audio.speechEnd, const Duration(milliseconds: 7));
    expect(audio.timings, hasLength(1));
    expect(audio.timings.single.start, const Duration(milliseconds: 4));
    expect(audio.timings.single.end, const Duration(milliseconds: 6));
    expect(audio.timings.single.textStart, 0);
    expect(audio.timings.single.textEnd, 7);
    expect(audio.timings.single.hasReliableEnd, isFalse);
  });

  test('WAV-end source bound uses the combined sample-frame boundary', () {
    final audio = prepareMarkdownWav(
      _wav(sampleRate: 44100, pcm: [1, 2]),
      const [
        SpokenWordTiming(
            textStart: 0,
            textEnd: 1,
            start: Duration.zero,
            end: Duration(microseconds: 23),
            hasReliableEnd: false)
      ],
      before: const Duration(microseconds: 23),
      after: Duration.zero,
    );
    expect(audio.speechStart, const Duration(microseconds: 23));
    expect(audio.duration, const Duration(microseconds: 45));
    expect(audio.timings.single.end, audio.duration);
    expect(
        validatedSourceTimings(
            text: 'a', duration: audio.duration!, timings: audio.timings),
        hasLength(1));
  });

  testWidgets('native source snapshots clear the held word in inserted silence',
      (tester) async {
    final player = _NativePlayer();
    final handler =
        TtsAudioHandler(player: player, monotonicNow: () => Duration.zero);
    final container = ProviderContainer(overrides: [
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    final doc = MarkdownDocument.parse('**hello** world');
    final speech = container.read(ttsServiceProvider) as TtsService;
    speech.attachSourceTimelineForTesting(
      text: doc.speech,
      chunks: [doc.speech],
      durations: const [Duration(seconds: 2)],
      timings: const [
        [
          SpokenWordTiming(
            textStart: 0,
            textEnd: 5,
            start: Duration(milliseconds: 500),
            end: Duration(milliseconds: 700),
          )
        ]
      ],
      handler: handler,
      markdown: doc,
      speechWindows: const [
        (start: Duration(milliseconds: 300), end: Duration(milliseconds: 1200))
      ],
    );
    addTearDown(() {
      container.dispose();
      player.dispose();
    });
    player.move(const Duration(milliseconds: 500));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    expect(container.read(currentMarkdownHighlightsProvider), isNotEmpty);
    player.move(const Duration(milliseconds: 1200));
    await tester.pump(const Duration(milliseconds: 20));
    expect(container.read(currentMarkdownHighlightsProvider), isEmpty);
    player.move(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 20));
    expect(container.read(currentMarkdownHighlightsProvider), isEmpty);
  });

  testWidgets(
      'native source snapshots hold the word at a chunk end with no pause',
      (tester) async {
    // A paragraph split into several chunks has no inserted pause between
    // them. The player reports the chunk's end position before it moves on,
    // and that moment is not silence, so the highlight must not blink off.
    final player = _NativePlayer();
    final handler =
        TtsAudioHandler(player: player, monotonicNow: () => Duration.zero);
    final container = ProviderContainer(overrides: [
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    final doc = MarkdownDocument.parse('**hello** world');
    final speech = container.read(ttsServiceProvider) as TtsService;
    speech.attachSourceTimelineForTesting(
      text: doc.speech,
      chunks: [doc.speech],
      durations: const [Duration(seconds: 2)],
      timings: const [
        [
          SpokenWordTiming(
            textStart: 0,
            textEnd: 5,
            start: Duration(milliseconds: 500),
            end: Duration(milliseconds: 700),
          )
        ]
      ],
      handler: handler,
      markdown: doc,
      speechWindows: const [(start: Duration.zero, end: null)],
    );
    addTearDown(() {
      container.dispose();
      player.dispose();
    });
    player.move(const Duration(milliseconds: 500));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    final held = container.read(currentMarkdownHighlightsProvider);
    expect(held, isNotEmpty);
    player.move(const Duration(seconds: 2));
    await tester.pump(const Duration(milliseconds: 20));
    expect(container.read(currentMarkdownHighlightsProvider), held);
  });

  testWidgets(
      'maps reported range, clears in silence and seeks only timed words',
      (tester) async {
    final player = _Player();
    final handler =
        TtsAudioHandler(player: player, useNativeHighlightSnapshots: false);
    final container = ProviderContainer(overrides: [
      audioHandlerProvider.overrideWithValue(Future.value(handler)),
    ]);
    final doc = MarkdownDocument.parse('**one** two missing');
    final speech = container.read(ttsServiceProvider) as TtsService;
    speech.attachSourceTimelineForTesting(
      text: doc.speech,
      chunks: [doc.speech],
      durations: const [Duration(seconds: 2)],
      timings: const [
        [
          SpokenWordTiming(
            textStart: 0,
            textEnd: 7,
            start: Duration(milliseconds: 500),
            end: Duration(milliseconds: 1000),
          )
        ]
      ],
      handler: handler,
      markdown: doc,
      speechWindows: const [
        (start: Duration(milliseconds: 300), end: Duration(milliseconds: 1200))
      ],
    );
    addTearDown(() {
      container.dispose();
      player.dispose();
    });
    player.move(const Duration(milliseconds: 500));
    await tester.pump();
    expect(container.read(currentSourceHighlightProvider),
        const TextRange(start: 0, end: 7));
    expect(container.read(currentMarkdownHighlightsProvider), [
      const TextRange(start: 0, end: 3),
      const TextRange(start: 3, end: 7),
    ]);
    await speech.seekToWord(1);
    expect(player.seekPosition, const Duration(milliseconds: 500));
    await expectLater(speech.seekToWord(2), throwsStateError);
    player.move(const Duration(milliseconds: 1200));
    await tester.pump();
    expect(container.read(currentMarkdownHighlightsProvider), isEmpty);
  });
}

Uint8List _wavWithCue() {
  final source = _wav(sampleRate: 1000, pcm: [1, 2, 3, 4]);
  final bytes = Uint8List(source.length + 12);
  bytes.setRange(0, 36, source);
  bytes.setRange(36, 40, 'cue '.codeUnits);
  final data = ByteData.sublistView(bytes);
  data.setUint32(4, bytes.length - 8, Endian.little);
  data.setUint32(40, 4, Endian.little);
  data.setUint32(44, 0, Endian.little);
  bytes.setRange(48, bytes.length, source, 36);
  return bytes;
}

Uint8List _extensibleWav() {
  final bytes = Uint8List(72);
  final data = ByteData.sublistView(bytes);
  bytes.setRange(0, 4, 'RIFF'.codeUnits);
  data.setUint32(4, bytes.length - 8, Endian.little);
  bytes.setRange(8, 16, 'WAVEfmt '.codeUnits);
  data.setUint32(16, 40, Endian.little);
  data.setUint16(20, 0xfffe, Endian.little);
  data.setUint16(22, 1, Endian.little);
  data.setUint32(24, 1000, Endian.little);
  data.setUint32(28, 2000, Endian.little);
  data.setUint16(32, 2, Endian.little);
  data.setUint16(34, 16, Endian.little);
  data.setUint16(36, 22, Endian.little);
  data.setUint16(38, 16, Endian.little);
  data.setUint32(40, 4, Endian.little);
  bytes.setRange(
      44, 60, [1, 0, 0, 0, 0, 0, 16, 0, 128, 0, 0, 170, 0, 56, 155, 113]);
  bytes.setRange(60, 64, 'data'.codeUnits);
  data.setUint32(64, 4, Endian.little);
  bytes.setRange(68, 72, [1, 2, 3, 4]);
  return bytes;
}

Uint8List _wav({required int sampleRate, required List<int> pcm}) {
  final bytes = Uint8List(44 + pcm.length);
  final data = ByteData.sublistView(bytes);
  bytes.setRange(0, 4, 'RIFF'.codeUnits);
  data.setUint32(4, 36 + pcm.length, Endian.little);
  bytes.setRange(8, 16, 'WAVEfmt '.codeUnits);
  data.setUint32(16, 16, Endian.little);
  data.setUint16(20, 1, Endian.little);
  data.setUint16(22, 1, Endian.little);
  data.setUint32(24, sampleRate, Endian.little);
  data.setUint32(28, sampleRate * 2, Endian.little);
  data.setUint16(32, 2, Endian.little);
  data.setUint16(34, 16, Endian.little);
  bytes.setRange(36, 40, 'data'.codeUnits);
  data.setUint32(40, pcm.length, Endian.little);
  bytes.setRange(44, bytes.length, pcm);
  return bytes;
}

class _NativePlayer extends _Player implements NativePositionSnapshotProvider {
  @override
  bool get playing => true;
  @override
  Future<NativePositionSnapshot?> nativePositionSnapshot() async =>
      (position: position, index: 0, isPlaying: true);
}

class _Player implements AudioPlayerController {
  final _positions = StreamController<Duration>.broadcast(sync: true);
  Duration _position = Duration.zero;
  Duration? seekPosition;
  int sourceCount = 0;
  AudioSource? lastSource;
  void move(Duration value) {
    _position = value;
    _positions.add(value);
  }

  void dispose() {
    _positions.close();
  }

  @override
  Stream<Duration> get positionStream => _positions.stream;
  @override
  Stream<PlaybackEvent> get playbackEventStream => const Stream.empty();
  @override
  Stream<int?> get currentIndexStream => const Stream.empty();
  @override
  Stream<bool> get playingStream => const Stream.empty();
  @override
  Duration get position => _position;
  @override
  Duration get bufferedPosition => _position;
  @override
  int? get currentIndex => 0;
  @override
  bool get playing => false;
  @override
  double get speed => 1;
  @override
  ProcessingState get processingState => ProcessingState.ready;
  @override
  Future<void> play() async {}
  @override
  Future<void> pause() async {}
  @override
  Future<void> stop() async {}
  @override
  Future<void> setSpeed(double speed) async {}
  @override
  Future<void> setAudioSource(AudioSource source) async {
    sourceCount++;
    lastSource = source;
  }

  @override
  Future<void> seek(Duration position, {int? index}) async {
    seekPosition = position;
    _position = position;
  }
}
