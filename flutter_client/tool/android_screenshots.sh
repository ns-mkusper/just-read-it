#!/usr/bin/env bash
set -euxo pipefail

mkdir -p build/screenshots
adb -s emulator-5554 wait-for-device
for attempt in {1..90}; do
  if adb -s emulator-5554 shell pm list packages >/dev/null 2>&1; then
    break
  fi
  sleep 2
done
adb -s emulator-5554 shell pm list packages >/dev/null
sleep 10

wait_for_log() {
  local marker="$1"
  local timeout_seconds="$2"
  local deadline=$((SECONDS + timeout_seconds))
  while (( SECONDS < deadline )); do
    if grep -q "$marker" build/screenshots/flutter-run.log; then
      return 0
    fi
    sleep 1
  done
  echo "Timed out waiting for log marker: $marker" >&2
  tail -200 build/screenshots/flutter-run.log >&2 || true
  return 1
}


capture_android_media_sessions() {
  local path="$1"
  timeout 10s adb -s emulator-5554 shell dumpsys media_session > "$path" || true
  if ! grep -q "com.example.just_read_it" "$path"; then
    echo "Just Read It media session missing from $path" >&2
    cat "$path" >&2 || true
    return 1
  fi
}

assert_android_playback_state() {
  local path="$1"
  local expected="$2"
  if ! awk -v expected="$expected" '
    /^    [^ ]/ { in_session = 0 }
    /^      package=com[.]example[.]just_read_it[[:space:]]*$/ { in_session = 1 }
    in_session && /^      state=PlaybackState/ &&
        $0 ~ ("state=([A-Z_]+[(])?" expected "([,)]|$)") { found = 1 }
    END { exit !found }
  ' "$path"; then
    echo "Expected Android media session playback state=$expected in $path" >&2
    cat "$path" >&2 || true
    return 1
  fi
}

wait_for_android_playback_state() {
  local path="$1"
  local expected="$2"
  local timeout_seconds="$3"
  local deadline=$((SECONDS + timeout_seconds))
  while (( SECONDS < deadline )); do
    if capture_android_media_sessions "$path" && assert_android_playback_state "$path" "$expected"; then
      return 0
    fi
    sleep 2
  done
  echo "Timed out waiting for Android media session playback state=$expected" >&2
  capture_android_media_sessions "$path" || true
  assert_android_playback_state "$path" "$expected"
}


# Timing drives run on a software-rendered CI emulator whose scheduling jitter
# is outside the app's control. Allow one retry of the whole drive with the
# thresholds unchanged. Every failed attempt is kept in the artifacts and
# counted in timing-attempts.txt so retries stay visible, never silent.
# Cold-start ART work (JIT profile saving, GC) stalled the emulator's main
# thread for 100+ ms right at playback start in CI. Wait for the device to go
# quiet before each timing attempt; this removes a known cause of late markers
# instead of widening any threshold.
wait_for_quiet_device() {
  local i load
  for i in $(seq 1 45); do
    load=$(adb -s emulator-5554 shell cat /proc/loadavg 2>/dev/null | cut -d' ' -f1)
    if awk -v l="${load:-99}" 'BEGIN { exit !(l < 1.0) }'; then
      echo "device quiet (load=$load) after $((i * 2))s" >> build/screenshots/timing-attempts.txt
      return 0
    fi
    sleep 2
  done
  echo "device still busy (load=${load:-unknown}) after 90s" >> build/screenshots/timing-attempts.txt
}

drive_with_retry() {
  local out="$1"; shift
  local attempt status=0
  for attempt in 1 2; do
    : > "$out"
    wait_for_quiet_device
    if flutter drive "$@" > "$out" 2>&1; then status=0; else status=$?; fi
    echo "attempt=$attempt status=$status args=$*" >> build/screenshots/timing-attempts.txt
    if (( status == 0 )); then return 0; fi
    cp "$out" "build/screenshots/failed-attempt-${attempt}-$(basename "$out").log"
  done
  return "$status"
}

