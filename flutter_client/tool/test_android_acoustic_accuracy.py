import importlib.util
import json
from pathlib import Path
import shutil
import subprocess
import tempfile
from types import SimpleNamespace
import unittest
from unittest import mock
import wave

MODULE_PATH = Path(__file__).with_name('android_acoustic_accuracy.py')
spec = importlib.util.spec_from_file_location('android_acoustic_accuracy', MODULE_PATH)
diagnostic = importlib.util.module_from_spec(spec)
spec.loader.exec_module(diagnostic)


def fixture(count=100):
    words = ['word'] * count
    text = ' '.join(words)
    return {
        'corpus': text,
        'boundaries': [{'index': i, 'word': word} for i, word in enumerate(words)],
        'chunks': [{'index': 0, 'text': text, 'wav': 'just_read_it_android_1_0.wav'}],
        'cues': [{'wordIndex': i, 'chunkIndex': 0, 'localStartUs': i * 200000}
                 for i in range(count)],
    }


def align(_index, _chunk, words):
    return [i * 200 for i in range(len(words))], len(words) * .2 + 1


class ComparisonTests(unittest.TestCase):
    def test_missing_duplicate_and_wrong_chunk_are_counted(self):
        data = fixture()
        data['cues'] = [c for c in data['cues'] if c['wordIndex'] != 0]
        data['cues'].append(dict(data['cues'][0]))
        next(c for c in data['cues'] if c['wordIndex'] == 2)['chunkIndex'] = 1
        summary, rows = diagnostic.compare_words(data, align)
        self.assertEqual(summary['words_total'], 100)
        self.assertEqual(summary['compared'], 97)
        self.assertEqual(summary['unavailable_or_ambiguous'], 3)
        self.assertEqual(summary['within_120ms'], 97)
        self.assertFalse(summary['candidate_gate_passed'])
        self.assertEqual(rows[0]['failure'], 'missing or duplicate cue')
        self.assertEqual(rows[1]['failure'], 'missing or duplicate cue')
        self.assertEqual(rows[2]['failure'], 'cue mapped to wrong chunk')
        self.assertEqual(len(summary['failures']), 3)

    def test_extra_cue_index_cannot_silently_pass(self):
        data = fixture()
        data['cues'].append({'wordIndex': 999, 'chunkIndex': 0, 'localStartUs': 0})
        with self.assertRaisesRegex(ValueError, 'outside the document'):
            diagnostic.compare_words(data, align)

    def test_gate_includes_exactly_99_percent_and_120ms(self):
        data = fixture()
        data['cues'][1]['localStartUs'] += 120000
        data['cues'][2]['localStartUs'] += 120001
        summary, rows = diagnostic.compare_words(data, align)
        self.assertTrue(rows[1]['within_120ms'])
        self.assertFalse(rows[2]['within_120ms'])
        self.assertEqual(summary['within_120ms'], 99)
        self.assertTrue(summary['candidate_gate_passed'])
        data['cues'][3]['localStartUs'] += 121000
        summary, _ = diagnostic.compare_words(data, align)
        self.assertEqual(summary['within_120ms'], 98)
        self.assertFalse(summary['candidate_gate_passed'])

    def test_gate_is_exact_for_380_words(self):
        data = fixture(380)
        for cue in data['cues'][:3]:
            cue['chunkIndex'] = 1
        summary, _ = diagnostic.compare_words(data, align)
        self.assertEqual(summary['within_120ms'], 377)
        self.assertTrue(summary['candidate_gate_passed'])
        data['cues'][3]['chunkIndex'] = 1
        summary, _ = diagnostic.compare_words(data, align)
        self.assertEqual(summary['within_120ms'], 376)
        self.assertFalse(summary['candidate_gate_passed'])

    def test_unavailable_or_ambiguous_alignment_fails_every_word(self):
        data = fixture()
        def unavailable(*_args):
            raise ValueError('missing audio')
        summary, rows = diagnostic.compare_words(data, unavailable)
        self.assertEqual(summary['words_total'], 100)
        self.assertEqual(summary['compared'], 0)
        self.assertEqual(summary['unavailable_or_ambiguous'], 100)
        self.assertFalse(summary['candidate_gate_passed'])
        self.assertTrue(all('alignment unavailable' in row['failure'] for row in rows))
        self.assertIsNone(summary['p95_absolute_error_ms_compared_only'])

    def test_invalid_cue_onset_is_failure(self):
        data = fixture()
        data['cues'][0]['localStartUs'] = -1
        summary, rows = diagnostic.compare_words(data, align)
        self.assertEqual(rows[0]['failure'], 'invalid cue onset')
        self.assertEqual(summary['unavailable_or_ambiguous'], 1)


