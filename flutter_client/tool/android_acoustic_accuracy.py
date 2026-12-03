#!/usr/bin/env python3
"""Export Android TtsService chunks and compare candidate acoustic onsets.

Dependencies: Python 3, PocketSphinx 5.1.1 (including its English model),
FFmpeg, and, for device capture, Flutter, Android SDK/adb, and an emulator.
Install PocketSphinx into a virtual environment, then run:
  /path/to/venv/bin/python tool/android_acoustic_accuracy.py --device DEVICE --output NEW_DIRECTORY
Reanalyze existing source files without changing them:
  /path/to/venv/bin/python tool/android_acoustic_accuracy.py --analyze SOURCE_DIRECTORY --output NEW_DIRECTORY

Capture requires an emulator visible to both local adb and Flutter, with local
APK installation and VM-service forwarding. A bare mac-adb emulator serial is
not supported: mac-adb executes adb on the Mac, where local build paths and
forwarded ports differ. Use a separate runner or establish a local adb transport
(e.g. an SSH tunnel to the Mac emulator's adb TCP port followed by local
`adb connect`) before invoking this tool. The tool does not manage that tunnel.

The output directory must not exist. Temporary builds and resampled audio are
removed; requested output is retained even on failure. Capture records the
Flutter version and resolved lockfile; use --enforce-lockfile to reject SDKs
that would change the repository lockfile. Exit 0 means >=99% of all targets
are within [-30, +50] ms and the compared-only median absolute error is <20 ms;
1 means the selected comparison fails, 2 means an operational error,
and 130 means interruption. With --annotations the annotation gate controls
the exit status; the PocketSphinx candidate report is still produced.
Uncatchable termination cannot guarantee cleanup.
Use --backend flite --rate 1.0 or --rate 1.5 for bundled Flite source audio.
The rate is player configuration, not a transformation of the captured WAV.
Managed Flite source timing ranges are scored only when exactly one complete
word maps unambiguously. Android spans covering multiple complete words are
scored once against the first word's independently aligned onset; interior
words are not given invented onsets. Missing and ambiguous mappings fail.
Highlight scoring requires an explicitly reliable end; false or absent end
reliability is unavailable, even when a source onset is known. Legacy exports
without this flag cannot establish highlight accuracy and fail those targets.
Optionally supply --annotations FILE with hash-bound independent annotations in
--analyze mode. JSON format: {"version": 1, "corpus_sha256": "...",
"wav_sha256": {"chunk.wav": "..."}, "reviewer": "...", "method": "...",
"words": [{"index": 0, "word": "before", "chunk": 0,
"status": "accepted", "onset_ms": 123.0}, ...]}. Missing, duplicated,
non-accepted, or mismatched word rows count as failures. The reviewer must
independently annotate the exact source WAVs without seeing the app cues.
The provenance is a declaration, not a guarantee of annotation quality.
A passing candidate gate is not proof of acoustic accuracy. PocketSphinx's
10 ms frame step is resolution, not validated accuracy; error is unknown.
Recognized tokens map only when the same exact token pairing is present in
all minimum-edit alignments (unit insertion, deletion, and substitution cost).
Missing, substituted, and ambiguously mapped words count as failures.
Neither playback highlighting nor seeks are measured.
"""
import argparse
import csv
import hashlib
from importlib.metadata import PackageNotFoundError, version
import json
import math
from pathlib import Path
import re
import secrets
import shutil
import signal
import statistics
import subprocess
import sys
import tempfile
import time
import wave

PACKAGE_PREFIX = 'com.example.just_read_it.acousticdiag'
NOTICE = ('PocketSphinx forced alignment is a candidate, not manually '
          'adjudicated ground truth. Its 10 ms frame step is resolution, not '
          'validated accuracy; alignment error and uncertainty are unknown. '
          'A passing candidate gate does not prove acoustic accuracy. '
          'Source cues are not playback highlighting or actual seek execution.')
WAV_NAME = re.compile(r'just_read_it_android_\d+_\d+\.wav\Z')
FLITE_WAV_NAME = re.compile(r'just_read_it_flite_(?:start_\d+|queue_\d+_\d+)\.wav\Z')
ANDROID_GENERATED_FILES = (
    'android/app/build.gradle.kts', 'android/build.gradle.kts',
    'android/settings.gradle.kts', 'android/gradle.properties',
    'android/gradlew', 'android/gradle/wrapper/gradle-wrapper.jar',
    'android/gradle/wrapper/gradle-wrapper.properties',
    'android/app/src/debug/AndroidManifest.xml',
    'android/app/src/main/res/values/styles.xml',
    'android/app/src/main/res/mipmap-hdpi/ic_launcher.png',
)
ANDROID_SOURCES = (
    'android/app/src/main/AndroidManifest.xml',
    'android/app/src/main/kotlin/com/example/just_read_it/MainActivity.kt',
    'android/app/src/main/kotlin/com/example/just_read_it/AndroidTtsTiming.kt',
)


