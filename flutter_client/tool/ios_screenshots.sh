#!/usr/bin/env bash
set -euxo pipefail

collect_simulator_diagnostics() {
  local reason="$1"
  if [ -z "${DEVICE_ID:-}" ]; then
    return 0
  fi
  echo "Collecting iOS simulator diagnostics after: $reason" >&2
  xcrun simctl io "$DEVICE_ID" screenshot "build/screenshots/ios-diagnostic-${reason}.png" >/dev/null 2>&1 || true
  xcrun simctl spawn "$DEVICE_ID" log show \
    --last 10m \
    --style compact \
    --predicate 'process == "Runner" OR eventMessage CONTAINS "justReadIt" OR eventMessage CONTAINS "Flutter"' \
    > "build/screenshots/ios-simulator-${reason}.log" 2>&1 || true
}

resolve_simulator() {
  python3 - <<'PY'
import json
import subprocess
import sys

preferred = [
    'iPhone 16',
    'iPhone 15',
    'iPhone 14',
    'iPhone 13',
]
raw = subprocess.check_output(['xcrun', 'simctl', 'list', 'devices', 'available', '-j'], text=True)
devices = json.loads(raw).get('devices', {})
flat = []
for runtime, entries in devices.items():
    if 'iOS' not in runtime:
        continue
    for device in entries:
        if not device.get('isAvailable', True):
            continue
        flat.append(device)
for device in flat:
    if device.get('state') == 'Booted':
        print(device['udid'])
        sys.exit(0)
for name in preferred:
    for device in flat:
        if device.get('name') == name:
            print(device['udid'])
            sys.exit(0)
for device in flat:
    if device.get('name', '').startswith('iPhone'):
        print(device['udid'])
        sys.exit(0)
raise SystemExit('No available iPhone simulator found')
PY
}

wait_for_ios_background_ready() {
  local drive_pid="$1" token="$2" timeout_seconds="$3"
  local deadline=$((SECONDS + timeout_seconds)) container ready
  while (( SECONDS < deadline )); do
    if ! kill -0 "$drive_pid" 2>/dev/null; then
      echo "Flutter drive exited before iOS background readiness" >&2
      return 1
    fi
    container=$(xcrun simctl get_app_container "$DEVICE_ID" com.example.justReadIt data 2>/dev/null) || container=''
    ready="$container/Documents/jri-background-$token.ready"
    if [ -n "$container" ] && [ -f "$ready" ] && [ "$(< "$ready")" = "$token" ]; then
      IOS_BACKGROUND_CONTAINER="$container"
      return 0
    fi
    sleep 1
  done
  echo "Timed out waiting for iOS background readiness" >&2
  tail -200 build/screenshots/flutter-run.log >&2 || true
  return 1
}

