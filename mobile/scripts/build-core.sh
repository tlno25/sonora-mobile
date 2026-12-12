#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ "${GITHUB_ACTIONS:-}" != true ]]; then
  echo "This script is intended for GitHub Actions." >&2
  exit 1
fi
core="$PWD/core"
export CARGO_TARGET_DIR="$core/target"
case "${1:-}" in
android)
  python3 scripts/generate-ui-assets.py android
  cargo test --locked --manifest-path "$core/Cargo.toml" --lib
  cargo build --locked --manifest-path "$core/Cargo.toml" --lib
  ndk="${ANDROID_HOME:?}/ndk/30.0.16248370/toolchains/llvm/prebuilt/linux-x86_64/bin"
  export CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER="$ndk/aarch64-linux-android26-clang"
  export CC_aarch64_linux_android="$CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER"
  export AR_aarch64_linux_android="$ndk/llvm-ar"
  export CARGO_TARGET_AARCH64_LINUX_ANDROID_RUSTFLAGS='-C link-arg=-Wl,-z,max-page-size=16384'
  cargo build --locked --manifest-path "$core/Cargo.toml" --lib --target aarch64-linux-android --release
  cargo run --locked --manifest-path "$core/Cargo.toml" --features bindgen --bin bindgen -- generate --no-format --config "$core/bindings.toml" --language kotlin --out-dir "$PWD/android/app/src/main/java" "$core/target/debug/libsonora_mobile_core.so"
  kotlin="$PWD/android/app/src/main/java/io/github/tlno25/sonora/core/sonora_mobile_core.kt"
  test -f "$kotlin"
  grep -q "^package io.github.tlno25.sonora.core" "$kotlin"
  mkdir -p android/app/src/main/jniLibs/arm64-v8a
  cp "$core/target/aarch64-linux-android/release/libsonora_mobile_core.so" android/app/src/main/jniLibs/arm64-v8a/
  ;;
android-emulator)
  ndk="${ANDROID_HOME:?}/ndk/30.0.16248370/toolchains/llvm/prebuilt/linux-x86_64/bin"
  export CARGO_TARGET_X86_64_LINUX_ANDROID_LINKER="$ndk/x86_64-linux-android26-clang"
  export CC_x86_64_linux_android="$CARGO_TARGET_X86_64_LINUX_ANDROID_LINKER"
  export AR_x86_64_linux_android="$ndk/llvm-ar"
  export CARGO_TARGET_X86_64_LINUX_ANDROID_RUSTFLAGS='-C link-arg=-Wl,-z,max-page-size=16384'
  cargo build --locked --manifest-path "$core/Cargo.toml" --lib --target x86_64-linux-android --release
  mkdir -p android/app/src/main/jniLibs/x86_64
  cp "$core/target/x86_64-linux-android/release/libsonora_mobile_core.so" android/app/src/main/jniLibs/x86_64/
  ;;
ios)
  python3 scripts/generate-ui-assets.py ios
  export IPHONEOS_DEPLOYMENT_TARGET=17.0
  cargo build --locked --manifest-path "$core/Cargo.toml" --lib
  out="$PWD/ios/Generated"
  mkdir -p "$out/Bindings" "$out/Headers"
  cargo run --locked --manifest-path "$core/Cargo.toml" --features bindgen --bin bindgen -- generate --no-format --config "$core/bindings.toml" --language swift --out-dir "$out/Bindings" "$core/target/debug/libsonora_mobile_core.dylib"
  test -f "$out/Bindings/SonoraCore.swift"
  test -f "$out/Bindings/SonoraCoreFFI.h"
  test -f "$out/Bindings/SonoraCoreFFI.modulemap"
  cp "$out/Bindings/SonoraCoreFFI.h" "$out/Headers/"
  mv "$out/Bindings/SonoraCoreFFI.modulemap" "$out/Headers/module.modulemap"
  rm "$out/Bindings/SonoraCoreFFI.h"
  for target in aarch64-apple-ios aarch64-apple-ios-sim; do
    cargo rustc --locked --manifest-path "$core/Cargo.toml" --lib --target "$target" --release --crate-type staticlib
  done
  xcodebuild -create-xcframework \
    -library "$core/target/aarch64-apple-ios/release/libsonora_mobile_core.a" -headers "$out/Headers" \
    -library "$core/target/aarch64-apple-ios-sim/release/libsonora_mobile_core.a" -headers "$out/Headers" \
    -output "$out/SonoraCore.xcframework"
  ;;
*) echo 'Usage: build-core.sh android|android-emulator|ios' >&2; exit 2;;
esac
