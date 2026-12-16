#!/usr/bin/env bash
# Regenerates the README screenshots on an Android emulator or device.
#
#   bash tool/readme_screenshots.sh [serial]
#
# Runs integration_test/readme_screenshots_test.dart (the test hides the
# DEBUG banner) and captures the real screen with `adb screencap` each time
# the test prints a JRI_README_SHOT marker. Images go to docs/assets/.
set -euo pipefail
cd "$(dirname "$0")/.."
serial="${1:-emulator-5554}"
out="../docs/assets"
adb_() { adb -s "$serial" "$@"; }

# Clean, fixed status bar for the shots.
adb_ shell settings put global sysui_demo_allowed 1
demo() { adb_ shell am broadcast -a com.android.systemui.demo -e command "$@" >/dev/null; }
demo enter
demo clock -e hhmm 0930
demo battery -e level 100 -e plugged false
demo network -e wifi show -e level 4 -e fully true -e mobile hide
demo notifications -e visible false
trap 'demo exit || true' EXIT

flutter drive \
  --driver=test_driver/integration_test.dart \
  --target=integration_test/readme_screenshots_test.dart \
  --dart-define=JRI_ENABLE_IMPORT_PATH_DIALOG=true \
  -d "$serial" 2>&1 |
  python3 -u -c '
import subprocess, sys
serial, out = sys.argv[1], sys.argv[2]
names = {"editor": "android-editor-import.png", "player": "android-player-playback.png"}
taken = set()
for line in sys.stdin:
    sys.stdout.write(line)
    if "JRI_README_SHOT " not in line:
        continue
    shot = line.split("JRI_README_SHOT ", 1)[1].strip()
    png = subprocess.run(["adb", "-s", serial, "exec-out", "screencap", "-p"],
                         check=True, capture_output=True).stdout
    if shot not in names:
        # Diagnostics stay out of docs/assets.
        with open(f"build/readme-{shot}.png", "wb") as f:
            f.write(png)
        print(f"captured {shot} -> build/readme-{shot}.png", flush=True)
        continue
    with open(f"{out}/{names[shot]}", "wb") as f:
        f.write(png)
    taken.add(shot)
    print(f"captured {shot} -> {out}/{names[shot]}", flush=True)
missing = set(names) - taken
if missing:
    sys.exit(f"missing screenshots: {sorted(missing)}")
' "$serial" "$out"