def run(args, **kwargs):
    return subprocess.run([str(a) for a in args], check=True, **kwargs)


def prepare_copy(root, dest, package, backend='android'):
    shutil.copytree(root, dest, ignore=shutil.ignore_patterns(
        'build', '.dart_tool', '.gradle', '.kotlin', '.idea', '.git',
        'local.properties', '.flutter-plugins-dependencies'))
    missing_sources = [name for name in ANDROID_SOURCES if not (dest / name).is_file()]
    if missing_sources:
        raise RuntimeError('Required Android sources missing: ' + ', '.join(missing_sources))
    missing_generated = [name for name in ANDROID_GENERATED_FILES if not (dest / name).is_file()]
    if missing_generated:
        # Flutter may rewrite pubspec.lock even with --no-pub/--no-overwrite.
        # Restore the copied lockfile so --enforce-lockfile remains meaningful.
        protected = {name: (dest / name).read_bytes() for name in ANDROID_SOURCES}
        protected['pubspec.yaml'] = (dest / 'pubspec.yaml').read_bytes()
        lock = dest / 'pubspec.lock'
        if not lock.is_file():
            raise RuntimeError('Source pubspec.lock is missing; cannot preserve dependency resolution')
        lock_bytes = lock.read_bytes()
        try:
            run(['flutter', 'create', '--no-pub', '--no-overwrite',
                 '--platforms=android', '--project-name', 'just_read_it', '.'],
                cwd=dest, timeout=900)
        finally:
            lock.write_bytes(lock_bytes)
        changed = [name for name, content in protected.items()
                   if not (dest / name).is_file() or (dest / name).read_bytes() != content]
        if changed:
            raise RuntimeError('Flutter create changed protected files in the temporary copy: '
                               + ', '.join(changed))
        missing_generated = [name for name in ANDROID_GENERATED_FILES if not (dest / name).is_file()]
        if missing_generated:
            raise RuntimeError('Flutter create did not generate required Android files: '
                               + ', '.join(missing_generated))
    gradle = dest / 'android/app/build.gradle.kts'
    text = gradle.read_text(encoding='utf-8')
    old = 'applicationId = "com.example.just_read_it"'
    namespace = 'namespace = "com.example.just_read_it"'
    if text.count(old) != 1 or text.count(namespace) != 1:
        raise RuntimeError('Cannot uniquely locate original applicationId and namespace')
    text = text.replace(old, f'applicationId = "{package}"')
    gradle.write_text(text.replace(namespace, f'namespace = "{package}"'), encoding='utf-8')
    manifest = dest / 'android/app/src/main/AndroidManifest.xml'
    text = manifest.read_text(encoding='utf-8')
    activity = 'android:name=".MainActivity"'
    if text.count(activity) != 1:
        raise RuntimeError('Cannot uniquely locate MainActivity')
    manifest.write_text(text.replace(activity,
        'android:name="com.example.just_read_it.MainActivity"'), encoding='utf-8')
    if backend == 'android':
        bridge = dest / 'android/app/src/main/kotlin/com/example/just_read_it/AndroidTtsTiming.kt'
        text = bridge.read_text(encoding='utf-8')
        old = 'val status = current.synthesizeToFile(request.text, Bundle(), request.file, request.id)'
        if text.count(old) != 1:
            raise RuntimeError('Cannot uniquely locate native synthesis call')
        new = ('File(request.file.absolutePath + ".txt").writeText(request.text, Charsets.UTF_8)\n'
               '            ' + old)
        bridge.write_text(text.replace(old, new), encoding='utf-8')
    elif backend == 'flite':
        service = dest / 'lib/services/tts_service.dart'
        text = service.read_text(encoding='utf-8')
        for old, sidecar in (
            ('final firstDuration = await wavDuration(firstFile);',
             "await File('${firstFile.path}.txt').writeAsString(chunks.first, flush: true);"),
            ('final duration = await wavDuration(file);',
             "await File('${file.path}.txt').writeAsString(chunks[index], flush: true);"),
        ):
            if text.count(old) != 1:
                raise RuntimeError('Cannot uniquely locate Flite source capture point: ' + old)
            text = text.replace(old, sidecar + '\n    ' + old)
        service.write_text(text, encoding='utf-8')
    else:
        raise ValueError('Unknown capture backend')


def _utf16_length(text):
    return len(text.encode('utf-16-le')) // 2