run_flutter_drive_logged() {
  local timeout_seconds="$1"
  local log_mode="$2"
  shift 2
  local status_file status=0
  status_file=$(mktemp "${TMPDIR:-/tmp}/jri-drive-status.XXXXXX") || return 125
  if JRI_DRIVE_STATUS_PATH="$status_file" python3 - "$timeout_seconds" "$log_mode" build/screenshots/flutter-run.log "$@" <<'PY'
import os
import queue
import selectors
import signal
import subprocess
import sys
import threading
import time

timeout_seconds = int(sys.argv[1])
log_mode = sys.argv[2]
log_path = sys.argv[3]
cmd = sys.argv[4:]
deadline = time.monotonic() + timeout_seconds
selector = selectors.DefaultSelector()
requested_stop = False

def request_stop(_signum, _frame):
    global requested_stop
    requested_stop = True

signal.signal(signal.SIGTERM, request_stop)

with open(log_path, 'wb' if log_mode == 'write' else 'ab', buffering=0) as log:
    output = queue.Queue(maxsize=32)
    console_truncated = False

    def console_writer():
        while True:
            chunk = output.get()
            if chunk is None:
                return
            try:
                view = memoryview(chunk)
                while view:
                    view = view[os.write(sys.stdout.fileno(), view):]
            except OSError:
                return

    writer = threading.Thread(target=console_writer, daemon=True)
    writer.start()

    # `flutter drive` can lose the app launch and then sit silent until the
    # outer timeout (25 minutes). A healthy run connects about a minute after
    # the Xcode build, so give up if no connection arrives within 5 minutes
    # and let the caller's retry start right away.
    launch_grace_seconds = int(os.environ.get('JRI_DRIVE_LAUNCH_GRACE_SECONDS', '300'))
    build_done_at = None
    connected = False
    launch_failed = False
    recent_output = b''

    def forward(chunk):
        global console_truncated, build_done_at, connected, launch_failed, recent_output
        recent_output = (recent_output + chunk)[-4096:]
        if build_done_at is None and b'Xcode build done' in recent_output:
            build_done_at = time.monotonic()
        if not connected and (b'VMServiceFlutterDriver: Connecting' in recent_output
                              or b'Application failed to start' in recent_output):
            connected = b'VMServiceFlutterDriver: Connecting' in recent_output
            if not connected:
                launch_failed = True
        log.write(chunk)
        try:
            output.put_nowait(chunk)
        except queue.Full:
            if not console_truncated:
                log.write(b'\nJRI_CONSOLE_BACKPRESSURE: full output retained in flutter-run.log\n')
                console_truncated = True

    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                            start_new_session=True)
    fd = proc.stdout.fileno()
    os.set_blocking(fd, False)
    selector.register(fd, selectors.EVENT_READ)
    stopping_at = None
    killed_at = None
    result = None

    def group_exists():
        try:
            os.killpg(proc.pid, 0)
            return True
        except ProcessLookupError:
            return False
        except PermissionError:
            # macOS reports EPERM once only unsignalable (exited) members
            # remain, so nothing in the group can still run.
            return False

    def signal_group(sig):
        try:
            os.killpg(proc.pid, sig)
        except (ProcessLookupError, PermissionError):
            pass

    while True:
        now = time.monotonic()
        proc.poll()  # Reap the leader so an empty group can disappear.
        if (build_done_at is not None and not connected
                and now - build_done_at >= launch_grace_seconds):
            launch_failed = True
        if stopping_at is None and launch_failed and not requested_stop and now < deadline:
            result = 124
            forward(b'JRI_FLUTTER_DRIVE_LAUNCH_FAILED: stopping early\n')
            signal_group(signal.SIGTERM)
            stopping_at = now
        elif stopping_at is None and (requested_stop or now >= deadline):
            result = 143 if requested_stop else 124
            if not requested_stop:
                message = f'JRI_FLUTTER_DRIVE_TIMEOUT_AFTER_SECONDS={timeout_seconds}\n'.encode()
                forward(message)
            signal_group(signal.SIGTERM)
            stopping_at = now
        elif stopping_at is None and proc.returncode is not None:
            result = proc.returncode
            if group_exists():
                signal_group(signal.SIGTERM)
                stopping_at = now
            else:
                break
        if stopping_at is not None:
            if not group_exists():
                break
            if killed_at is None and now - stopping_at >= 3:
                signal_group(signal.SIGKILL)
                killed_at = now
            if killed_at is not None and now - killed_at >= 5:
                forward(b'Unable to prove Flutter drive process group terminated\n')
                result = 125
                break
        for key, _ in selector.select(timeout=0.2):
            try:
                chunk = os.read(key.fd, 65536)
            except BlockingIOError:
                continue
            if not chunk:
                selector.unregister(key.fd)
            else:
                forward(chunk)
    # Drain only bytes already available; inherited open pipes must not block exit.
    while True:
        try:
            chunk = os.read(fd, 65536)
        except BlockingIOError:
            break
        if not chunk:
            break
        forward(chunk)
    try:
        output.put_nowait(None)
    except queue.Full:
        pass
    writer.join(timeout=0.2)
    if not group_exists():
        with open(os.environ['JRI_DRIVE_STATUS_PATH'], 'w') as status_file:
            status_file.write('clean')
    sys.exit(result)
PY
  then
    status=0
  else
    status=$?
  fi
  if [ "$(< "$status_file")" != clean ]; then
    echo "Flutter drive supervisor did not prove process group cleanup" >&2
    rm -f "$status_file"
    return 125
  fi
  rm -f "$status_file"
  return "$status"
}

terminate_background_drive() {
  local drive_pid="$1" status=0
  if kill -0 "$drive_pid" >/dev/null 2>&1; then
    # Leave the wrapper alive to wait for its supervisor, which owns and reaps
    # the entire drive process group before it exits.
    pkill -TERM -P "$drive_pid" >/dev/null 2>&1 || true
  fi
  local deadline=$((SECONDS + 15))
  while kill -0 "$drive_pid" >/dev/null 2>&1; do
    if (( SECONDS >= deadline )); then
      echo "Cannot prove Flutter drive supervisor terminated; refusing retry" >&2
      return 1
    fi
    sleep 0.2
  done
  wait "$drive_pid" || status=$?
  if [ "$status" -eq 125 ]; then
    echo "Flutter drive process group did not terminate; refusing retry" >&2
    return 1
  fi
  return 0
}