class FakeSegment:
    def __init__(self, word, index):
        self.word = word
        self.start_frame = index * 20
        self.end_frame = self.start_frame + 10


class FakeDecoder:
    def __init__(self, **_kwargs):
        self.words = []

    def lookup_word(self, _word):
        return 'W ER D'

    def set_align_text(self, text):
        self.words = text.split()

    def start_utt(self):
        pass

    def process_raw(self, _pcm, full_utt):
        assert full_utt

    def end_utt(self):
        pass

    def seg(self):
        return [FakeSegment(word, i) for i, word in enumerate(self.words)]


def fake_ffmpeg(args, **_kwargs):
    if args == ['ffmpeg', '-version']:
        return SimpleNamespace(stdout='ffmpeg version test\n', stderr='')
    with wave.open(str(args[-1]), 'wb') as audio:
        audio.setnchannels(1)
        audio.setsampwidth(2)
        audio.setframerate(16000)
        audio.writeframes(bytes(16000 * 2 * 77))


class HostIntegrationTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.source = self.root / 'source'
        self.source.mkdir()
        self.data = fixture(380)
        self.metadata = self.source / 'acoustic-metadata.json'
        self.write_metadata()
        (self.source / self.data['chunks'][0]['wav']).write_bytes(b'fixture-input')
        # The old tool overwrote this file; it must remain untouched.
        (self.source / 'resampled-000.wav').write_bytes(b'preserve me')
        self.patches = [
            mock.patch('builtins.print'),
            mock.patch.object(diagnostic, 'check_dependencies', return_value=FakeDecoder),
            mock.patch.object(diagnostic, 'run', side_effect=fake_ffmpeg),
            mock.patch.object(diagnostic, 'version', return_value='5.1.1'),
        ]
        for patch in self.patches:
            patch.start()
            self.addCleanup(patch.stop)

    def write_metadata(self):
        self.metadata.write_text(json.dumps(self.data), encoding='utf-8')

    def test_cli_gate_status_and_reports(self):
        for i in range(4):
            self.data['cues'][i]['chunkIndex'] = 2
        self.write_metadata()
        output = self.root / 'failed-result'
        result = diagnostic.main(['--analyze', str(self.source), '--output', str(output)])
        self.assertEqual(result, 1)
        report = json.loads((output / 'report.json').read_text())
        self.assertEqual(report['within_120ms'], 376)
        self.assertFalse(report['candidate_gate_passed'])
        self.assertEqual(len(report['failures']), 4)
        self.assertTrue((output / 'words.csv').exists())
        self.assertEqual((self.source / 'resampled-000.wav').read_bytes(), b'preserve me')
        self.data['cues'][3]['chunkIndex'] = 0
        self.write_metadata()
        passed = self.root / 'passed-result'
        self.assertEqual(diagnostic.main(['--analyze', str(self.source), '--output', str(passed)]), 0)
        self.assertEqual(json.loads((passed / 'report.json').read_text())['within_120ms'], 377)

    def test_output_inside_source_is_rejected(self):
        with self.assertRaisesRegex(ValueError, 'inside the source'):
            diagnostic.main(['--analyze', str(self.source), '--output', str(self.source / 'new')])
        self.assertFalse((self.source / 'new').exists())

    def test_existing_output_is_never_overwritten(self):
        output = self.root / 'existing'
        output.mkdir()
        (output / 'report.json').write_text('keep')
        with self.assertRaises(FileExistsError):
            diagnostic.main(['--analyze', str(self.source), '--output', str(output)])
        self.assertEqual((output / 'report.json').read_text(), 'keep')
        self.assertEqual((self.source / 'resampled-000.wav').read_bytes(), b'preserve me')

    def test_scratch_is_removed_on_success_and_alignment_failure(self):
        original = tempfile.TemporaryDirectory
        created = []
        def tracked(*args, **kwargs):
            kwargs['dir'] = self.root
            temp = original(*args, **kwargs)
            created.append(Path(temp.name))
            return temp
        with mock.patch.object(diagnostic.tempfile, 'TemporaryDirectory', side_effect=tracked):
            self.assertEqual(diagnostic.main(['--analyze', str(self.source), '--output', str(self.root / 'ok')]), 0)
            def fail_conversion(args, **kwargs):
                if args == ['ffmpeg', '-version']:
                    return fake_ffmpeg(args, **kwargs)
                raise OSError('ffmpeg failed')
            with mock.patch.object(diagnostic, 'run', side_effect=fail_conversion):
                self.assertEqual(diagnostic.main(['--analyze', str(self.source), '--output', str(self.root / 'bad')]), 1)
        self.assertEqual(len(created), 2)
        self.assertTrue(all(not path.exists() for path in created))
        report = json.loads((self.root / 'bad/report.json').read_text())
        self.assertEqual(report['unavailable_or_ambiguous'], 380)


class ProjectRegenerationTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.source = self.root / 'source'
        self.source.mkdir()
        project = MODULE_PATH.parent.parent
        for name in ('pubspec.yaml', 'pubspec.lock', 'lib/main.dart', *diagnostic.ANDROID_SOURCES):
            destination = self.source / name
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(project / name, destination)
        self.package = 'com.example.just_read_it.acousticdiagabcdef123456'
        self.original = {name: (self.source / name).read_bytes()
                         for name in ('pubspec.yaml', 'pubspec.lock', *diagnostic.ANDROID_SOURCES)}

    def write_scaffold(self, destination):
        for name in diagnostic.ANDROID_GENERATED_FILES:
            file = destination / name
            file.parent.mkdir(parents=True, exist_ok=True)
            file.write_text('generated')
        gradle = destination / 'android/app/build.gradle.kts'
        gradle.write_text('namespace = "com.example.just_read_it"\n'
                          'applicationId = "com.example.just_read_it"\n')

    def test_missing_generated_files_trigger_create_and_restore_lock(self):
        destination = self.root / 'copy'
        def fake_create(args, **kwargs):
            self.assertEqual(args, ['flutter', 'create', '--no-pub', '--no-overwrite',
                                    '--platforms=android', '--project-name', 'just_read_it', '.'])
            self.assertEqual(kwargs['cwd'], destination)
            self.write_scaffold(destination)
            (destination / 'pubspec.lock').write_text('flutter rewrote this')
        with mock.patch.object(diagnostic, 'run', side_effect=fake_create) as call:
            diagnostic.prepare_copy(self.source, destination, self.package)
        call.assert_called_once()
        self.assertEqual((destination / 'pubspec.lock').read_bytes(), self.original['pubspec.lock'])
        self.assertEqual((destination / diagnostic.ANDROID_SOURCES[1]).read_bytes(),
                         self.original[diagnostic.ANDROID_SOURCES[1]])
        for name, content in self.original.items():
            self.assertEqual((self.source / name).read_bytes(), content)
        self.assertIn(self.package, (destination / 'android/app/build.gradle.kts').read_text())

    def test_existing_complete_scaffold_does_not_run_create(self):
        self.write_scaffold(self.source)
        with mock.patch.object(diagnostic, 'run') as call:
            diagnostic.prepare_copy(self.source, self.root / 'copy', self.package)
        call.assert_not_called()

    def test_partial_scaffold_triggers_create(self):
        self.write_scaffold(self.source)
        (self.source / 'android/settings.gradle.kts').unlink()
        destination = self.root / 'copy'
        def fake_create(_args, **_kwargs):
            (destination / 'android/settings.gradle.kts').write_text('generated')
        with mock.patch.object(diagnostic, 'run', side_effect=fake_create) as call:
            diagnostic.prepare_copy(self.source, destination, self.package)
        call.assert_called_once()
        self.assertTrue((destination / 'android/settings.gradle.kts').is_file())
        self.assertFalse((self.source / 'android/settings.gradle.kts').exists())

    def test_create_failure_restores_lock_in_copy(self):
        destination = self.root / 'copy'
        def fake_create(_args, **_kwargs):
            (destination / 'pubspec.lock').write_text('overwritten')
            raise subprocess.CalledProcessError(1, 'flutter create')
        with mock.patch.object(diagnostic, 'run', side_effect=fake_create):
            with self.assertRaises(subprocess.CalledProcessError):
                diagnostic.prepare_copy(self.source, destination, self.package)
        self.assertEqual((destination / 'pubspec.lock').read_bytes(), self.original['pubspec.lock'])
        self.assertEqual((self.source / 'pubspec.lock').read_bytes(), self.original['pubspec.lock'])

    def test_create_that_changes_protected_source_fails(self):
        destination = self.root / 'copy'
        def fake_create(_args, **_kwargs):
            self.write_scaffold(destination)
            (destination / diagnostic.ANDROID_SOURCES[1]).write_text('overwritten')
            (destination / 'pubspec.lock').write_text('overwritten')
        with mock.patch.object(diagnostic, 'run', side_effect=fake_create):
            with self.assertRaisesRegex(RuntimeError, 'changed protected files'):
                diagnostic.prepare_copy(self.source, destination, self.package)
        self.assertEqual((destination / 'pubspec.lock').read_bytes(), self.original['pubspec.lock'])
        self.assertEqual((self.source / diagnostic.ANDROID_SOURCES[1]).read_bytes(),
                         self.original[diagnostic.ANDROID_SOURCES[1]])

    @unittest.skipUnless(shutil.which('flutter'), 'Flutter SDK not available')
    def test_real_flutter_create_from_clean_checkout_layout(self):
        destination = self.root / 'copy'
        def real_create(args, **kwargs):
            return subprocess.run(args, check=True, capture_output=True, text=True, **kwargs)
        with mock.patch.object(diagnostic, 'run', side_effect=real_create):
            diagnostic.prepare_copy(self.source, destination, self.package)
        for name in diagnostic.ANDROID_GENERATED_FILES:
            self.assertTrue((destination / name).is_file(), name)
        self.assertEqual((destination / 'pubspec.lock').read_bytes(), self.original['pubspec.lock'])
        self.assertEqual((destination / 'pubspec.yaml').read_bytes(), self.original['pubspec.yaml'])
        manifest, main, bridge = diagnostic.ANDROID_SOURCES
        self.assertEqual((destination / main).read_bytes(), self.original[main])
        self.assertEqual((destination / manifest).read_text(),
                         self.original[manifest].decode().replace(
                             'android:name=".MainActivity"',
                             'android:name="com.example.just_read_it.MainActivity"'))
        original_bridge = self.original[bridge].decode()
        call = 'val status = current.synthesizeToFile(request.text, Bundle(), request.file, request.id)'
        instrumented = ('File(request.file.absolutePath + ".txt").writeText(request.text, Charsets.UTF_8)\n'
                        '            ' + call)
        self.assertEqual((destination / bridge).read_text(), original_bridge.replace(call, instrumented))
        for name, content in self.original.items():
            self.assertEqual((self.source / name).read_bytes(), content)