def source_ranges_by_word(metadata, by_index):
    """Map Flite words or Android spans without inventing inner-word onsets."""
    chunks = metadata['chunks']
    source_chunks = metadata.get('sourceRanges')
    if not isinstance(source_chunks, list) or len(source_chunks) != len(chunks):
        raise ValueError('Source timing chunks do not match audio chunks')
    result = {}
    text_offset = 0
    word_offset = 0
    for chunk_index, (chunk, source) in enumerate(zip(chunks, source_chunks)):
        text = chunk['text']
        length = _utf16_length(text)
        if (not isinstance(source, dict) or type(source.get('textStart')) is not int or
                type(source.get('textLength')) is not int or
                source['textStart'] != text_offset or source['textLength'] != length or
                not isinstance(source.get('timings'), list)):
            raise ValueError('Source timing chunk offsets do not match synthesis text')
        chunk_words = []
        for match in re.finditer(r'[A-Za-z]+', text):
            index = word_offset + len(chunk_words)
            boundary = by_index.get(index)
            start = text_offset + _utf16_length(text[:match.start()])
            end = text_offset + _utf16_length(text[:match.end()])
            if (not boundary or boundary.get('start') != start or boundary.get('end') != end or
                    boundary.get('word', '').lower() != match.group().lower()):
                raise ValueError('Document boundary offsets do not match synthesis text')
            chunk_words.append(boundary)
        for timing in source['timings']:
            if not isinstance(timing, dict):
                matches = chunk_words
                problem = 'invalid source timing range'
            else:
                start, end = timing.get('textStart'), timing.get('textEnd')
                if (type(start) is not int or type(end) is not int or
                        not 0 <= start < end <= length):
                    matches = chunk_words
                    problem = 'invalid source timing range'
                else:
                    start += text_offset
                    end += text_offset
                    matches = [b for b in chunk_words if b['start'] < end and b['end'] > start]
                    problem = None
                    is_android_group = (metadata.get('backend', 'android') == 'android' and
                                        len(matches) > 1 and
                                        all(start <= b['start'] and end >= b['end'] for b in matches))
                    if ((len(matches) != 1 and not is_android_group) or
                            (matches and (start > matches[0]['start'] or end < matches[0]['end']))):
                        problem = 'ambiguous, partial, or multiword source range'
                    elif (type(timing.get('startUs')) is not int or
                          type(timing.get('endUs')) is not int or
                          not 0 <= timing['startUs'] < timing['endUs']):
                        problem = 'invalid source timing range'
            for boundary in matches:
                entry = {'wordIndex': boundary['index'], 'chunkIndex': chunk_index,
                         'hasSourceTiming': problem is None}
                if problem is None:
                    entry.update(localStartUs=timing['startUs'], localEndUs=timing['endUs'],
                                 hasReliableEnd=timing.get('hasReliableEnd'))
                    if len(matches) > 1:
                        entry['groupFirst'] = matches[0]['index']
                        entry['groupMembers'] = [b['index'] for b in matches]
                        if boundary['index'] != matches[0]['index']:
                            entry.pop('localStartUs')
                            entry.pop('localEndUs')
                else:
                    entry['sourceProblem'] = problem
                result.setdefault(boundary['index'], []).append(entry)
        text_offset += length
        word_offset += len(chunk_words)
    if word_offset != len(by_index):
        raise ValueError('Source timing chunks do not cover document boundaries')
    for entries in result.values():
        for entry in entries:
            members = entry.get('groupMembers')
            if members and any(len(result.get(index, [])) != 1 for index in members):
                entry['sourceProblem'] = 'ambiguous overlapping Android source spans'
                entry['hasSourceTiming'] = False
                entry.pop('groupFirst', None)
    return result


