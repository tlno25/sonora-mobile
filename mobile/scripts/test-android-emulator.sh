#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ "${GITHUB_ACTIONS:-}" != true ]]; then
  echo "This test is intended for the isolated CI emulator." >&2
  exit 1
fi
[[ "$(adb shell getprop ro.kernel.qemu | tr -d '\r')" = 1 ]] || { echo "Not an emulator"; exit 1; }
# A fresh ephemeral CI emulator is the only target. Never clear user data on a device.
adb install -r android/app/build/outputs/apk/debug/app-debug.apk
adb install -r android/app/build/outputs/apk/androidTest/debug/app-debug-androidTest.apk
adb shell pm clear io.github.tlno25.sonora_mobile
adb shell input keyevent 82
adb shell am instrument -w -r io.github.tlno25.sonora_mobile.test/io.github.tlno25.sonora.PlaybackSmokeInstrumentation | tee "$RUNNER_TEMP/sonora-android-smoke.log"
grep -F 'SONORA_PLAYBACK_SMOKE_OK' "$RUNNER_TEMP/sonora-android-smoke.log"
grep -F 'INSTRUMENTATION_CODE: -1' "$RUNNER_TEMP/sonora-android-smoke.log"

mkdir -p "$RUNNER_TEMP/sonora-android-screenshots"
for name in home songs now-playing; do
  adb exec-out run-as io.github.tlno25.sonora_mobile cat "files/ci-screenshots/$name.png" > "$RUNNER_TEMP/sonora-android-screenshots/$name.png"
  test -s "$RUNNER_TEMP/sonora-android-screenshots/$name.png"
done
