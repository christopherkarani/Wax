#!/usr/bin/env bash
# Builds build/wax.aar, for Android apps on ARM and Intel processors with 64 bits.
#
# Needs Rust with the targets below, Gradle, and the Android NDK, 27 or later:
#   rustup target add aarch64-linux-android x86_64-linux-android
#   export ANDROID_NDK_HOME=~/Library/Android/sdk/ndk/...
set -euo pipefail
cd "$(dirname "$0")"

tools=$(echo "${ANDROID_NDK_HOME:?has to be the folder of the Android NDK}"/toolchains/llvm/prebuilt/*/bin)
for pair in arm64-v8a:aarch64-linux-android x86_64:x86_64-linux-android; do
  abi=${pair%%:*}
  target=${pair#*:}
  name=${target//-/_}
  # The number is the oldest version of Android's interface that apps may have, as in AndroidManifest.xml.
  export "CC_$name=$tools/${target}26-clang" "AR_$name=$tools/llvm-ar"
  prefix=CARGO_TARGET_$(tr a-z A-Z <<< "$name")
  # Newer phones have pages of 16 kB.
  export "${prefix}_LINKER=$tools/${target}26-clang"
  export "${prefix}_RUSTFLAGS=-C link-arg=-Wl,-z,max-page-size=16384 -C strip=symbols"
  cargo build --release --manifest-path ../Cargo.toml --package wax-jni --target "$target"
  mkdir -p "build/jni/$abi"
  cp "../target/$target/release/libwax_jni.so" "build/jni/$abi/"
done
python3 ../release/licenses.py aarch64-linux-android build/LICENSE-THIRD-PARTY.txt
gradle --quiet aar
ls -l build/wax.aar
