# apps/ios

No `.xcodeproj` in this repo yet — generating one by hand outside Xcode tends to produce subtly broken project files, so that step is left for Xcode itself rather than faked here. The Swift source files in `GhostNet/` and `Transport/` are ready to drop in.

## Setting up the Xcode project (one-time)

1. Open Xcode → File → New → Project → iOS → App.
2. Product name `GhostNet`, interface **SwiftUI**, language **Swift**. Save it as `apps/ios/GhostNet.xcodeproj` (i.e. inside this folder, so it sits next to the source below).
3. Delete the default `ContentView.swift`/`GhostNetApp.swift` Xcode generates and add the ones from `GhostNet/` in this directory instead (drag into the project navigator, "Copy items if needed" unchecked since they already live in the right place).
4. Add the `Transport/` folder the same way.
5. Once `ghostnet-core` builds and `uniffi-bindgen` has generated `apps/ios/Generated/ghostnet_core.swift` (see `crates/ghostnet-core/README.md`), add that generated file plus its header to the project too, and add the compiled Rust library as an XCFramework dependency (Build Phases → Link Binary With Libraries).
6. Enable Bluetooth: Signing & Capabilities → add "Background Modes" → check "Uses Bluetooth LE accessories" (and "Acts as a Bluetooth LE accessory" once the transport layer is doing peripheral-mode advertising). Add `NSBluetoothAlwaysUsageDescription` to Info.plist with a real user-facing string — iOS refuses to run without it.

## What's here now

- `GhostNet/GhostNetApp.swift` — app entry point.
- `GhostNet/ContentView.swift` — the Phase 1 vertical-slice screen: shows this device's identity, lets you create a text object, lists the local feed. No networking yet — it only exercises the Rust core directly, to prove the FFI boundary works before BLE is wired in.
- `GhostNet/GhostNetCoreBridge.swift` — thin Swift wrapper around the (not-yet-generated) UniFFI bindings. Written against the API shape `ghostnet-core` actually exports, so it should need minimal changes once real bindings exist — but it has never been compiled against them, since they don't exist yet in this repo.
- `Transport/GhostNetTransport.swift` — protocol definition only, modeled on bitchat's `Transport.swift` shape (see `docs/bitchat-lift-plan.md`). No BLE implementation yet — `MockTransport` is a placeholder that does nothing, purely so the app compiles before the real bitchat-derived transport exists.

## Milestone-1 acceptance criteria (from CLAUDE.md)

BLE discovery → Rust core validates/stores an object → SQLite → SwiftUI renders it, on a real iPhone, with internet/cellular off. This scaffold gets you to "SwiftUI renders it" using locally-created objects only; the BLE half is the next piece of work (see `docs/bitchat-lift-plan.md`).
