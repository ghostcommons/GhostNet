#!/usr/bin/env bash
# Cross-compiles ghostnet-core for iOS device + iOS simulator + macOS and
# packages a single multi-platform XCFramework, plus generates the Swift
# bindings. Run on macOS with Xcode command line tools installed.
#
# Verified working on 2026-08-14 (macOS, Xcode 26.6, rustc 1.97.1): both
# `cargo build --release --target ...` invocations and the xcodebuild
# -create-xcframework step below produced a framework that links and runs
# in the iOS Simulator (see apps/apple/GhostNet.xcodeproj, built via
# `xcodegen generate` from apps/apple/project.yml). Device slice is built here
# so the framework is ready for Milestone 2 (BLE, real-device-only), but
# has only been exercised via the simulator slice so far.
#
# 2026-08-17: added IPHONEOS_DEPLOYMENT_TARGET (see below) after Xcode
# warned at link time that the bundled-SQLite object file was built for a
# newer iOS-simulator version than the app's 17.0 deployment target.
# Confirmed fixed by inspecting the rebuilt sqlite3.o's LC_BUILD_VERSION
# load command (`otool -l`, `minos 17.0`) and by a clean `xcodebuild build`
# producing no such warning. Also confirmed the app now builds, launches,
# and passes GhostNetUITests natively (TARGETED_DEVICE_FAMILY "1,2") on
# both an iPhone 17 and an iPad (A16) simulator.
#
# 2026-08-20: renamed from build-ios-xcframework.sh and extended for the
# macOS platform-support milestone — added an aarch64-apple-darwin slice
# (Apple Silicon only; Intel isn't needed on current dev hardware and is a
# one-line addition later if that changes) alongside the existing two iOS
# slices, all three folded into one XCFramework so apps/apple/'s iOS and
# macOS Xcode targets share the exact same build artifact. ghostnet-core's
# own Rust source needed zero platform-specific changes — no
# `#[cfg(target_os = ...)]` anywhere in the crate; it's already
# platform-agnostic pure Rust (ed25519-dalek, ciborium, rusqlite, sha2).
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

# Must match apps/apple/project.yml's `deploymentTarget.iOS`/`.macOS`.
# Without these, `cc`/libsqlite3-sys (bundled SQLite is a C compile, not a
# Rust one) has no opinion on minimum OS version and clang just embeds
# whatever the host Xcode's default SDK version is (e.g. 26.5) into the
# object file's load command. Xcode then warns at link time: "object file
# ... was built for newer '<platform>' version (26.5) than being linked
# (17.0)" — harmless in practice (26.5 > 17.0, nothing is actually
# incompatible) but worth silencing since a real version mismatch would
# produce the same warning. macOS 14.0 matches the Milestone 6 UI code's
# own minimum (ContentView.swift's two-parameter `onChange(of:)` requires
# iOS 17/macOS 14), not chosen independently.
export IPHONEOS_DEPLOYMENT_TARGET=17.0
export MACOSX_DEPLOYMENT_TARGET=14.0

CRATE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../crates/ghostnet-core" && pwd)"
APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../apps/apple" && pwd)"
WORKSPACE_TARGET_DIR="$(cd "$CRATE_DIR/../.." && pwd)/target"

cd "$CRATE_DIR"

echo "==> Ensuring iOS + macOS Rust targets are installed"
rustup target add aarch64-apple-ios aarch64-apple-ios-sim aarch64-apple-darwin

echo "==> Building for iOS device (arm64), min iOS $IPHONEOS_DEPLOYMENT_TARGET"
cargo build --release --target aarch64-apple-ios

echo "==> Building for iOS simulator (arm64), min iOS $IPHONEOS_DEPLOYMENT_TARGET"
cargo build --release --target aarch64-apple-ios-sim

echo "==> Building for macOS (Apple Silicon), min macOS $MACOSX_DEPLOYMENT_TARGET"
cargo build --release --target aarch64-apple-darwin

echo "==> Generating Swift bindings"
mkdir -p "$APP_DIR/Generated"
cargo run --features=uniffi/cli --bin uniffi-bindgen generate \
  --library "$WORKSPACE_TARGET_DIR/aarch64-apple-ios/release/libghostnet_core.a" \
  --language swift \
  --out-dir "$APP_DIR/Generated"

echo "==> Assembling clean headers directory (see note above)"
rm -rf "$APP_DIR/Generated/include"
mkdir -p "$APP_DIR/Generated/include"
cp "$APP_DIR/Generated/ghostnet_coreFFI.h" "$APP_DIR/Generated/include/"
cp "$APP_DIR/Generated/ghostnet_coreFFI.modulemap" "$APP_DIR/Generated/include/module.modulemap"

echo "==> Assembling XCFramework (iOS device + iOS simulator + macOS)"
rm -rf "$APP_DIR/GhostNetCore.xcframework"

xcodebuild -create-xcframework \
  -library "$WORKSPACE_TARGET_DIR/aarch64-apple-ios/release/libghostnet_core.a" \
  -headers "$APP_DIR/Generated/include" \
  -library "$WORKSPACE_TARGET_DIR/aarch64-apple-ios-sim/release/libghostnet_core.a" \
  -headers "$APP_DIR/Generated/include" \
  -library "$WORKSPACE_TARGET_DIR/aarch64-apple-darwin/release/libghostnet_core.a" \
  -headers "$APP_DIR/Generated/include" \
  -output "$APP_DIR/GhostNetCore.xcframework"

echo "==> Done."
echo "$APP_DIR/GhostNetCore.xcframework and"
echo "$APP_DIR/Generated/ghostnet_core.swift are already wired into"
echo "apps/apple/project.yml — run 'xcodegen generate' in apps/apple/ to refresh"
echo "the .xcodeproj after regenerating either of them."
