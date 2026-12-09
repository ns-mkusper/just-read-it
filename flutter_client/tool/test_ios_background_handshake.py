import json
import os
import signal
from pathlib import Path
import subprocess
import tempfile
import time
import unittest


SCRIPT = Path(__file__).with_name('ios_screenshots.sh').resolve()
TOKEN = 'a' * 32


def native_proof():
    def sample(event, seq, seconds, position, playing=True):
        ticks = seconds * 1_000_000_000
        return dict(event=event, sequence=seq, positionUs=position, index=1,
                    beforeTicks=ticks + 10, afterTicks=ticks + 20,
                    callbackTicks=ticks if event in ('background', 'foreground', 'active') else None,
                    timebaseNumer=1, timebaseDenom=1,
                    rate=1.0 if playing else 0.0,
                    timeControlStatus=2 if playing else 0)
    return dict(
        arm=sample('arm', 0, 1, 1_000_000),
        lifecycle=[sample('background', 1, 2, 2_000_000),
                   sample('foreground', 2, 11, 11_000_000),
                   sample('active', 3, 12, 12_000_000)],
        paused=sample('snapshot', 4, 13, 13_000_000, False),
        stillPaused=sample('snapshot', 5, 16, 13_000_000, False),
        resumed=sample('snapshot', 6, 17, 13_000_000),
        resumedProgress=sample('snapshot', 7, 18, 14_000_000),
    )


class IosBackgroundHandshakeTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        (self.root / 'build/screenshots').mkdir(parents=True)
        (self.root / 'build/screenshots/flutter-run.log').touch()
        (self.root / 'sandbox/Documents').mkdir(parents=True)
        self.env = dict(os.environ, SANDBOX=str(self.root / 'sandbox'),
                        TRACE=str(self.root / 'trace'), DEVICE_ID='test',
                        NATIVE_PROOF=json.dumps(native_proof()))

    def run_bash(self, body, **env):
        command = f'source "$1"\nset +x\n{body}'
        return subprocess.run(['bash', '-c', command, 'test', str(SCRIPT)],
                              cwd=self.root, env=dict(self.env, **env),
                              text=True, capture_output=True, timeout=12)

    def test_exits_promptly_when_driver_exits(self):
        start = time.monotonic()
        result = self.run_bash(f'''
          xcrun() {{ return 1; }}
          (exit 7) & pid=$!
          wait_for_ios_background_ready "$pid" {TOKEN} 60
        ''')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('exited before iOS background readiness', result.stderr)
        self.assertLess(time.monotonic() - start, 5)

    def test_rejects_stale_or_wrong_ready_file(self):
        docs = self.root / 'sandbox/Documents'
        (docs / f'jri-background-{TOKEN}.ready').write_text('wrong')
        result = self.run_bash(f'''
          xcrun() {{ printf '%s\\n' "$SANDBOX"; }}
          sleep 10 & pid=$!
          if wait_for_ios_background_ready "$pid" {TOKEN} 1; then result=0; else result=1; fi
          kill "$pid"; wait "$pid" || true
          exit "$result"
        ''')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Timed out waiting', result.stderr)

    def test_matching_ready_file_finds_container(self):
        (self.root / f'sandbox/Documents/jri-background-{TOKEN}.ready').write_text(TOKEN)
        result = self.run_bash(f'''
          xcrun() {{ printf '%s\\n' "$SANDBOX"; }}
          sleep 10 & pid=$!
          wait_for_ios_background_ready "$pid" {TOKEN} 2
          test "$IOS_BACKGROUND_CONTAINER" = "$SANDBOX"
          kill "$pid"; wait "$pid" || true
        ''')
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_response_requires_matching_lifecycle_progress_and_pause_proof(self):
        proof = {'token': TOKEN, 'startMs': 1000, 'afterBackgroundMs': 6000,
                 'backgroundPositionMs': 3000, 'foregroundPositionMs': 5001,
                 'pausedMs': 6000, 'stillPausedMs': 7000, 'resumedMs': 7000,
                 'resumedProgressMs': 7201,
                 'lifecyclePausedAndResumed': True, 'pauseAndResumeValidated': True,
                 'nativeProof': native_proof()}
        response = {'validatedPlaybackSource': True,
                    'playbackWavName': 'long_markdown_playback_sample_from_emulator.wav',
                    'longMarkdownFullTextLength': 500, 'longMarkdownPlaybackStartMs': 100,
                    'longMarkdownInitialPlayback': {'generation': 2, 'index': 0, 'positionUs': 10,
                                                    'observation': 'first-native-playing-observation'},
                    'longMarkdownPlaybackProof': {'generation': 2, 'index': 1},
                    'iosBackgroundValidation': proof}
        path = self.root / 'build/screenshots/integration_response_data.json'
        path.write_text(json.dumps(response))
        self.assertEqual(self.run_bash(f'validate_long_response {TOKEN}').returncode, 0)
        for key, value in [('token', 'b' * 32), ('lifecyclePausedAndResumed', False),
                           ('pauseAndResumeValidated', False), ('afterBackgroundMs', 3000),
                           ('backgroundPositionMs', 3001), ('foregroundPositionMs', 5000),
                           ('resumedProgressMs', 7200), ('stillPausedMs', 7001)]:
            changed = dict(response, iosBackgroundValidation=dict(proof, **{key: value}))
            path.write_text(json.dumps(changed))
            result = self.run_bash(f'validate_long_response {TOKEN}')
            self.assertNotEqual(result.returncode, 0, key)
        for case in ('missing', 'item', 'sequence', 'clock', 'background',
                     'late_foreground', 'foreground_allowance', 'paused_state', 'paused_drift', 'resume', 'callback', 'short_interval', 'selected_item', 'generation'):
            changed = json.loads(json.dumps(response))
            native = changed['iosBackgroundValidation']['nativeProof']
            if case == 'missing':
                del changed['iosBackgroundValidation']['nativeProof']
            elif case == 'item':
                native['lifecycle'][1]['index'] = 0
            elif case == 'sequence':
                native['paused']['sequence'] = 3
            elif case == 'clock':
                native['resumed']['timebaseDenom'] = 2
            elif case == 'background':
                native['lifecycle'][1]['positionUs'] = 4_000_000
            elif case == 'late_foreground':
                native['lifecycle'][1]['beforeTicks'] += 300_000_000
                native['lifecycle'][1]['afterTicks'] += 300_000_000
            elif case == 'foreground_allowance':
                native['lifecycle'][1]['positionUs'] = 4_100_000
                native['lifecycle'][1]['beforeTicks'] += 100_000_000
                native['lifecycle'][1]['afterTicks'] += 100_000_000
            elif case == 'paused_state':
                native['paused']['timeControlStatus'] = 2
            elif case == 'paused_drift':
                native['stillPaused']['positionUs'] += 100_001
            elif case == 'resume':
                native['resumedProgress']['positionUs'] = native['resumed']['positionUs'] + 200_000
            elif case == 'short_interval':
                native['lifecycle'][1]['callbackTicks'] = 10_000_000_000
            elif case == 'selected_item':
                changed['longMarkdownPlaybackProof']['index'] = 2
            elif case == 'generation':
                changed['longMarkdownPlaybackProof']['generation'] = 3
            elif case == 'callback':
                native['lifecycle'][0]['callbackTicks'] = None
            path.write_text(json.dumps(changed))
            self.assertNotEqual(self.run_bash(f'validate_long_response {TOKEN}').returncode, 0, case)
        path.write_text('{}')
        self.assertNotEqual(self.run_bash('validate_short_response').returncode, 0)
        path.write_text('{"validatedPlaybackSource":true}')
        self.assertEqual(self.run_bash('validate_short_response').returncode, 0)

    def test_host_backgrounds_then_foregrounds_before_acknowledgement(self):
        body = r'''
          sleep() { echo "sleep:$1" >> "$TRACE"; command sleep 0.15; }
          xcrun() {
            case "$2" in
              get_app_container) printf '%s\n' "$SANDBOX" ;;
              launch) echo "launch:$4" >> "$TRACE";
                if [ "$4" = com.apple.springboard ]; then
                  if [ "${FAIL_BACKGROUND:-}" = 1 ]; then return 1; fi
                  test "$(<"$SANDBOX/Documents/jri-background-$token.background-request")" = "$token" || return 1
                  test "$(<"$SANDBOX/Documents/jri-background-$token.background-armed")" = "$token" || return 1
                  printf '%s' "$token" > "$SANDBOX/Documents/jri-background-$token.background-observed"
                  echo background-observed >> "$TRACE"
                fi ;;
              io) echo screenshot >> "$TRACE" ;;
              terminate) : ;;
            esac
          }
          run_flutter_drive_logged() {
            for arg in "$@"; do
              case "$arg" in --dart-define=JRI_IOS_BACKGROUND_TOKEN=*) token=${arg#*JRI_IOS_BACKGROUND_TOKEN=} ;; esac
            done
            python3 - "$token" <<'PY'
import json, os, pathlib, sys, time
token = sys.argv[1]
docs = pathlib.Path(os.environ['SANDBOX']) / 'Documents'
trace = pathlib.Path(os.environ['TRACE'])
(docs / f'jri-background-{token}.ready').write_text(token)
with trace.open('a') as f: f.write('ready\n')
deadline = time.monotonic() + 5
request = docs / f'jri-background-{token}.background-request'
while time.monotonic() < deadline:
    if request.exists() and request.read_text() == token:
        break
    time.sleep(.02)
else: sys.exit(1)
if os.environ.get('NO_ARM') == '1': sys.exit(1)
(docs / f'jri-background-{token}.background-armed').write_text(token)
with trace.open('a') as f: f.write('background-armed\n')
observed = docs / f'jri-background-{token}.background-observed'
while not observed.exists() and time.monotonic() < deadline: time.sleep(.02)
if not observed.exists() or observed.read_text() != token: sys.exit(1)
if os.environ.get('EXIT_AFTER_READY') == '1':
    time.sleep(.12)
    sys.exit(1)
ack = docs / f'jri-background-{token}.resumed'
while not ack.exists() and time.monotonic() < deadline: time.sleep(.02)
if not ack.exists() or ack.read_text() != token: sys.exit(1)
foreground = docs / f'jri-background-{token}.foreground-request'
if not foreground.exists() or foreground.read_text() != token: sys.exit(1)
with trace.open('a') as f: f.write('ack\n')
proof = dict(token=token, startMs=1000, afterBackgroundMs=4000,
             backgroundPositionMs=1000, foregroundPositionMs=4000, pausedMs=4000,
             stillPausedMs=4000, resumedMs=4000, resumedProgressMs=4201,
             lifecyclePausedAndResumed=True,
             pauseAndResumeValidated=True, nativeProof=json.loads(os.environ['NATIVE_PROOF']))
response = dict(validatedPlaybackSource=True, playbackWavName='long_markdown_playback_sample_from_emulator.wav',
                longMarkdownFullTextLength=500, longMarkdownPlaybackStartMs=100,
                longMarkdownInitialPlayback=dict(generation=2, index=0, positionUs=10,
                    observation='first-native-playing-observation'),
                longMarkdownPlaybackProof=dict(generation=2, index=1),
                iosBackgroundValidation=proof)
pathlib.Path('build/screenshots/integration_response_data.json').write_text(json.dumps(response))
PY
          }
          run_long_markdown_drive_with_background_controls
        '''
        result = self.run_bash(body)
        self.assertEqual(result.returncode, 0, result.stderr)
        trace = (self.root / 'trace').read_text().splitlines()
        background = trace.index('launch:com.apple.springboard')
        observed = trace.index('background-observed')
        foreground = trace.index('launch:com.example.justReadIt')
        self.assertLess(background, observed)
        self.assertEqual(trace[observed + 1:foreground].count('sleep:1'), 8)
        self.assertIn('screenshot', trace[observed + 1:foreground])
        self.assertLess(trace.index('ready'), trace.index('background-armed'))
        self.assertLess(trace.index('background-armed'), background)
        self.assertLess(foreground, trace.index('ack'))
        (self.root / 'trace').unlink()
        result = self.run_bash(body, NO_ARM='1')
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn('launch:com.apple.springboard', (self.root / 'trace').read_text().splitlines())
        (self.root / 'trace').unlink()
        result = self.run_bash(body, FAIL_BACKGROUND='1')
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn('ack', (self.root / 'trace').read_text().splitlines())
        (self.root / 'trace').unlink()
        result = self.run_bash(body, EXIT_AFTER_READY='1')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('exited while app was backgrounded', result.stderr)
        self.assertNotIn('ack', (self.root / 'trace').read_text().splitlines())

    def test_background_arming_requires_same_token(self):
        path = self.root / f'sandbox/Documents/jri-background-{TOKEN}.background-armed'
        path.write_text('wrong')
        result = self.run_bash(f'''
          IOS_BACKGROUND_CONTAINER="$SANDBOX"
          sleep 10 & pid=$!
          if wait_for_ios_background_armed "$pid" {TOKEN} 1; then result=0; else result=1; fi
          kill "$pid"; wait "$pid" || true
          exit "$result"
        ''')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Timed out waiting for app background arming', result.stderr)
        path.write_text(TOKEN)
        result = self.run_bash(f'''
          IOS_BACKGROUND_CONTAINER="$SANDBOX"
          sleep 10 & pid=$!
          wait_for_ios_background_armed "$pid" {TOKEN} 2
          kill "$pid"; wait "$pid" || true
        ''')
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_background_observation_requires_same_token(self):
        docs = self.root / 'sandbox/Documents'
        (docs / f'jri-background-{TOKEN}.background-observed').write_text('stale')
        result = self.run_bash(f'''
          IOS_BACKGROUND_CONTAINER="$SANDBOX"
          sleep 10 & pid=$!
          if wait_for_ios_background_observed "$pid" {TOKEN} 1; then result=0; else result=1; fi
          kill "$pid"; wait "$pid" || true
          exit "$result"
        ''')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Timed out waiting for armed background', result.stderr)

    def test_foreground_driver_watchdog_is_bounded(self):
        started = time.monotonic()
        result = self.run_bash(r'''
          sleep 10 & pid=$!
          if wait_for_drive_exit "$pid" 1; then result=0; else result=1; fi
          kill "$pid"; wait "$pid" || true
          exit "$result"
        ''')
        self.assertNotEqual(result.returncode, 0)
        self.assertLess(time.monotonic() - started, 5)
        self.assertIn('Timed out waiting for foreground validation', result.stderr)

    def test_full_stdout_pipe_does_not_block_timeout(self):
        body = r'''source "$1"; set +x
          run_flutter_drive_logged 2 append python3 -c 'import os,sys,time; open("drive.pid","w").write(str(os.getpid())); sys.stdout.buffer.write(b"x"*4000000); sys.stdout.flush(); time.sleep(60)'
        '''
        proc = subprocess.Popen(['bash', '-c', body, 'test', str(SCRIPT)],
                                cwd=self.root, env=self.env, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, start_new_session=True)
        try:
            self.assertEqual(proc.wait(timeout=8), 124)
            proc.communicate(timeout=2)
            log = (self.root / 'build/screenshots/flutter-run.log').read_bytes()
            self.assertEqual(log.count(b'x'), 4000000)
            self.assertIn(b'JRI_CONSOLE_BACKPRESSURE', log)
        finally:
            if proc.poll() is None:
                pid = self.root / 'drive.pid'
                if pid.exists():
                    try:
                        os.killpg(int(pid.read_text()), signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                os.killpg(proc.pid, signal.SIGKILL)
                proc.communicate()

    def test_supervisor_crash_never_claims_group_cleanup(self):
        result = self.run_bash(r'''
          run_flutter_drive_logged 20 append python3 -c 'import os,signal; os.kill(os.getppid(),signal.SIGKILL); os._exit(0)'
        ''')
        self.assertEqual(result.returncode, 125, result.stderr)
        self.assertIn('did not prove process group cleanup', result.stderr)

    def test_unterminated_output_does_not_block_drive_timeout(self):
        started = time.monotonic()
        result = self.run_bash(r'''
          run_flutter_drive_logged 1 append python3 -c 'import sys,time; sys.stdout.write("partial"); sys.stdout.flush(); time.sleep(60)'
        ''')
        self.assertEqual(result.returncode, 124, result.stderr)
        self.assertLess(time.monotonic() - started, 8)
        self.assertIn('partial', result.stdout)
        self.assertIn('partial', (self.root / 'build/screenshots/flutter-run.log').read_text())

    def test_termination_waits_for_sigterm_resistant_group(self):
        started = time.monotonic()
        result = self.run_bash(r'''
          run_flutter_drive_logged 60 append python3 -c 'import os,signal,time; signal.signal(signal.SIGTERM,signal.SIG_IGN); open("drive.pid", "w").write(str(os.getpid())); time.sleep(60)' &
          wrapper=$!
          for _ in {1..100}; do [ -s drive.pid ] && break; sleep 0.03; done
          test -s drive.pid
          drive=$(<drive.pid)
          terminate_background_drive "$wrapper"
          if kill -0 "$drive" 2>/dev/null; then echo 'drive still alive' >&2; exit 1; fi
        ''')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertGreaterEqual(time.monotonic() - started, 2.5)

    def test_terminating_wrapper_stops_drive_process(self):
        result = self.run_bash(r'''
          run_flutter_drive_logged 60 append python3 -c 'import os,time; open("drive.pid", "w").write(str(os.getpid())); time.sleep(60)' &
          wrapper=$!
          for _ in {1..100}; do [ -s drive.pid ] && break; sleep 0.03; done
          test -s drive.pid
          drive=$(<drive.pid)
          terminate_background_drive "$wrapper"
          for _ in {1..100}; do if ! kill -0 "$drive" 2>/dev/null; then exit 0; fi; sleep 0.03; done
          echo 'drive survived termination' >&2
          exit 1
        ''')
        self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == '__main__':
    unittest.main()
