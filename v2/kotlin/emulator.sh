#!/usr/bin/env bash
# Starts an emulator with a system image of `sdkmanager`, runs the commands that follow, and ends it:
#   ./emulator.sh "system-images;android-35;google_apis_ps16k;x86_64" ./test-android.sh demo/test.sh
set -euo pipefail
image=$1
shift
tools=$ANDROID_HOME/cmdline-tools/latest/bin
PATH=$ANDROID_HOME/platform-tools:$PATH
# Otherwise the two tools below may look for it in different places.
export ANDROID_AVD_HOME=${ANDROID_AVD_HOME:-$HOME/.android/avd}
mkdir -p "$ANDROID_AVD_HOME"

(yes || true) | "$tools/sdkmanager" --install emulator platform-tools "$image" > /dev/null
echo no | "$tools/avdmanager" create avd --force --name wax --package "$image" > /dev/null
"$ANDROID_HOME/emulator/emulator" -avd wax -no-window -no-audio -no-boot-anim -no-snapshot -no-metrics \
  -gpu swiftshader_indirect -memory 3072 -partition-size 4096 > "${TMPDIR:-/tmp}/emulator.txt" 2>&1 &
emulator=$!
trap 'adb emu kill > /dev/null || true; wait $emulator || true' EXIT

for i in $(seq 300); do
  if [ "$(adb shell getprop sys.boot_completed 2> /dev/null | tr -d '\r')" = 1 ]; then break; fi
  if [ "$i" = 300 ] || ! kill -0 $emulator; then
    cat "${TMPDIR:-/tmp}/emulator.txt"
    exit 1
  fi
  sleep 1
done
adb shell settings put global window_animation_scale 0
for command in "$@"; do
  "$command" || { adb logcat -d -t 200 '*:W'; exit 1; }
done