write_ios_handshake_signal() {
  local token="$1" signal_name="$2"
  local target="$IOS_BACKGROUND_CONTAINER/Documents/jri-background-$token.$signal_name"
  printf '%s' "$token" > "$target.tmp" && mv "$target.tmp" "$target"
}

wait_for_ios_background_armed() {
  local drive_pid="$1" token="$2" timeout_seconds="$3"
  local deadline=$((SECONDS + timeout_seconds))
  local path="$IOS_BACKGROUND_CONTAINER/Documents/jri-background-$token.background-armed"
  while (( SECONDS < deadline )); do
    if ! kill -0 "$drive_pid" 2>/dev/null; then
      echo "Flutter drive exited before background arming" >&2
      return 1
    fi
    if [ -f "$path" ] && [ "$(< "$path")" = "$token" ]; then
      return 0
    fi
    sleep 1
  done
  echo "Timed out waiting for app background arming" >&2
  return 1
}

wait_for_ios_background_observed() {
  local drive_pid="$1" token="$2" timeout_seconds="$3"
  local deadline=$((SECONDS + timeout_seconds))
  local path="$IOS_BACKGROUND_CONTAINER/Documents/jri-background-$token.background-observed"
  while (( SECONDS < deadline )); do
    if ! kill -0 "$drive_pid" 2>/dev/null; then
      echo "Flutter drive exited before background lifecycle confirmation" >&2
      return 1
    fi
    if [ -f "$path" ] && [ "$(< "$path")" = "$token" ]; then
      return 0
    fi
    sleep 1
  done
  echo "Timed out waiting for armed background lifecycle confirmation" >&2
  return 1
}

wait_for_drive_exit() {
  local drive_pid="$1" timeout_seconds="$2"
  local deadline=$((SECONDS + timeout_seconds))
  while kill -0 "$drive_pid" 2>/dev/null; do
    if (( SECONDS >= deadline )); then
      echo "Timed out waiting for foreground validation and drive exit" >&2
      return 1
    fi
    sleep 1
  done
}

run_long_markdown_drive_with_background_controls() {
  local token
  token=$(python3 -c 'import uuid; print(uuid.uuid4().hex)')
  rm -f build/screenshots/integration_response_data.json
  run_flutter_drive_logged 3600 append \
    flutter drive \
    --driver=test_driver/integration_test.dart \
    --target=integration_test/emulator_long_markdown_flow_test.dart \
    -d "$DEVICE_ID" \
    --dart-define=JRI_EXPORT_TTS_WAV=true \
    --dart-define=JRI_DEFAULT_VOICE_ID=flite-classic \
    --dart-define=JRI_EXPECTED_LONG_DOC_VOICE_LABEL='Motorola Male (Flite)' \
    --dart-define=JRI_ENABLE_IMPORT_PATH_DIALOG=true \
    --dart-define=JRI_VALIDATE_BACKGROUND_MEDIA=true \
    --dart-define=JRI_CI_MAX_QUEUED_AHEAD=1 \
    --dart-define=JRI_BACKGROUND_MEDIA_EXTERNAL_CONTROLS=false \
    --dart-define=JRI_IOS_BACKGROUND_TOKEN="$token" &
  local drive_pid=$!

  if ! wait_for_ios_background_ready "$drive_pid" "$token" 1200; then
    xcrun simctl terminate "$DEVICE_ID" com.example.justReadIt || true
    terminate_background_drive "$drive_pid" || return 125
    return 1
  fi
  if ! write_ios_handshake_signal "$token" background-request ||
     ! wait_for_ios_background_armed "$drive_pid" "$token" 30 ||
     ! xcrun simctl launch "$DEVICE_ID" com.apple.springboard ||
     ! wait_for_ios_background_observed "$drive_pid" "$token" 30; then
    terminate_background_drive "$drive_pid" || return 125
    return 1
  fi
  # The native recorder must stay on one queue item (about 24s of audio)
  # through background, foreground, pause and resume. A simulator screenshot
  # can take several seconds, so take it during the hold instead of after it.
  # Eight 1s sleeps after the background callback still give the required 8s.
  xcrun simctl io "$DEVICE_ID" screenshot build/screenshots/background-ios-home.png &
  local screenshot_pid=$!
  for _ in {1..8}; do
    if ! kill -0 "$drive_pid" 2>/dev/null; then
      echo "Flutter drive exited while app was backgrounded" >&2
      wait "$screenshot_pid" || true
      terminate_background_drive "$drive_pid" || return 125
      return 1
    fi
    sleep 1
  done
  wait "$screenshot_pid" || true
  if ! kill -0 "$drive_pid" 2>/dev/null ||
     ! write_ios_handshake_signal "$token" foreground-request ||
     ! xcrun simctl launch "$DEVICE_ID" com.example.justReadIt; then
    terminate_background_drive "$drive_pid" || return 125
    return 1
  fi
  if ! write_ios_handshake_signal "$token" resumed; then
    terminate_background_drive "$drive_pid" || return 125
    return 1
  fi

  local status=0
  if ! wait_for_drive_exit "$drive_pid" 150; then
    terminate_background_drive "$drive_pid" || return 125
    return 1
  fi
  wait "$drive_pid" || status=$?
  if [ "$status" -ne 0 ]; then
    return "$status"
  fi
  validate_long_response "$token"
}