def compare_words(metadata, align_chunk):
    """Compare all document words; missing or ambiguous inputs are failures.

    align_chunk(index, chunk, words) returns (onsets_ms, duration_seconds), or
    raises an exception if that chunk cannot be aligned. It is intentionally
    injectable so host tests need no speech model, FFmpeg, or emulator.
    """
    boundaries = metadata['boundaries']
    chunks = metadata['chunks']
    by_index = {b['index']: b for b in boundaries}
    if not boundaries or len(by_index) != len(boundaries) or sorted(by_index) != list(range(len(boundaries))):
        raise ValueError('Invalid document word indices')
    if ''.join(c['text'] for c in chunks) != metadata['corpus']:
        raise ValueError('Exact chunk text does not match corpus')
    if metadata.get('cueRepresentation') == 'source-ranges':
        cues = source_ranges_by_word(metadata, by_index)
    else:
        cues = {}
        for cue in metadata['cues']:
            cues.setdefault(cue['wordIndex'], []).append(cue)
    if any(type(index) is not int or index not in by_index for index in cues):
        raise ValueError('Cue index is outside the document')
    results = []
    offset = 0
    for expected_chunk, chunk in enumerate(chunks):
        if chunk['index'] != expected_chunk:
            raise ValueError('Chunk indices are missing or out of order')
        # The fixed corpus contains ASCII word tokens, without spoken expansions.
        words = [m.group().lower() for m in re.finditer(r'[A-Za-z]+', chunk['text'])]
        problem = None
        onsets = []
        duration = 0
        try:
            onsets, duration = align_chunk(expected_chunk, chunk, words)
            if len(onsets) != len(words) or not math.isfinite(duration) or duration <= 0:
                raise ValueError('alignment word count or duration is invalid')
            present = [t for t in onsets if t is not None]
            if any(type(t) not in (int, float) or not math.isfinite(t) or
                   t < 0 or t >= duration * 1000 for t in present):
                raise ValueError('reference onset is invalid')
            if any(a >= b for a, b in zip(present, present[1:])):
                raise ValueError('reference onsets are not strictly increasing')
        except (OSError, ValueError, RuntimeError, subprocess.CalledProcessError, wave.Error) as exc:
            problem = str(exc)
        for local, word in enumerate(words):
            index = offset + local
            row = {'index': index, 'word': word, 'chunk': expected_chunk,
                   'scored': True, 'group_first_index': None, 'has_reliable_end': None,
                   'cue_ms': None, 'candidate_ms': None,
                   'signed_error_ms': None, 'absolute_error_ms': None,
                   'within_signed_window': False, 'failure': None}
            boundary = by_index.get(index)
            options = cues.get(index, [])
            if len(options) == 1:
                row['has_reliable_end'] = options[0].get('hasReliableEnd')
            if not boundary or boundary['word'].lower() != word:
                row['failure'] = 'word mapping missing or ambiguous'
            elif len(options) != 1:
                row['failure'] = 'missing or duplicate cue'
            elif options[0].get('chunkIndex') != expected_chunk:
                row['failure'] = 'cue mapped to wrong chunk'
            elif options[0].get('sourceProblem'):
                row['failure'] = options[0]['sourceProblem']
            elif options[0].get('groupFirst', index) != index:
                row['scored'] = False
                row['group_first_index'] = options[0]['groupFirst']
            elif options[0].get('hasReliableEnd') is False:
                row['failure'] = 'highlight unavailable: source end is unreliable'
            elif options[0].get('hasReliableEnd') is not True:
                row['failure'] = 'highlight unavailable: source end reliability unknown'
            elif problem is not None:
                row['failure'] = 'alignment unavailable: ' + problem
            elif onsets[local] is None:
                row['failure'] = 'reference missing or ambiguous'
            elif (type(options[0].get('localStartUs')) is not int or
                  not 0 <= options[0]['localStartUs'] < duration * 1000000):
                row['failure'] = 'invalid cue onset'
            elif (metadata.get('cueRepresentation') == 'source-ranges' and
                  options[0]['localEndUs'] > duration * 1000000):
                row['failure'] = 'invalid source timing range'
            else:
                cue_ms = options[0]['localStartUs'] / 1000
                candidate_ms = onsets[local]
                signed_us = options[0]['localStartUs'] - candidate_ms * 1000
                signed_ms = signed_us / 1000
                row.update(cue_ms=cue_ms, candidate_ms=candidate_ms,
                           signed_error_ms=signed_ms, absolute_error_ms=abs(signed_ms))
                row['within_signed_window'] = -30000 <= signed_us <= 50000
                if not row['within_signed_window']:
                    row['failure'] = 'candidate signed error outside [-30, +50] ms'
            results.append(row)
        offset += len(words)
    if offset != len(boundaries):
        raise ValueError('Chunk words do not cover every document boundary')
    scored = [row for row in results if row['scored']]
    absolute_errors = sorted(row['absolute_error_ms'] for row in scored
                             if row['absolute_error_ms'] is not None)
    signed_errors = sorted(row['signed_error_ms'] for row in scored
                           if row['signed_error_ms'] is not None)
    passed = sum(row['within_signed_window'] for row in scored)
    total = len(scored)
    p50_absolute = statistics.median(absolute_errors) if absolute_errors else None
    window_passed = passed * 100 >= 99 * total
    median_passed = p50_absolute is not None and p50_absolute < 20
    gate_passed = window_passed and median_passed
    def p99(values):
        return values[math.ceil(.99 * len(values)) - 1] if values else None
    summary = {
        'notice': NOTICE, 'words_total': len(boundaries), 'targets_total': total,
        'grouped_interior_words': len(results) - total, 'chunks': len(chunks),
        'compared': len(absolute_errors), 'unavailable_or_ambiguous': total - len(absolute_errors),
        'signed_error_definition': 'source cue onset minus independent candidate onset; negative is early',
        'window_ms_inclusive': [-30, 50],
        'within_signed_window': passed,
        'within_signed_window_percent_all_targets': 100 * passed / total,
        'candidate_gate_min_percent': 99, 'candidate_window_gate_passed': window_passed,
        'candidate_p50_absolute_limit_ms_exclusive': 20,
        'candidate_p50_absolute_gate_passed': median_passed, 'candidate_gate_passed': gate_passed,
        'percentile_population': 'compared targets only; missing targets fail the window denominator',
        'p50_method': 'median; average of middle values for even counts',
        'p99_method': 'nearest rank',
        'p50_signed_error_ms_compared_only': statistics.median(signed_errors) if signed_errors else None,
        'p99_signed_error_ms_compared_only': p99(signed_errors),
        'p50_absolute_error_ms_compared_only': p50_absolute,
        'p99_absolute_error_ms_compared_only': p99(absolute_errors),
        'reference_alignment_frame_step_ms': 10,
        'reference_alignment_accuracy_validated': False,
        'reference_alignment_error_ms': None,
        'reference_alignment_uncertainty': 'unknown; frame resolution is not validated accuracy',
        'measurement': 'source highlight eligibility and cue vs PocketSphinx candidate onset',
        'unreliable_end_targets': sum(r['failure'] == 'highlight unavailable: source end is unreliable'
                                      for r in scored),
        'unknown_end_reliability_targets': sum(
            r['failure'] == 'highlight unavailable: source end reliability unknown' for r in scored),
        'playback_accuracy': 'unmeasured: no synchronized post-player audio capture',
        'actual_playback_by_rate_and_route': {
            rate: {route: 'unmeasured' for route in ('pixel_speaker', 'bluetooth')}
            for rate in ('1.0x', '1.5x')},
        'seek_accuracy': 'unmeasured: no seek execution captured',
        'playback_performed_during_capture': metadata.get('playbackPerformed'),
        'configured_playback_rate': metadata.get('playbackRate'),
        'backend': metadata.get('backend', 'android'),
        'cue_representation': metadata.get('cueRepresentation', 'word-cues'),
        'missing_cue_words': sum(1 for b in boundaries if not cues.get(b['index'])),
        'duplicate_cue_words': sum(1 for b in boundaries if len(cues.get(b['index'], [])) > 1),
        'cues_without_source_timing': sum(
            1 for b in boundaries if len(cues.get(b['index'], [])) != 1 or
            cues[b['index']][0].get('hasSourceTiming') is False),
        'source_timing_provenance_available': (
            metadata.get('cueRepresentation') == 'source-ranges' or
            (bool(metadata['cues']) and all('hasSourceTiming' in cue for cue in metadata['cues']))),
        'failures': [r for r in scored if not r['within_signed_window']],
    }
    return summary, results


