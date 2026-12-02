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
that would change the repository lockfile. Exit 0 means candidate
agreement is >=99%, 1 means it is below 99%, 2 means an operational error,
and 130 means interruption. Uncatchable termination cannot guarantee cleanup.
A passing candidate gate is not proof of acoustic accuracy. PocketSphinx is not
manually adjudicated ground truth, and neither playback nor seeks are measured.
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
import subprocess
import sys
import tempfile
import time
import wave

PACKAGE_PREFIX = 'com.example.just_read_it.acousticdiag'
NOTICE = ('PocketSphinx forced alignment is a candidate, not manually '
          'adjudicated ground truth. A passing gate does not prove acoustic '
          'accuracy. This measures source cues, not playback highlighting '
          'or actual seek execution.')
WAV_NAME = re.compile(r'just_read_it_android_\d+_\d+\.wav\Z')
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


def prepare_copy(root, dest, package):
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
    bridge = dest / 'android/app/src/main/kotlin/com/example/just_read_it/AndroidTtsTiming.kt'
    text = bridge.read_text(encoding='utf-8')
    old = 'val status = current.synthesizeToFile(request.text, Bundle(), request.file, request.id)'
    if text.count(old) != 1:
        raise RuntimeError('Cannot uniquely locate native synthesis call')
    new = ('File(request.file.absolutePath + ".txt").writeText(request.text, Charsets.UTF_8)\n'
           '            ' + old)
    bridge.write_text(text.replace(old, new), encoding='utf-8')