run_long_markdown_drive_with_background_controls() {
  flutter drive \
    --driver=test_driver/integration_test.dart \
    --target=integration_test/emulator_long_markdown_flow_test.dart \
    -d emulator-5554 \
    --dart-define=JRI_EXPORT_TTS_WAV=true \
    --dart-define=JRI_DEFAULT_VOICE_ID=android-system \
    --dart-define=JRI_ENABLE_IMPORT_PATH_DIALOG=true \
    --dart-define=JRI_CI_MAX_QUEUED_AHEAD=1 \
    --dart-define=JRI_LONG_DOC_WAV_TIMEOUT_MINUTES=10 \
    --dart-define=JRI_VALIDATE_BACKGROUND_MEDIA=true \
    --dart-define=JRI_BACKGROUND_MEDIA_EXTERNAL_CONTROLS=false \
    --dart-define=JRI_SHELL_VALIDATED_BACKGROUND_PLAYBACK=true \
    --dart-define=JRI_BACKGROUND_MEDIA_HOLD_SECONDS=20 \
    >> build/screenshots/flutter-run.log 2>&1 &
  local drive_pid=$!

  wait_for_log "JRI_BACKGROUND_VALIDATION_READY" 600
  timeout 5s adb -s emulator-5554 shell input keyevent KEYCODE_HOME >/dev/null 2>&1
  sleep 3
  capture_android_media_sessions build/screenshots/background-android-playing.txt
  assert_android_playback_state build/screenshots/background-android-playing.txt 3
  wait_for_log "JRI_ANDROID_BACKGROUND_PROOF_VALIDATED" 120
  capture_android_media_sessions build/screenshots/background-android-playing-after.txt
  assert_android_playback_state build/screenshots/background-android-playing-after.txt 3
  echo "JRI_BACKGROUND_PLAYBACK_CONTINUED source=android-native-queue-and-media-session" >> build/screenshots/flutter-run.log

  timeout 5s adb -s emulator-5554 exec-out screencap -p > build/screenshots/background-android-home.png || true
  timeout 10s adb -s emulator-5554 shell monkey -p com.example.just_read_it -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1

  wait_for_log "JRI_BACKGROUND_REMOTE_PAUSE_READY" 120
  wait_for_log "JRI_BACKGROUND_REMOTE_PAUSE_VALIDATED" 60
  capture_android_media_sessions build/screenshots/background-android-paused.txt || true
  wait_for_log "JRI_BACKGROUND_REMOTE_PLAY_READY" 60
  wait_for_log "JRI_BACKGROUND_REMOTE_PLAY_VALIDATED" 60
  capture_android_media_sessions build/screenshots/background-android-resumed.txt || true

  local drive_status=0
  wait "$drive_pid" || drive_status=$?
  if (( drive_status != 0 )); then
    echo "Long Markdown flutter drive failed with status $drive_status" >&2
    return "$drive_status"
  fi
}

flutter drive \
  --driver=test_driver/integration_test.dart \
  --target=integration_test/emulator_flow_test.dart \
  -d emulator-5554 \
  --dart-define=JRI_EXPORT_TTS_WAV=true \
  --dart-define=JRI_ENABLE_IMPORT_PATH_DIALOG=true \
  > build/screenshots/flutter-run.log 2>&1

run_long_markdown_drive_with_background_controls

flutter drive \
  --driver=test_driver/integration_test.dart \
  --target=integration_test/android_timing_test.dart \
  --profile \
  -d emulator-5554 \
  >> build/screenshots/flutter-run.log 2>&1

flutter drive \
  --driver=test_driver/integration_test.dart \
  --target=integration_test/word_seek_highlight_test.dart \
  --profile \
  -d emulator-5554 \
  >> build/screenshots/flutter-run.log 2>&1

if ! grep -q "JRI_WORD_SEEK_HIGHLIGHT_VALIDATED" build/screenshots/flutter-run.log; then
  echo "Word tap seek/highlight emulator validation did not complete" >&2
  exit 1
fi

flite_log=$(mktemp)
fidelity_status=0
drive_with_retry "$flite_log" \
  --driver=test_driver/integration_test.dart \
  --target=integration_test/flite_fidelity_test.dart \
  --profile \
  -d emulator-5554 || fidelity_status=$?
cat "$flite_log" >> build/screenshots/flutter-run.log
rm -f "$flite_log"
if (( fidelity_status != 0 )); then
  echo "Flite fidelity drive failed after retry (status $fidelity_status)" >&2
  exit "$fidelity_status"
fi

for marker in JRI_FLITE_FIDELITY_VALIDATED JRI_FLITE_LATER_CHUNK_SEEK_VALIDATED JRI_FLITE_CHUNK_TRANSITION_VALIDATED; do
  if ! grep -q "$marker" build/screenshots/flutter-run.log; then
    echo "Real Flite validation marker missing: $marker" >&2
    exit 1
  fi
done

# The dedicated driver retains the full trace on both success and failure.
# Its exit status confirms that the strict test, including both taps, completed.
markdown_log=$(mktemp build/screenshots/markdown-flite-run.XXXXXX.log)
markdown_start=$(mktemp build/screenshots/markdown-flite-start.XXXXXX)
markdown_trace=build/markdown_flite_timing/trace.json
if drive_with_retry "$markdown_log" \
  --driver=test_driver/markdown_flite_timing.dart \
  --target=integration_test/markdown_flite_timing_test.dart \
  --profile \
  -d emulator-5554; then
  markdown_status=0
else
  markdown_status=$?
fi
cat "$markdown_log" >> build/screenshots/flutter-run.log
if [[ -f "$markdown_trace" && "$markdown_trace" -nt "$markdown_start" ]]; then
  cp "$markdown_trace" build/screenshots/markdown-flite-timing-trace.json.txt
else
  echo "Markdown Flite did not produce a fresh trace" >&2
  markdown_status=1
