#!/bin/sh
# Builds target/CWax.xcframework, the Rust part of Wax for iPhone, iPad, their simulator and the Mac.
# Needs Xcode, and Rust with: rustup target add aarch64-apple-ios aarch64-apple-ios-sim
#
# Then WAX_FRAMEWORK=1 makes the Swift package use it, as in:
#   WAX_FRAMEWORK=1 xcodebuild test -scheme Wax -destination 'platform=iOS Simulator,name=iPhone 17'
set -eu
cd "$(dirname "$0")/.."

# What the Swift package asks for.
export MACOSX_DEPLOYMENT_TARGET=14.0 IPHONEOS_DEPLOYMENT_TARGET=17.0
set --
for target in aarch64-apple-darwin aarch64-apple-ios aarch64-apple-ios-sim; do
  cargo build --release --quiet -p wax-ffi --target "$target"
  set -- "$@" -library "target/$target/release/libwax_ffi.a" -headers crates/wax-ffi/include
done
rm -rf target/CWax.xcframework
xcodebuild -create-xcframework "$@" -output target/CWax.xcframework
cp ../LICENSE target/CWax.xcframework/
python3 release/licenses.py aarch64-apple-ios target/CWax.xcframework/LICENSE-THIRD-PARTY.txt