validate_short_response() {
  python3 - <<'PY'
import json
with open('build/screenshots/integration_response_data.json') as f:
    data = json.load(f)
if data.get('validatedPlaybackSource') is not True:
    raise SystemExit('Short flow did not validate playback source')
PY
}

validate_long_response() {
  python3 - "$1" <<'PY'
import json
import math
import sys
with open('build/screenshots/integration_response_data.json') as f:
    data = json.load(f)
proof = data.get('iosBackgroundValidation')
if (data.get('validatedPlaybackSource') is not True
        or data.get('playbackWavName') != 'long_markdown_playback_sample_from_emulator.wav'
        or type(data.get('longMarkdownFullTextLength')) is not int
        or data['longMarkdownFullTextLength'] <= 0
        or type(data.get('longMarkdownPlaybackStartMs')) is not int
        or data['longMarkdownPlaybackStartMs'] < 0
        or not isinstance(proof, dict)
        or proof.get('token') != sys.argv[1]
        or proof.get('lifecyclePausedAndResumed') is not True
        or proof.get('pauseAndResumeValidated') is not True):
    raise SystemExit('Long flow did not provide matching playback and lifecycle proof')
initial = data.get('longMarkdownInitialPlayback')
selected = data.get('longMarkdownPlaybackProof')
if (not isinstance(initial, dict) or not isinstance(selected, dict) or
        type(initial.get('generation')) is not int or initial['generation'] < 0 or
        initial.get('index') != 0 or type(initial.get('positionUs')) is not int or
        initial['positionUs'] < 0 or initial.get('observation') != 'first-native-playing-observation' or
        type(selected.get('generation')) is not int or selected['generation'] != initial['generation'] or
        type(selected.get('index')) is not int or selected['index'] < 1):
    raise SystemExit('Missing or mismatched initial and selected playback identity')
for key in ('startMs', 'afterBackgroundMs', 'backgroundPositionMs', 'foregroundPositionMs',
            'pausedMs', 'stillPausedMs', 'resumedMs', 'resumedProgressMs'):
    if type(proof.get(key)) is not int or proof[key] < 0:
        raise SystemExit(f'Invalid background playback position: {key}')
if proof['foregroundPositionMs'] <= proof['backgroundPositionMs'] + 2000:
    raise SystemExit('Playback did not advance between lifecycle pause and resume')
if proof['afterBackgroundMs'] <= proof['startMs'] + 2000:
    raise SystemExit('Playback did not advance during backgrounding')
if proof['resumedProgressMs'] <= proof['stillPausedMs'] + 200:
    raise SystemExit('Playback did not advance after resume')
if proof['stillPausedMs'] > proof['pausedMs'] + 1000:
    raise SystemExit('Playback advanced while paused')

native = proof.get('nativeProof')
if not isinstance(native, dict) or not isinstance(native.get('lifecycle'), list) or len(native['lifecycle']) != 3:
    raise SystemExit('Missing native iOS playback proof')
samples = [native.get('arm'), *native['lifecycle'], native.get('paused'),
           native.get('stillPaused'), native.get('resumed'), native.get('resumedProgress')]
events = ['arm', 'background', 'foreground', 'active', 'snapshot', 'snapshot', 'snapshot', 'snapshot']
integer_fields = ('sequence', 'positionUs', 'index', 'beforeTicks', 'afterTicks', 'timebaseNumer', 'timebaseDenom', 'timeControlStatus')
for i, (sample, event) in enumerate(zip(samples, events)):
    if not isinstance(sample, dict) or sample.get('event') != event:
        raise SystemExit(f'Missing native sample {event}')
    if any(type(sample.get(k)) is not int or sample[k] < 0 for k in integer_fields):
        raise SystemExit(f'Invalid native sample fields: {event}')
    if (sample['timebaseNumer'] == 0 or sample['timebaseDenom'] == 0 or
            sample['afterTicks'] < sample['beforeTicks'] or
            sample['timeControlStatus'] not in (0, 1, 2) or
            type(sample.get('rate')) not in (int, float) or
            not math.isfinite(sample['rate']) or not 0 <= sample['rate'] <= 3):
        raise SystemExit(f'Invalid native sample bounds: {event}')
    if (sample['index'] != samples[0]['index'] or
            sample['timebaseNumer'] != samples[0]['timebaseNumer'] or
            sample['timebaseDenom'] != samples[0]['timebaseDenom']):
        raise SystemExit('Native player item or clock changed')
    if i and (sample['sequence'] <= samples[i-1]['sequence'] or
              sample['beforeTicks'] < samples[i-1]['afterTicks']):
        raise SystemExit('Stale native sample')
    if 1 <= i <= 3:
        callback = sample.get('callbackTicks')
        if (type(callback) is not int or callback < samples[i-1]['afterTicks'] or
                callback > sample['beforeTicks']):
            raise SystemExit('Invalid native lifecycle callback bounds')
if samples[0]['index'] != selected['index']:
    raise SystemExit('Native lifecycle item differs from the selected WAV')
for sample in samples[:4] + samples[6:]:
    if sample['timeControlStatus'] != 2 or sample['rate'] <= 0:
        raise SystemExit('Native playback was not playing')
for sample in samples[4:6]:
    if sample['timeControlStatus'] != 0 or sample['rate'] != 0:
        raise SystemExit('Native pause was not confirmed')
numer, denom = samples[0]['timebaseNumer'], samples[0]['timebaseDenom']
def nanos(ticks):
    return ticks * numer // denom
background, foreground = samples[1:3]
delay_ns = nanos(foreground['afterTicks'] - foreground['callbackTicks'])
elapsed_ns = nanos(foreground['callbackTicks'] - background['afterTicks'])
allowance_us = (delay_ns * 3 + 999) // 1000
if (delay_ns > 250_000_000 or elapsed_ns < 8_000_000_000 or
        foreground['positionUs'] - background['positionUs'] <= 2_000_000 + allowance_us):
    raise SystemExit('Native background playback progress was not proven')
paused, still_paused, resumed, progressed = samples[4:]
if (nanos(still_paused['beforeTicks'] - paused['afterTicks']) < 2_000_000_000 or
        abs(still_paused['positionUs'] - paused['positionUs']) > 100_000):
    raise SystemExit('Native pause was not stable')
if progressed['positionUs'] - resumed['positionUs'] <= 200_000:
    raise SystemExit('Native playback did not advance after direct resume')
PY
}

