import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


SCRIPT = Path(__file__).with_name('android_screenshots.sh')
START = '# The dedicated driver retains the full trace on both success and failure.'
END = '\nflutter drive \\\n  --driver=test_driver/integration_test.dart \\\n  --target=integration_test/stop_reset_test.dart'
MARKER = 'JRI_MARKDOWN_FLITE_TIMING_VALIDATED'


class LongFlowCiTest(unittest.TestCase):
    def test_media_state_must_belong_to_our_session(self):
        script = SCRIPT.read_text()
        section = script.split('assert_android_playback_state() {', 1)[1]
        section = section.split('\n}\n', 1)[0]
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'sessions.txt'
            harness = ('assert_android_playback_state() {' + section +
                       '\n}\nassert_android_playback_state "$1" 3\n')
            def check(own_state, other_state):
                path.write_text(
                    '    Own session:\n'
                    '      package=com.example.just_read_it\n'
                    f'      state=PlaybackState {{state={own_state}, position=0}}\n'
                    '    Other session:\n'
                    '      package=com.example.other\n'
                    f'      state=PlaybackState {{state={other_state}, position=0}}\n')
                return subprocess.run(['bash', '-c', harness, 'bash', str(path)],
                                      capture_output=True, text=True).returncode
            self.assertEqual(check(3, 2), 0)
            self.assertEqual(check('PLAYING(3)', 'PAUSED(2)'), 0)
            self.assertNotEqual(check('PAUSED(2)', 'PLAYING(3)'), 0)
            self.assertNotEqual(check(2, 3), 0)
            self.assertNotEqual(check(30, 3), 0)

    def test_host_waits_for_background_proof_before_foregrounding(self):
        script = SCRIPT.read_text()
        section = script.split('run_long_markdown_drive_with_background_controls() {', 1)[1]
        section = section.split('\n}\n', 1)[0]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / 'build/screenshots').mkdir(parents=True)
            harness = '''set -euo pipefail
flutter() { return 0; }
wait_for_log() { echo "wait:$1" >> trace; }
timeout() { echo "command:$*" >> trace; }
sleep() { return 0; }
capture_android_media_sessions() { echo "capture:$1" >> trace; }
assert_android_playback_state() { return 0; }
run_long_markdown_drive_with_background_controls() {''' + section + '''
}
run_long_markdown_drive_with_background_controls
'''
            result = subprocess.run(['bash', '-c', harness], cwd=root,
                                    capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            trace = (root / 'trace').read_text().splitlines()
            proof = trace.index('wait:JRI_ANDROID_BACKGROUND_PROOF_VALIDATED')
            first = trace.index('capture:build/screenshots/background-android-playing.txt')
            second = trace.index('capture:build/screenshots/background-android-playing-after.txt')
            foreground = next(i for i, line in enumerate(trace) if ' monkey ' in line)
            self.assertLess(first, proof)
            self.assertLess(proof, second)
            self.assertLess(second, foreground)

    def test_failed_drive_cannot_reuse_earlier_success_markers(self):
        script = SCRIPT.read_text()
        section = script.split('run_long_markdown_drive_with_background_controls() {', 1)[1]
        section = section.split('\n}\n', 1)[0]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / 'build/screenshots').mkdir(parents=True)
            (root / 'build/screenshots/flutter-run.log').write_text(
                'All tests passed.\nJRI_LONG_DOC_FULL_TEXT_PLAYBACK_VALIDATED\n')
            harness = '''set -euo pipefail
flutter() { return 7; }
wait_for_log() { return 0; }
timeout() { return 0; }
sleep() { return 0; }
capture_android_media_sessions() { return 0; }
assert_android_playback_state() { return 0; }
run_long_markdown_drive_with_background_controls() {''' + section + '''
}
run_long_markdown_drive_with_background_controls
'''
            result = subprocess.run(['bash', '-c', harness], cwd=root,
                                    capture_output=True, text=True)
            self.assertEqual(result.returncode, 7)
            self.assertIn('Long Markdown flutter drive failed', result.stderr)


