# GhostNet

An ephemeral, decentralized social platform formed by physical crowds. See `docs/GhostNet_Concept.md` for the product thesis and `docs/GhostNet_Implementation.md` for the technical plan.

**Status:** iOS-only. Milestones 1 (Rust core + SwiftUI shell, local create/persist) and 2 (single-hop BLE object exchange) are both done and verified on real hardware (iPhone + iPad). Next up is Milestone 2.5 (Noise Protocol encryption for the BLE link, deferred from Milestone 2's scope). See `docs/first-claude-code-task.md` for the original Milestone 1 task framing (now historical) and `docs/bitchat-lift-plan.md` for how Milestone 2 actually went, including its 2026-08-17 addendum.

## Layout

```
ghostnet/
├── CLAUDE.md                      # agent operating instructions — read this first
├── crates/ghostnet-core/          # shared Rust core: objects, identity, TTL, SQLite — builds, tests pass
├── apps/ios/                      # SwiftUI shell + BLE transport (single-hop, no Noise yet)
├── docs/                          # concept + implementation docs, bitchat lift plan, first task
├── protocol/spec/                 # wire format notes (placeholder)
├── tools/                         # ghost-inspector, network-simulator (not started)
├── tests/scenarios/                # split/merge, expiry, creator-leaves-media-remains (not started)
└── scripts/build-ios-xcframework.sh  # cross-compile + packaging script, verified working
```

## Why Rust + Swift, why iOS-only for now

`ghostnet-core` (Rust) owns the semantics that must behave identically across platforms eventually — object model, signing/verification, TTL, local feed, sync. Native Swift owns CoreBluetooth, permissions, lifecycle, and UI. iOS ships first; Android later is "add Kotlin bindings + a native UI," not a rewrite, because the hard logic already lives in Rust. Full reasoning in `docs/GhostNet_Implementation.md` §1–5.

## Why bitchat matters here

The BLE mesh transport is the single hardest and riskiest part of this project (concept doc §17). [bitchat](https://github.com/permissionlesstech/bitchat) (public domain, Unlicense) already ships a mature, tested BLE mesh stack — discovery, multi-hop relay, fragmentation, Noise Protocol encryption, and file transfer — on the App Store today. Rather than re-deriving that from a networking spike, the plan is to adapt specific pieces of it. See `docs/bitchat-lift-plan.md` for exactly what to reuse, what to study-then-rewrite, and what to ignore.

## Getting started (fresh clone)

1. Read `CLAUDE.md`.
2. `cd crates/ghostnet-core && cargo build && cargo test` — should pass as-is; see that crate's README for a version-alignment snag that's possible on a future `cargo update` even though it didn't occur on the last verified run.
3. `./scripts/build-ios-xcframework.sh` from the repo root, then `cd apps/ios && xcodegen generate` — the `.xcframework` is a ~60MB build artifact and isn't committed, so this step is needed on every fresh clone. See `apps/ios/README.md`.
4. Open `apps/ios/GhostNet.xcodeproj`, or build/test headlessly per that same README.