def check_dependencies(device_mode):
    try:
        installed = version('pocketsphinx')
    except PackageNotFoundError as exc:
        raise RuntimeError('Install pocketsphinx==5.1.1 in the Python environment') from exc
    if installed != '5.1.1':
        raise RuntimeError(f'pocketsphinx==5.1.1 required; found {installed}')
    try:
        from pocketsphinx import Decoder
        if Decoder(samprate=16000, loglevel='ERROR').lookup_word('the') is None:
            raise RuntimeError('PocketSphinx English dictionary is unavailable')
    except (ImportError, OSError, ValueError, RuntimeError) as exc:
        raise RuntimeError(f'Cannot load PocketSphinx English model: {exc}') from exc
    for command in (('adb', 'flutter', 'ffmpeg') if device_mode else ('ffmpeg',)):
        if not shutil.which(command):
            raise RuntimeError(f'{command} is required on PATH')
    return Decoder


def annotation_align(data_dir, metadata, annotation_path, output):
    """Compare hash-bound, independently supplied source-audio annotations."""
    annotation = json.loads(annotation_path.read_text(encoding='utf-8'))
    corpus_hash = hashlib.sha256(metadata['corpus'].encode('utf-8')).hexdigest()
    wav_hashes = {c['wav']: hashlib.sha256((data_dir / c['wav']).read_bytes()).hexdigest()
                  for c in metadata['chunks']}
    if (annotation.get('version') != 1 or annotation.get('corpus_sha256') != corpus_hash or
            annotation.get('wav_sha256') != wav_hashes):
        raise ValueError('Annotation version or source hashes do not match capture')
    for field in ('reviewer', 'method'):
        if not isinstance(annotation.get(field), str) or not annotation[field].strip():
            raise ValueError('Annotation reviewer and method are required')
    if not isinstance(annotation.get('words'), list):
        raise ValueError('Annotation words must be a list')
    by_index = {}
    for row in annotation['words']:
        if not isinstance(row, dict) or type(row.get('index')) is not int or not 0 <= row['index'] < len(metadata['boundaries']):
            raise ValueError('Annotation word index is outside the document')
        by_index.setdefault(row['index'], []).append(row)
    offset = 0
    def align_chunk(index, chunk, words):
        nonlocal offset
        start = offset
        offset += len(words)
        with wave.open(str(data_dir / chunk['wav']), 'rb') as audio:
            duration = audio.getnframes() / audio.getframerate()
        onsets = []
        for local, word in enumerate(words):
            entries = by_index.get(start + local, [])
            row = entries[0] if len(entries) == 1 else {}
            onset = row.get('onset_ms')
            if (row.get('status') != 'accepted' or row.get('word') != word or
                    type(row.get('chunk')) is not int or row['chunk'] != index or
                    type(onset) not in (int, float) or not math.isfinite(onset) or
                    not 0 <= onset < duration * 1000):
                onset = None
            onsets.append(onset)
        return onsets, duration
    summary, rows = compare_words(metadata, align_chunk)
    summary['notice'] = ('Comparison against supplied independent source-audio annotations; '
                         'reviewer and methodology are self-declared, not verified. '
                         'Reference measurement error and uncertainty are unknown. '
                         'Playback and seek accuracy are unmeasured.')
    summary['reference_alignment_uncertainty'] = 'unknown; annotation accuracy is not validated'
    summary['reference_alignment_frame_step_ms'] = None
    summary['signed_error_definition'] = 'source cue onset minus independent annotation onset; negative is early'
    summary['measurement'] = 'source highlight eligibility and cue vs supplied independent annotation onset'
    for row in rows:
        row['annotation_ms'] = row.pop('candidate_ms')
        if row['failure'] == 'candidate signed error outside [-30, +50] ms':
            row['failure'] = 'annotation signed error outside [-30, +50] ms'
    summary['annotation_reviewer'] = annotation['reviewer']
    summary['annotation_method'] = annotation['method']
    summary['annotation_sha256'] = hashlib.sha256(annotation_path.read_bytes()).hexdigest()
    summary['corpus_sha256'] = corpus_hash
    summary['wav_sha256'] = wav_hashes
    summary['annotation_gate_passed'] = summary.pop('candidate_gate_passed')
    summary['annotation_window_gate_passed'] = summary.pop('candidate_window_gate_passed')
    summary['annotation_p50_absolute_gate_passed'] = summary.pop('candidate_p50_absolute_gate_passed')
    summary['annotation_p50_absolute_limit_ms_exclusive'] = summary.pop('candidate_p50_absolute_limit_ms_exclusive')
    summary['annotation_gate_min_percent'] = summary.pop('candidate_gate_min_percent')
    with (output / 'annotation-report.json').open('x', encoding='utf-8') as f:
        json.dump(summary, f, indent=2)
        f.write('\n')
    with (output / 'annotation-words.csv').open('x', newline='', encoding='utf-8') as f:
        writer = csv.DictWriter(f, fieldnames=list(rows[0]))
        writer.writeheader()
        writer.writerows(rows)
    print(json.dumps(summary, indent=2))
    return 0 if summary['annotation_gate_passed'] else 1


