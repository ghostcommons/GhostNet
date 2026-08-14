#!/usr/bin/env bash
# Cross-compiles ghostnet-core for iOS device + simulator and packages an
# XCFramework, plus generates the Swift bindings. Run on macOS with Xcode
# command line tools installed.
#
# Verified working on 2026-08-14 (macOS, Xcode 26.6, rustc 1.97.1): both
# `cargo build --release --target ...` invocations and the xcodebuild
# -create-xcframework step below produced a framework that links and runs
# in the iOS Simulator (see apps/ios/GhostNet.xcodeproj, built via
# `xcodegen generate` from apps/ios/project.yml). Device slice is built here
# so the framework is ready for Milestone 2 (BLE, real-device-only), but
# has only been exercised via the simulator slice so far.
#
# Key detail: uniffi-bindgen writes ghostnet_core.swift, ghostnet_coreFFI.h,
# and ghostnet_coreFFI.modulemap all into the same --out-dir. Passing that
# whole directory to `xcodebuild -create-xcframework -headers` embeds the
# .swift file inside the framework's Headers dir (harmless but sloppy) —
# worse, if the app target's header search paths *also* point at that same
# directory (e.g. to satisfy `import ghostnet_coreFFI` before the framework
# is linked), Clang sees the module map twice and fails with "redefinition
# of module 'ghostnet_coreFFI'". Fix: copy just the .h and modulemap (renamed
# to the conventional `module.modulemap`) into their own `Generated/include`
# directory, and don't add that directory to the app target's own header
# search paths — the linked xcframework already supplies it.

set -euo pipefail

CRATE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../crates/ghostnet-core" && pwd)"
IOS_APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../apps/ios" && pwd)"
WORKSPACE_TARGET_DIR="$(cd "$CRATE_DIR/../.." && pwd)/target"

cd "$CRATE_DIR"

echo "==> Ensuring iOS Rust targets are installed"
rustup target add aarch64-apple-ios aarch64-apple-ios-sim

echo "==> Building for iOS device (arm64)"
cargo build --release --target aarch64-apple-ios

echo "==> Building for iOS simulator (arm64)"
cargo build --release --target aarch64-apple-ios-sim

echo "==> Generating Swift bindings"
mkdir -p "$IOS_APP_DIR/Generated"
cargo run --features=uniffi/cli --bin uniffi-bindgen generate \
  --library "$WORKSPACE_TARGET_DIR/aarch64-apple-ios/release/libghostnet_core.a" \
  --language swift \
  --out-dir "$IOS_APP_DIR/Generated"

echo "==> Assembling clean headers directory (see note above)"
rm -rf "$IOS_APP_DIR/Generated/include"
mkdir -p "$IOS_APP_DIR/Generated/include"
cp "$IOS_APP_DIR/Generated/ghostnet_coreFFI.h" "$IOS_APP_DIR/Generated/include/"
cp "$IOS_APP_DIR/Generated/ghostnet_coreFFI.modulemap" "$IOS_APP_DIR/Generated/include/module.modulemap"

echo "==> Assembling XCFramework"
rm -rf "$IOS_APP_DIR/GhostNetCore.xcframework"

xcodebuild -create-xcframework \
  -library "$WORKSPACE_TARGET_DIR/aarch64-apple-ios/release/libghostnet_core.a" \
  -headers "$IOS_APP_DIR/Generated/include" \
  -library "$WORKSPACE_TARGET_DIR/aarch64-apple-ios-sim/release/libghostnet_core.a" \
  -headers "$IOS_APP_DIR/Generated/include" \
  -output "$IOS_APP_DIR/GhostNetCore.xcframework"

echo "==> Done."
echo "$IOS_APP_DIR/GhostNetCore.xcframework and"
echo "$IOS_APP_DIR/Generated/ghostnet_core.swift are already wired into"
echo "apps/ios/project.yml — run 'xcodegen generate' in apps/ios/ to refresh"
echo "the .xcodeproj after regenerating either of them."
