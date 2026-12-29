#!/usr/bin/env bash
# Uses the app on the device that adb sees as a person would, and looks what it shows.
set -euo pipefail
cd "$(dirname "$0")"
app=io.github.christopherkarani.wax.demo

screen() { adb exec-out uiautomator dump /dev/tty 2> /dev/null | sed 's/UI hierchary.*//'; }
shows() {
  for _ in $(seq 60); do
    if screen | grep -q "$1"; then return; fi
    sleep 1
  done
  echo "the app does not show: $1"
  screen
  # How Android says that it ended, if it did.
  adb shell dumpsys activity exit-info $app | head -60 || true
  adb logcat -b crash -d | tail -80 || true
  adb logcat -b all -d | grep -E "$app|lowmemorykiller|am_kill|am_proc_died" | tail -60 || true
  return 1
}
tap() {
  adb shell input tap "$(screen | python3 -c '
import re, sys
place = re.search(r"text=\"%s\"[^>]*bounds=\"\[(\d+),(\d+)\]\[(\d+),(\d+)\]\"" % re.escape(sys.argv[1]), sys.stdin.read())
left, top, right, bottom = map(int, place.groups())
print((left + right) // 2, (top + bottom) // 2)' "$1")"
}

adb install -r build/outputs/apk/release/*.apk
# More than once, because what goes wrong in an app does not always.
for _ in 1 2 3 4 5; do
  adb shell pm clear $app
  adb shell am start -W -n $app/.MainActivity
  shows '"0 memories'
  tap "Save 10 examples"
  shows '"10 memories'
  tap "Ask in your own words"
  adb shell input text "when%sdo%sI%shave%sto%spay%sfor%sthe%sflat"
  adb shell input keyevent KEYCODE_ENTER
  shows "Found in"
  shows "The rent is due"
  adb exec-out screencap -p > build/found.png
  # Ended without any warning, as Android does with apps in the background.
  adb shell am force-stop $app
  adb shell am start -W -n $app/.MainActivity
  shows '"10 memories'
done
echo "the app works"