fi
rm "$markdown_start"
if (( markdown_status != 0 )); then
  cat "$markdown_log" >&2
  exit "$markdown_status"
fi
if ! grep -Fq 'All tests passed.' "$markdown_log"; then
  echo "Markdown Flite driver did not confirm all tests passed" >&2
  exit 1
fi
python3 - build/screenshots/markdown-flite-timing-trace.json.txt <<'PY'
import json
import math
import statistics
import sys

with open(sys.argv[1], encoding='utf-8') as f:
    report = json.load(f)['markdownFliteTiming']
phases = report['phases']
if set(phases) != {'1.0x', '1.5x', '2.0x'}:
    raise SystemExit('Markdown Flite phases are incomplete')
for name in ('1.0x', '1.5x', '2.0x'):
    phase = phases[name]
    trace = phase['trace']
    analysis = phase['analysis']
    offsets = analysis['offsetsMs']
    if (not trace['enabled'] or trace['dropped'] != 0 or
            trace['attributionErrors'] or analysis['errors'] or
            len(offsets) < 4 or
            any(not isinstance(x, (int, float)) or not math.isfinite(x) or
                x < -30 or x > 50 for x in offsets) or
            statistics.median(abs(x) for x in offsets) >= 20):
        raise SystemExit(f'Markdown Flite trace failed validation at {name}')
    print(f"{name}: samples={len(offsets)} unavailable={analysis['unavailable']} "
          f"blackouts={analysis['blackouts']} "
          f"reappearances={analysis['reappearances']}")
PY
echo "JRI_MARKDOWN_FLITE_TIMING_VALIDATED" >> build/screenshots/flutter-run.log

flutter drive \
  --driver=test_driver/integration_test.dart \
  --target=integration_test/stop_reset_test.dart \
  --profile \
  -d emulator-5554 \
  >> build/screenshots/flutter-run.log 2>&1

if ! grep -q "JRI_DOUBLE_STOP_RESUME_VALIDATED" build/screenshots/flutter-run.log; then
  echo "Double Stop and resume validation did not complete" >&2
  exit 1
fi

if ! grep -q "JRI_LONG_DOC_FULL_TEXT_PLAYBACK_VALIDATED" build/screenshots/flutter-run.log; then
  echo "Full long markdown playback was not validated" >&2
  exit 1
fi
if ! grep -q "JRI_LONG_DOC_PLAYBACK_STARTED_AFTER_MS" build/screenshots/flutter-run.log; then
  echo "Long document playback-start latency was not measured" >&2
  exit 1
fi
for marker in \
  JRI_BACKGROUND_PLAYBACK_CONTINUED \
  JRI_BACKGROUND_REMOTE_PAUSE_VALIDATED \
  JRI_BACKGROUND_REMOTE_PLAY_VALIDATED; do
  if ! grep -q "$marker" build/screenshots/flutter-run.log; then
    echo "Background media marker missing: $marker" >&2
    exit 1
  fi
done

if grep -Eq "Unable to bind to AudioService|PlatformException|MissingPluginException" build/screenshots/flutter-run.log; then
  echo "Native audio playback error detected in emulator log" >&2
  grep -En "Unable to bind to AudioService|PlatformException|MissingPluginException" build/screenshots/flutter-run.log >&2
  exit 1
fi

if ! grep -Eq "JRI_PLAYBACK_STARTED|JRI_PLAYBACK_COMPLETED" build/screenshots/flutter-run.log; then
  echo "Native media player never proved playback progress" >&2
  exit 1
fi
if ! grep -q "JRI_PLAYBACK_WAV_READY" build/screenshots/flutter-run.log; then
  echo "Playback-sourced WAV was not exported after native playback" >&2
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
python3 -m pip install --user vosk==0.3.45
MODEL_DIR="${JRI_VOSK_MODEL_DIR:-build/screenshots/vosk-model-small-en-us-0.15}"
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
python3 ../tools/validate_wav_stt.py \
  build/screenshots/voice_sample_from_emulator.wav \
  --model "$MODEL_DIR" \
  --expected "Simple book speech fixture This simple book is a clear test of imported speech Just Read It should restore the document and read every sentence aloud" \
  --min-coverage 0.60
if [ -z "${JRI_VOSK_MODEL_DIR:-}" ]; then
  rm -rf "$MODEL_DIR" build/screenshots/vosk-model.zip
fi

test -s build/screenshots/01_txt_import_editor.png
test -s build/screenshots/02_player_playback.png
test -s build/screenshots/voice_sample_from_emulator.wav
test -s build/screenshots/long_markdown_playback_sample_from_emulator.wav
python3 ../tools/validate_pngs.py \
  build/screenshots/01_txt_import_editor.png \
  build/screenshots/02_player_playback.png
if [ -s build/screenshots/background-android-home.png ]; then
  python3 ../tools/validate_pngs.py build/screenshots/background-android-home.png
fi
