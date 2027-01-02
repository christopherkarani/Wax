#!/bin/sh
# Builds build/OnDeviceBench.app, or with a name such as 10000 a copy of its own in build/10000. Spotlight only keeps
# an index for a program that is in an app, and searches all that an app has put there, so each size has its own.
set -eu
cd "$(dirname "$0")"
name=${1:-}
bundle=build/${name:+$name/}OnDeviceBench.app
app=$bundle/Contents
mkdir -p "$app/MacOS" "$app/Resources"
cp Info.plist "$app/Info.plist"
[ -z "$name" ] || plutil -replace CFBundleIdentifier -string "com.wax.ondevice-bench.s$name" "$app/Info.plist"
cp ../data/probes.txt "$app/Resources/probes.txt"
# Xcode's own compiler: others, such as one from swift.org, do not find the Spotlight search tool.
xcrun --sdk macosx swiftc -O -parse-as-library -swift-version 6 -target arm64-apple-macos27.0 main.swift -o "$app/MacOS/ondevice-bench"
codesign --force --sign "${SIGN:--}" "$bundle"