main() {
mkdir -p build/screenshots
: > build/screenshots/flutter-run.log
trap 'collect_simulator_diagnostics failure' ERR
if ! command -v xcrun >/dev/null 2>&1; then
  echo "xcrun is required for iOS simulator validation" >&2
  return 1
fi
DEVICE_ID="${IOS_DEVICE_ID:-$(resolve_simulator)}"
xcrun simctl shutdown "$DEVICE_ID" >/dev/null 2>&1 || true
xcrun simctl erase "$DEVICE_ID"
xcrun simctl boot "$DEVICE_ID" >/dev/null 2>&1 || true
xcrun simctl bootstatus "$DEVICE_ID" -b

rm -f build/screenshots/integration_response_data.json
if run_flutter_drive_logged 1500 write \
  flutter drive \
    --driver=test_driver/integration_test.dart \
    --target=integration_test/emulator_flow_test.dart \
    -d "$DEVICE_ID" \
    --dart-define=JRI_EXPORT_TTS_WAV=true \
    --dart-define=JRI_ENABLE_IMPORT_PATH_DIALOG=true; then
  :
else
  status=$?
  if [ "$status" -eq 125 ]; then
    echo "Short-flow process group cleanup failed; refusing retry" >&2
    return 125
  fi
  collect_simulator_diagnostics short-flow-retry
  xcrun simctl terminate "$DEVICE_ID" com.example.justReadIt || true
  xcrun simctl uninstall "$DEVICE_ID" com.example.justReadIt || true
  rm -f build/screenshots/integration_response_data.json
  run_flutter_drive_logged 1500 write \
    flutter drive \
      --driver=test_driver/integration_test.dart \
      --target=integration_test/emulator_flow_test.dart \
      -d "$DEVICE_ID" \
      --dart-define=JRI_EXPORT_TTS_WAV=true \
      --dart-define=JRI_ENABLE_IMPORT_PATH_DIALOG=true
fi
validate_short_response

xcrun simctl terminate "$DEVICE_ID" com.example.justReadIt || true
xcrun simctl uninstall "$DEVICE_ID" com.example.justReadIt || true

if run_long_markdown_drive_with_background_controls; then
  :
else
  status=$?
  if [ "$status" -eq 125 ]; then
    echo "Long-flow process group cleanup failed; refusing retry" >&2
    return 125
  fi
  collect_simulator_diagnostics long-flow-retry
  xcrun simctl terminate "$DEVICE_ID" com.example.justReadIt || true
  xcrun simctl uninstall "$DEVICE_ID" com.example.justReadIt || true
  run_long_markdown_drive_with_background_controls
fi

if grep -Eiq "Unable to bind to AudioService|PlatformException|MissingPluginException|Failed to lookup symbol|dlopen|Library not loaded|Symbol not found|EXC_BAD_ACCESS|Fatal error|AVAudioSession.*error" build/screenshots/flutter-run.log; then
  echo "Native iOS audio/Rust/plugin error detected in simulator log" >&2
  grep -Ein "Unable to bind to AudioService|PlatformException|MissingPluginException|Failed to lookup symbol|dlopen|Library not loaded|Symbol not found|EXC_BAD_ACCESS|Fatal error|AVAudioSession.*error" build/screenshots/flutter-run.log >&2
  exit 1
fi

if ! grep -q '^RIFF' build/screenshots/voice_sample_from_emulator.wav; then
  echo "Integration driver did not export playback-sourced WAV" >&2
  cat build/screenshots/voice_sample_from_emulator.wav >&2 || true
  exit 1
fi
python3 ../tools/validate_wav.py build/screenshots/voice_sample_from_emulator.wav
test -s build/screenshots/long_markdown_playback_sample_from_emulator.wav
python3 ../tools/validate_wav.py build/screenshots/long_markdown_playback_sample_from_emulator.wav
VENV_DIR="build/screenshots/venv"
python3 -m venv "$VENV_DIR"
"$VENV_DIR/bin/python" -m pip install --upgrade pip
"$VENV_DIR/bin/python" -m pip install vosk==0.3.44
MODEL_DIR="build/screenshots/vosk-model-small-en-us-0.15"
if [ ! -d "$MODEL_DIR" ]; then
  curl -L --retry 3 -o build/screenshots/vosk-model.zip \
    https://alphacephei.com/vosk/models/vosk-model-small-en-us-0.15.zip
  python3 - <<'PY'
import zipfile
from pathlib import Path
zip_path = Path('build/screenshots/vosk-model.zip')
with zipfile.ZipFile(zip_path) as zf:
    zf.extractall('build/screenshots')
PY
fi
"$VENV_DIR/bin/python" ../tools/validate_wav_stt.py \
  build/screenshots/voice_sample_from_emulator.wav \
  --model "$MODEL_DIR" \
  --expected "Simple book speech fixture This simple book is a clear test of imported speech Just Read It should restore the document and read every sentence aloud" \
  --min-coverage 0.60
rm -rf "$MODEL_DIR" "$VENV_DIR" build/screenshots/vosk-model.zip

test -s build/screenshots/01_txt_import_editor.png
test -s build/screenshots/02_player_playback.png
test -s build/screenshots/voice_sample_from_emulator.wav
test -s build/screenshots/long_markdown_playback_sample_from_emulator.wav
python3 ../tools/validate_pngs.py \
  build/screenshots/01_txt_import_editor.png \
  build/screenshots/02_player_playback.png
if [ -s build/screenshots/background-ios-home.png ]; then
  python3 ../tools/validate_pngs.py build/screenshots/background-ios-home.png
fi

xcrun simctl io "$DEVICE_ID" screenshot build/screenshots/final-ios-simulator.png || true
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
