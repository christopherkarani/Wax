#!/bin/sh
# Builds build/Wax.app for this Mac. Needs Xcode and Rust.
set -eu
cd "$(dirname "$0")"

# What the Swift package asks for. The app itself needs a later one.
MACOSX_DEPLOYMENT_TARGET=14.0 cargo build --release --quiet --manifest-path ../Cargo.toml -p wax-ffi -p wax-cli -p wax-server
# Swift does not notice when only the Rust part has changed.
rm -f .build/release/WaxApp .build/release/wax-check
swift build -c release

app=build/Wax.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers" "$app/Contents/Resources"
cp .build/release/WaxApp "$app/Contents/MacOS/Wax"
cp .build/release/wax-check "$app/Contents/MacOS/wax-check"
# In a folder of its own, because for most Macs "wax" and "Wax" are the same name.
cp ../target/release/wax "$app/Contents/Helpers/wax"
# For one of the checks.
cp ../target/release/wax-server "$app/Contents/Helpers/wax-server"
# For one of the checks: stores that Wax 1 wrote.
mkdir "$app/Contents/Resources/wax-1"
for store in everything earlier later; do
  cp "../crates/wax-v1/tests/$store.wax.gz" "$app/Contents/Resources/wax-1/"
done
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
codesign --force --sign - "$app/Contents/Helpers/wax" "$app/Contents/Helpers/wax-server" "$app/Contents/MacOS/wax-check"
codesign --force --sign - "$app"
echo "$PWD/$app"