class CaptureSafetyTests(unittest.TestCase):
    def test_failed_drive_cleans_only_temporary_package_and_build(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            build = []
            commands = []
            def prepare(_root, destination, _package):
                destination.mkdir()
                (destination / 'pubspec.lock').write_text('resolved')
                build.append(destination.parent)
            def fake_run(args, **_kwargs):
                commands.append(args)
                if args == ['flutter', '--version', '--machine']:
                    return SimpleNamespace(stdout='{}', stderr='')
                if args == ['flutter', 'pub', 'get']:
                    return SimpleNamespace(stdout='', stderr='')
                if args[:3] == ['flutter', 'drive', '-d']:
                    raise subprocess.CalledProcessError(1, args)
                if args[-2:] == ['getprop', 'ro.kernel.qemu']:
                    return SimpleNamespace(stdout='1', stderr='')
                if 'uninstall' in args:
                    return SimpleNamespace(stdout='Success', stderr='')
                raise AssertionError(args)
            output = root / 'retained-output'
            output.mkdir()
            with mock.patch.object(diagnostic, 'package_installed', side_effect=[False, True]), \
                 mock.patch.object(diagnostic, 'prepare_copy', side_effect=prepare), \
                 mock.patch.object(diagnostic, 'run', side_effect=fake_run), \
                 mock.patch.object(diagnostic.secrets, 'token_hex', return_value='abcdef123456'), \
                 mock.patch('builtins.print'):
                with self.assertRaises(subprocess.CalledProcessError):
                    diagnostic.capture(['adb', '-s', 'emulator-test'], output, FakeDecoder)
            self.assertTrue(output.exists())
            self.assertEqual((output / 'resolved-pubspec.lock').read_text(), 'resolved')
            self.assertEqual((output / 'flutter-version.json').read_text(), '{}')
            self.assertEqual(len(build), 1)
            self.assertFalse(build[0].exists())
            self.assertEqual(commands[-1], ['adb', '-s', 'emulator-test', 'uninstall',
                            'com.example.just_read_it.acousticdiagabcdef123456'])

    def test_interrupt_cleans_temporary_package_and_build(self):
        with tempfile.TemporaryDirectory() as temp:
            output = Path(temp) / 'out'
            output.mkdir()
            builds = []
            commands = []
            def prepare(_root, destination, _package):
                destination.mkdir()
                (destination / 'pubspec.lock').write_text('resolved')
                builds.append(destination.parent)
            def fake_run(args, **_kwargs):
                commands.append(args)
                if args[-2:] == ['getprop', 'ro.kernel.qemu']:
                    return SimpleNamespace(stdout='1', stderr='')
                if args == ['flutter', '--version', '--machine']:
                    return SimpleNamespace(stdout='{}', stderr='')
                if args == ['flutter', 'pub', 'get']:
                    return SimpleNamespace(stdout='', stderr='')
                if args[:2] == ['flutter', 'drive']:
                    raise KeyboardInterrupt
                if 'uninstall' in args:
                    return SimpleNamespace(stdout='Success', stderr='')
                raise AssertionError(args)
            with mock.patch.object(diagnostic, 'package_installed', side_effect=[False, True]), \
                 mock.patch.object(diagnostic, 'prepare_copy', side_effect=prepare), \
                 mock.patch.object(diagnostic, 'run', side_effect=fake_run), \
                 mock.patch('builtins.print'):
                with self.assertRaises(KeyboardInterrupt):
                    diagnostic.capture(['adb', '-s', 'emulator-test'], output, FakeDecoder)
            self.assertFalse(builds[0].exists())
            self.assertIn('uninstall', commands[-1])
            self.assertTrue(output.exists())

    def test_lockfile_enforcement_failure_does_not_install_or_uninstall(self):
        with tempfile.TemporaryDirectory() as temp:
            output = Path(temp) / 'out'
            output.mkdir()
            commands = []
            def prepare(_root, destination, _package):
                destination.mkdir()
            def fake_run(args, **_kwargs):
                commands.append(args)
                if args[-2:] == ['getprop', 'ro.kernel.qemu']:
                    return SimpleNamespace(stdout='1', stderr='')
                if args == ['flutter', '--version', '--machine']:
                    return SimpleNamespace(stdout='{}', stderr='')
                if args == ['flutter', 'pub', 'get', '--enforce-lockfile']:
                    raise subprocess.CalledProcessError(1, args)
                raise AssertionError(args)
            with mock.patch.object(diagnostic, 'package_installed', return_value=False), \
                 mock.patch.object(diagnostic, 'prepare_copy', side_effect=prepare), \
                 mock.patch.object(diagnostic, 'run', side_effect=fake_run), \
                 mock.patch('builtins.print'):
                with self.assertRaises(subprocess.CalledProcessError):
                    diagnostic.capture(['adb', '-s', 'emulator-test'], output, FakeDecoder,
                                       enforce_lockfile=True)
            self.assertTrue(output.exists())
            self.assertFalse(any('uninstall' in command for command in commands))
            self.assertFalse(any(command[:2] == ['flutter', 'drive'] for command in commands))

    def test_preexisting_package_is_not_uninstalled(self):
        with tempfile.TemporaryDirectory() as temp:
            output = Path(temp) / 'out'
            output.mkdir()
            with mock.patch.object(diagnostic, 'run', return_value=SimpleNamespace(stdout='1')), \
                 mock.patch.object(diagnostic, 'package_installed', return_value=True), \
                 mock.patch.object(diagnostic.secrets, 'token_hex', return_value='abcdef123456'):
                with self.assertRaisesRegex(RuntimeError, 'already installed'):
                    diagnostic.capture(['adb', '-s', 'emulator-test'], output, FakeDecoder)
                self.assertFalse((output / 'source').exists())


if __name__ == '__main__':
    unittest.main()