class MarkdownCiTest(unittest.TestCase):
    def run_case(self, scenario):
        script = SCRIPT.read_text()
        section = script.split(START, 1)[1].split(END, 1)[0]
        helper = 'drive_with_retry() {' + script.split(
            'drive_with_retry() {', 1)[1].split('\n}\n', 1)[0] + '\n}\n'
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / 'build/screenshots').mkdir(parents=True)
            (root / 'build/markdown_flite_timing').mkdir(parents=True)
            (root / 'build/screenshots/flutter-run.log').write_text('')
            binary = root / 'bin'
            binary.mkdir()
            flutter = binary / 'flutter'
            flutter.write_text('''#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
scenario = os.environ['SCENARIO']
if scenario == 'flaky-once':
    marker = Path('first-attempt-done')
    if not marker.exists():
        marker.write_text('1')
        print('flaky first attempt')
        sys.exit(1)
phase = {'trace': {'enabled': True, 'dropped': 0, 'attributionErrors': []},
         'analysis': {'errors': [], 'offsetsMs': [1.0, 2.0, 3.0, 4.0],
                      'unavailable': 0, 'blackouts': 0, 'reappearances': 0}}
phases = {name: json.loads(json.dumps(phase)) for name in ('1.0x', '1.5x', '2.0x')}
if scenario == 'missing-phase': del phases['2.0x']
if scenario == 'dropped': phases['1.5x']['trace']['dropped'] = 1
if scenario == 'late': phases['1.0x']['analysis']['offsetsMs'][0] = 50.001
if scenario == 'median': phases['1.0x']['analysis']['offsetsMs'] = [20.0] * 4
if scenario == 'attribution': phases['1.0x']['trace']['attributionErrors'] = ['ambiguous']
if scenario == 'missing-attribution': del phases['1.0x']['trace']['attributionErrors']
if scenario != 'stale':
    Path('build/markdown_flite_timing/trace.json').write_text(
        json.dumps({'markdownFliteTiming': {'phases': phases}}))
if scenario != 'no-confirmation': print('All tests passed.')
sys.exit(1 if scenario == 'driver-failure' else 0)
''')
            flutter.chmod(0o755)
            env = dict(os.environ, PATH=f'{binary}:{os.environ["PATH"]}',
                       SCENARIO=scenario)
            result = subprocess.run(['bash', '-c', 'set -euo pipefail\n' + helper + section],
                                    cwd=root, env=env, capture_output=True,
                                    text=True)
            log = (root / 'build/screenshots/flutter-run.log').read_text()
            saved = (root / 'build/screenshots/markdown-flite-timing-trace.json.txt').exists()
            record = root / 'build/screenshots/timing-attempts.txt'
            self.attempts = record.read_text() if record.exists() else ''
            return result.returncode, log, saved, result.stderr

    def test_success_requires_driver_and_valid_fresh_trace(self):
        status, log, saved, _ = self.run_case('success')
        self.assertEqual(status, 0)
        self.assertIn(MARKER, log)
        self.assertTrue(saved)

    def test_one_driver_failure_is_retried_and_recorded(self):
        status, log, saved, _ = self.run_case('flaky-once')
        self.assertEqual(status, 0)
        self.assertIn(MARKER, log)
        self.assertTrue(saved)
        self.assertEqual(self.attempts.count('status=1'), 1)
        self.assertEqual(self.attempts.count('status=0'), 1)

    def test_failure_never_emits_success_marker(self):
        for scenario in ('driver-failure', 'stale', 'no-confirmation',
                         'missing-phase', 'dropped', 'late', 'median',
                         'attribution', 'missing-attribution'):
            with self.subTest(scenario=scenario):
                status, log, saved, _ = self.run_case(scenario)
                self.assertNotEqual(status, 0)
                self.assertNotIn(MARKER, log)
                self.assertEqual(saved, scenario != 'stale')


if __name__ == '__main__':
    unittest.main()
