#!/usr/bin/env bash
# Cross-compiles ghostnet-core for iOS device + simulator and packages an
# XCFramework, plus generates the Swift bindings. Run on macOS with Xcode
# command line tools installed.
#
# UNVERIFIED: written without a Rust toolchain or Xcode available in the
# scaffolding sandbox. Treat this as a strong starting point, not a proven
# script — expect to fix target names, paths, or missing `rustup target add`
# steps on first run.

set -euo pipefail

CRATE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../crates/ghostnet-core" && pwd)"
IOS_APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../apps/ios" && pwd)"
OUT_DIR="$CRATE_DIR/target/xcframework-build"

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
  --library target/aarch64-apple-ios/release/libghostnet_core.a \
  --language swift \
  --out-dir "$IOS_APP_DIR/Generated"

echo "==> Assembling XCFramework"
rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR"

xcodebuild -create-xcframework \
  -library "target/aarch64-apple-ios/release/libghostnet_core.a" \
  -headers "$IOS_APP_DIR/Generated" \
  -library "target/aarch64-apple-ios-sim/release/libghostnet_core.a" \
  -headers "$IOS_APP_DIR/Generated" \
  -output "$OUT_DIR/GhostNetCore.xcframework"

echo "==> Done."
echo "Add $OUT_DIR/GhostNetCore.xcframework to the Xcode project"
echo "(General -> Frameworks, Libraries, and Embedded Content),"
echo "and add $IOS_APP_DIR/Generated/ghostnet_core.swift to the app target."
echo ""
echo "NOTE: building the same .a for both device and simulator targets via"
echo "-headers on each -library entry is the common pattern but the header"
echo "module map path may need adjusting depending on the uniffi-bindgen"
echo "output layout for your uniffi version — check the generated files"
echo "before assuming this step is exactly right."