def unique_candidate_onsets(words, segments, duration):
    """Return an onset only for exact pairs shared by all optimal edit paths.

    Unit-cost Levenshtein edits make the definition of an optimal sequence
    alignment explicit. Prefix and suffix distances identify every edge that
    belongs to at least one optimum, including deletion and substitution edges.
    A word is usable only if its only possible consuming edge is the same exact
    emitted token in every optimum. Timestamps never break sequence ties.
    """
    emitted = [re.sub(r'\(\d+\)$', '', s.word.lower()) for s in segments]
    n, m = len(words), len(emitted)
    forward = [[0] * (m + 1) for _ in range(n + 1)]
    backward = [[0] * (m + 1) for _ in range(n + 1)]
    for i in range(n + 1):
        forward[i][0] = i
    for j in range(m + 1):
        forward[0][j] = j
    for i in range(1, n + 1):
        for j in range(1, m + 1):
            forward[i][j] = min(forward[i - 1][j] + 1,
                                forward[i][j - 1] + 1,
                                forward[i - 1][j - 1] + (words[i - 1] != emitted[j - 1]))
    for i in range(n, -1, -1):
        backward[i][m] = n - i
    for j in range(m, -1, -1):
        backward[n][j] = m - j
    for i in range(n - 1, -1, -1):
        for j in range(m - 1, -1, -1):
            backward[i][j] = min(backward[i + 1][j] + 1,
                                 backward[i][j + 1] + 1,
                                 backward[i + 1][j + 1] + (words[i] != emitted[j]))
    optimum = forward[n][m]
    onsets = [None] * n
    for i in range(n):
        possible = set()
        for j in range(m + 1):
            if forward[i][j] + 1 + backward[i + 1][j] == optimum:
                possible.add(None)
            if j < m:
                cost = int(words[i] != emitted[j])
                if forward[i][j] + cost + backward[i + 1][j + 1] == optimum:
                    possible.add(j if cost == 0 else None)
        if len(possible) != 1 or None in possible:
            continue
        segment = segments[next(iter(possible))]
        start, end = segment.start_frame, segment.end_frame
        if (type(start) is int and type(end) is int and
                0 <= start <= end and start * 10 < duration * 1000):
            onsets[i] = start * 10
    # A malformed decoder time sequence is not evidence for either affected word.
    invalid = set()
    for i, first in enumerate(onsets):
        if first is None:
            continue
        for j in range(i + 1, n):
            if onsets[j] is not None and first >= onsets[j]:
                invalid.update((i, j))
    for i in invalid:
        onsets[i] = None
    return onsets