def compare_words(metadata, align_chunk):
    """Compare all document words; missing or ambiguous inputs are failures.

    align_chunk(index, chunk, words) returns (onsets_ms, duration_seconds), or
    raises an exception if that chunk cannot be aligned. It is intentionally
    injectable so host tests need no speech model, FFmpeg, or emulator.
    """
    boundaries = metadata['boundaries']
    chunks = metadata['chunks']
    cues = {}
    for cue in metadata['cues']:
        cues.setdefault(cue['wordIndex'], []).append(cue)
    by_index = {b['index']: b for b in boundaries}
    if not boundaries or len(by_index) != len(boundaries) or sorted(by_index) != list(range(len(boundaries))):
        raise ValueError('Invalid document word indices')
    if any(type(index) is not int or index not in by_index for index in cues):
        raise ValueError('Cue index is outside the document')
    if ''.join(c['text'] for c in chunks) != metadata['corpus']:
        raise ValueError('Exact chunk text does not match corpus')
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
            if any(not isinstance(t, (int, float)) or not math.isfinite(t) or
                   t < 0 or t >= duration * 1000 for t in onsets):
                raise ValueError('candidate onset is invalid')
            if any(a >= b for a, b in zip(onsets, onsets[1:])):
                raise ValueError('candidate onsets are not strictly increasing')
        except (OSError, ValueError, RuntimeError, subprocess.CalledProcessError, wave.Error) as exc:
            problem = str(exc)
        for local, word in enumerate(words):
            index = offset + local
            row = {'index': index, 'word': word, 'chunk': expected_chunk,
                   'cue_ms': None, 'candidate_ms': None, 'error_ms': None,
                   'within_120ms': False, 'failure': None}
            boundary = by_index.get(index)
            options = cues.get(index, [])
            if not boundary or boundary['word'].lower() != word:
                row['failure'] = 'word mapping missing or ambiguous'
            elif len(options) != 1:
                row['failure'] = 'missing or duplicate cue'
            elif options[0].get('chunkIndex') != expected_chunk:
                row['failure'] = 'cue mapped to wrong chunk'
            elif problem is not None:
                row['failure'] = 'alignment unavailable: ' + problem
            elif (not isinstance(options[0].get('localStartUs'), int) or
                  not 0 <= options[0]['localStartUs'] < duration * 1000000):
                row['failure'] = 'invalid cue onset'
            else:
                cue_ms = options[0]['localStartUs'] / 1000
                candidate_ms = onsets[local]
                row.update(cue_ms=cue_ms, candidate_ms=candidate_ms,
                           error_ms=abs(cue_ms - candidate_ms))
                row['within_120ms'] = row['error_ms'] <= 120
                if not row['within_120ms']:
                    row['failure'] = 'candidate difference exceeds 120 ms'
            results.append(row)
        offset += len(words)
    if offset != len(boundaries):
        raise ValueError('Chunk words do not cover every document boundary')
    errors = sorted(row['error_ms'] for row in results if row['error_ms'] is not None)
    passed = sum(row['within_120ms'] for row in results)
    total = len(boundaries)
    # Integer arithmetic ensures exactly 99% passes without float rounding.
    gate_passed = passed * 100 >= 99 * total
    def percentile(p):
        return errors[math.ceil(p * len(errors)) - 1] if errors else None
    summary = {
        'notice': NOTICE, 'words_total': total, 'chunks': len(chunks),
        'compared': len(errors), 'unavailable_or_ambiguous': total - len(errors),
        'within_120ms': passed, 'within_120ms_percent_all_words': 100 * passed / total,
        'candidate_gate_min_percent': 99, 'candidate_gate_passed': gate_passed,
        'p95_absolute_error_ms_compared_only': percentile(.95),
        'p99_absolute_error_ms_compared_only': percentile(.99),
        'failures': [r for r in results if not r['within_120ms']],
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


def candidate_align(data_dir, output, decoder_type):
    metadata = json.loads((data_dir / 'acoustic-metadata.json').read_text(encoding='utf-8'))
    if len(metadata['boundaries']) != 380:
        raise ValueError('Expected exactly 380 corpus words')
    for chunk in metadata['chunks']:
        if not isinstance(chunk.get('wav'), str) or not WAV_NAME.fullmatch(chunk['wav']):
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
            aligned = [re.sub(r'\(\d+\)$', '', s.word.lower()) for s in segments]
            if aligned != words:
                raise ValueError('alignment word sequence is missing or ambiguous')
            if any(s.start_frame < 0 or s.end_frame < s.start_frame for s in segments):
                raise ValueError('invalid candidate alignment segment')
            return [s.start_frame * 10 for s in segments], duration
        summary, results = compare_words(metadata, align_chunk)
    ffmpeg_version = run(['ffmpeg', '-version'], capture_output=True, text=True).stdout.splitlines()
    if not ffmpeg_version:
        raise RuntimeError('FFmpeg did not report its version')
    summary.update({
        'pocketsphinx_version': version('pocketsphinx'),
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
    return 0 if summary['candidate_gate_passed'] else 1


def package_installed(adb, package):
    packages = run(adb + ['shell', 'pm', 'list', 'packages'],
                   capture_output=True, text=True).stdout.splitlines()
    return 'package:' + package in packages


def capture(adb, output, decoder_type, enforce_lockfile=False):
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
            prepare_copy(Path(__file__).resolve().parent.parent, copy, package)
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
                 '--no-pub', '--keep-app-running', '--timeout=300'], cwd=copy, timeout=900)
            metadata = run(adb + ['exec-out', 'run-as', package, 'cat', 'cache/acoustic-metadata.json'],
                           capture_output=True).stdout
            (source / 'acoustic-metadata.json').write_bytes(metadata)
            data = json.loads(metadata)
            for chunk in data['chunks']:
                name = chunk['wav']
                if not isinstance(name, str) or not WAV_NAME.fullmatch(name):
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
    parser.add_argument('--enforce-lockfile', action='store_true',
                        help='Fail capture if Flutter would change the source lockfile')
    args = parser.parse_args(argv)
    if args.analyze and args.enforce_lockfile:
        parser.error('--enforce-lockfile applies only to capture')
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
        return candidate_align(args.analyze, args.output, decoder_type)
    return capture(['adb', '-s', args.device], args.output, decoder_type,
                   enforce_lockfile=args.enforce_lockfile)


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
