#!/usr/bin/env bash
# Runs the tests on the Android device that adb sees, a real one or an emulator. `android.sh` comes first.
set -euo pipefail
cd "$(dirname "$0")"

gradle --quiet testJars
tools=$(ls -d "$ANDROID_HOME"/build-tools/* | sort -V | tail -1)
platform=$(ls -d "$ANDROID_HOME"/platforms/android-3[0-9] | sort -V | tail -1)
"$tools/d8" --min-api 26 --lib "$platform/android.jar" --output build/tests.zip build/test-jars/*.jar

place=/data/local/tmp/wax
adb shell "rm -rf $place; mkdir -p $place"
abi=$(adb shell getprop ro.product.cpu.abi | tr -d '\r')
adb push --sync build/tests.zip "build/jni/$abi/libwax_jni.so" $place/ > /dev/null
echo "Android $(adb shell getprop ro.build.version.release | tr -d '\r'), $abi, pages of $(adb shell 'getconf PAGE_SIZE 2> /dev/null || echo 4096' | tr -d '\r') bytes"
adb shell "cd $place && CLASSPATH=$place/tests.zip app_process -Djava.library.path=$place -Djava.io.tmpdir=$place \
  /system/bin org.junit.runner.JUnitCore io.github.christopherkarani.wax.WaxTest; echo ended with \$?" | tee build/android.txt
adb shell "rm -rf $place"
grep -q "^ended with 0" build/android.txt