def candidate_align(data_dir, output, decoder_type, annotations=None):
    metadata = json.loads((data_dir / 'acoustic-metadata.json').read_text(encoding='utf-8'))
    if len(metadata['boundaries']) != 380:
        raise ValueError('Expected exactly 380 corpus words')
    for chunk in metadata['chunks']:
        if (not isinstance(chunk.get('wav'), str) or
                not (WAV_NAME.fullmatch(chunk['wav']) or FLITE_WAV_NAME.fullmatch(chunk['wav']))):
            raise ValueError('Unsafe chunk filename')
    with tempfile.TemporaryDirectory(prefix='jri-acoustic-align-') as scratch:
        def align_chunk(index, chunk, words):
            decoder = decoder_type(samprate=16000, loglevel='ERROR')
            missing = sorted({word for word in words if decoder.lookup_word(word) is None})
            if missing:
                raise ValueError('dictionary OOV: ' + ', '.join(missing))
            normalized = Path(scratch) / f'chunk-{index:03d}.wav'
            run(['ffmpeg', '-nostdin', '-n', '-loglevel', 'error', '-i', data_dir / chunk['wav'],
                 '-ac', '1', '-ar', '16000', '-c:a', 'pcm_s16le', normalized])
            with wave.open(str(normalized), 'rb') as audio:
                if audio.getnchannels() != 1 or audio.getsampwidth() != 2 or audio.getframerate() != 16000:
                    raise ValueError('invalid resampled WAV format')
                duration = audio.getnframes() / 16000
                pcm = audio.readframes(audio.getnframes())
            decoder.set_align_text(' '.join(words))
            decoder.start_utt()
            decoder.process_raw(pcm, full_utt=True)
            decoder.end_utt()
            segments = [s for s in decoder.seg()
                        if not (s.word.startswith('<') or s.word.startswith('['))]
            return unique_candidate_onsets(words, segments, duration), duration
        summary, results = compare_words(metadata, align_chunk)
    ffmpeg_version = run(['ffmpeg', '-version'], capture_output=True, text=True).stdout.splitlines()
    if not ffmpeg_version:
        raise RuntimeError('FFmpeg did not report its version')
    summary.update({
        'pocketsphinx_version': version('pocketsphinx'),
        'candidate_token_mapping': ('exact pairs common to all unit-cost minimum-edit '
                                    'alignments; missing or ambiguous words fail'),
        'python_version': sys.version.split()[0],
        'ffmpeg_version': ffmpeg_version[0],
        'corpus_sha256': hashlib.sha256(metadata['corpus'].encode('utf-8')).hexdigest(),
        'wav_sha256': {c['wav']: hashlib.sha256((data_dir / c['wav']).read_bytes()).hexdigest()
                       for c in metadata['chunks'] if (data_dir / c['wav']).is_file()},
    })
    with (output / 'report.json').open('x', encoding='utf-8') as f:
        json.dump(summary, f, indent=2)
        f.write('\n')
    with (output / 'words.csv').open('x', newline='', encoding='utf-8') as f:
        writer = csv.DictWriter(f, fieldnames=list(results[0]))
        writer.writeheader()
        writer.writerows(results)
    print(json.dumps(summary, indent=2))
    if annotations is not None:
        return annotation_align(data_dir, metadata, annotations, output)
    return 0 if summary['candidate_gate_passed'] else 1


def package_installed(adb, package):
    packages = run(adb + ['shell', 'pm', 'list', 'packages'],
                   capture_output=True, text=True).stdout.splitlines()
    return 'package:' + package in packages


