#!/bin/sh
# Builds app/build/OnDeviceBench.app. Spotlight only keeps an index for a program that is in an app.
set -eu
cd "$(dirname "$0")"
app=build/OnDeviceBench.app/Contents
mkdir -p "$app/MacOS"
cp Info.plist "$app/Info.plist"
# Xcode's own compiler: others, such as one from swift.org, do not find the Spotlight search tool.
xcrun --sdk macosx swiftc -O -parse-as-library -swift-version 6 -target arm64-apple-macos27.0 main.swift -o "$app/MacOS/ondevice-bench"
codesign --force --sign "${SIGN:--}" build/OnDeviceBench.app
