#!/bin/sh
# Builds build/Wax.app for this Mac. Needs Xcode and Rust.
set -eu
cd "$(dirname "$0")"
export MACOSX_DEPLOYMENT_TARGET=15.0

cargo build --release --quiet --manifest-path ../Cargo.toml -p wax-ffi
# Swift does not notice when only the Rust part has changed.
rm -f .build/release/WaxApp .build/release/wax-check
swift build -c release

app=build/Wax.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp .build/release/WaxApp "$app/Contents/MacOS/Wax"
cp .build/release/wax-check "$app/Contents/MacOS/wax-check"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>Wax</string>
  <key>CFBundleIdentifier</key><string>com.christopherkarani.wax2</string>
  <key>CFBundleName</key><string>Wax</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>2.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST
codesign --force --deep --sign - "$app"
echo "$PWD/$app"