def capture(adb, output, decoder_type, enforce_lockfile=False, backend='android', rate=1.0):
    if run(adb + ['shell', 'getprop', 'ro.kernel.qemu'], capture_output=True, text=True).stdout.strip() != '1':
        raise RuntimeError('Refusing to run on a non-emulator device')
    package = PACKAGE_PREFIX + secrets.token_hex(6)
    if package_installed(adb, package):
        raise RuntimeError(f'{package} is already installed; refusing to replace or remove it')
    started = time.monotonic()
    source = output / 'source'
    source.mkdir()
    print(f'Output: {output}\nTemporary package: {package}', flush=True)
    invoked = False
    try:
        with tempfile.TemporaryDirectory(prefix='jri-acoustic-build-') as scratch:
            copy = Path(scratch) / 'flutter_client'
            if backend == 'android':
                prepare_copy(Path(__file__).resolve().parent.parent, copy, package)
            else:
                prepare_copy(Path(__file__).resolve().parent.parent, copy, package, backend=backend)
            if backend == 'flite':
                libs = sorted((copy / 'android/app/src/main/jniLibs').glob('*/librust_core.so'))
                if not libs:
                    raise RuntimeError('Bundled Rust libraries are missing from the temporary project')
                with (output / 'native-libraries-sha256.json').open('x', encoding='utf-8') as f:
                    json.dump({str(lib.relative_to(copy)): hashlib.sha256(lib.read_bytes()).hexdigest()
                               for lib in libs}, f, indent=2)
                    f.write('\n')
            flutter_version = run(['flutter', '--version', '--machine'],
                                  capture_output=True, text=True).stdout
            json.loads(flutter_version)
            with (output / 'flutter-version.json').open('x', encoding='utf-8') as f:
                f.write(flutter_version)
            pub = ['flutter', 'pub', 'get']
            if enforce_lockfile:
                pub.append('--enforce-lockfile')
            run(pub, cwd=copy, timeout=900)
            with (output / 'resolved-pubspec.lock').open('xb') as f:
                f.write((copy / 'pubspec.lock').read_bytes())
            invoked = True
            run(['flutter', 'drive', '-d', adb[2],
                 '--driver=test_driver/integration_test.dart',
                 '--target=integration_test/android_acoustic_accuracy_test.dart',
                 '--dart-define=JRI_ACOUSTIC_PACKAGE=' + package,
                 '--dart-define=JRI_ACOUSTIC_BACKEND=' + backend,
                 '--dart-define=JRI_ACOUSTIC_RATE=' + str(rate),
                 '--no-pub', '--keep-app-running', '--timeout=300'], cwd=copy, timeout=900)
            metadata = run(adb + ['exec-out', 'run-as', package, 'cat', 'cache/acoustic-metadata.json'],
                           capture_output=True).stdout
            (source / 'acoustic-metadata.json').write_bytes(metadata)
            data = json.loads(metadata)
            if data.get('backend') != backend or data.get('playbackRate') != rate:
                raise ValueError('Capture backend or configured rate does not match request')
            for chunk in data['chunks']:
                name = chunk['wav']
                pattern = WAV_NAME if backend == 'android' else FLITE_WAV_NAME
                if not isinstance(name, str) or not pattern.fullmatch(name):
                    raise ValueError('Unsafe chunk filename')
                wav = run(adb + ['exec-out', 'run-as', package, 'cat', 'cache/' + name],
                          capture_output=True).stdout
                if not wav.startswith(b'RIFF'):
                    raise ValueError(f'{name}: not a WAV')
                with (source / name).open('xb') as f:
                    f.write(wav)
        status = candidate_align(source, output, decoder_type)
        print(f'Output: {output}\nTotal elapsed: {time.monotonic() - started:.1f} seconds', flush=True)
        return status
    finally:
        if invoked and package_installed(adb, package):
            # This exact random package was confirmed absent before invocation.
            result = run(adb + ['uninstall', package], capture_output=True, text=True)
            if 'Success' not in result.stdout:
                raise RuntimeError(f'Temporary package cleanup failed: {result.stdout} {result.stderr}')
            print(f'Removed temporary package: {package}', flush=True)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument('--device', help='adb serial of a connected Android emulator')
    mode.add_argument('--analyze', type=Path, help='Existing source directory (read-only)')
    parser.add_argument('--output', type=Path, required=True,
                        help='New directory for retained results; must not already exist')
    parser.add_argument('--backend', choices=('android', 'flite'),
                        help='Capture backend (default: android)')
    parser.add_argument('--rate', type=float, choices=(1.0, 1.5),
                        help='Configured player rate; source audio is not post-player output')
    parser.add_argument('--annotations', type=Path,
                        help='Hash-bound independent source annotations, only with --analyze')
    parser.add_argument('--enforce-lockfile', action='store_true',
                        help='Fail capture if Flutter would change the source lockfile')
    args = parser.parse_args(argv)
    if args.analyze and args.enforce_lockfile:
        parser.error('--enforce-lockfile applies only to capture')
    if args.analyze and (args.backend is not None or args.rate is not None):
        parser.error('--backend and --rate apply only to capture; analysis reads capture metadata')
    if args.annotations and not args.analyze:
        parser.error('--annotations applies only to --analyze')
    decoder_type = check_dependencies(device_mode=bool(args.device))
    if args.analyze:
        source = args.analyze.resolve(strict=True)
        destination = args.output.resolve()
        if destination == source or source in destination.parents:
            raise ValueError('Output must not be inside the source directory')
    # Never delete or reuse existing user data, including an empty directory.
    args.output.mkdir(parents=False, exist_ok=False)
    print(f'Results will be retained in: {args.output}', flush=True)
    if args.analyze:
        return candidate_align(args.analyze, args.output, decoder_type, annotations=args.annotations)
    return capture(['adb', '-s', args.device], args.output, decoder_type,
                   enforce_lockfile=args.enforce_lockfile,
                   backend=args.backend or 'android', rate=args.rate or 1.0)


if __name__ == '__main__':
    def interrupt(_signum, _frame):
        raise KeyboardInterrupt

    for name in ('SIGTERM', 'SIGHUP'):
        if hasattr(signal, name):
            signal.signal(getattr(signal, name), interrupt)
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        print('Diagnostic interrupted; cleanup was attempted.', file=sys.stderr)
        sys.exit(130)
    except (OSError, ValueError, RuntimeError, KeyError, TypeError,
            subprocess.CalledProcessError, subprocess.TimeoutExpired, wave.Error) as exc:
        print(f'Diagnostic error: {exc}', file=sys.stderr)
        sys.exit(2)
