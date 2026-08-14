# GhostNet

An ephemeral, decentralized social platform formed by physical crowds. See `docs/GhostNet_Concept.md` for the product thesis and `docs/GhostNet_Implementation.md` for the technical plan.

**Status:** Phase 1 scaffold, iOS-only. Nothing in this repo has been compiled or run yet — it was written in a sandbox without a Rust toolchain or Xcode. See `docs/first-claude-code-task.md` for what to do first.

## Layout

```
ghostnet/
├── CLAUDE.md                      # agent operating instructions — read this first
├── crates/ghostnet-core/          # shared Rust core: objects, identity, TTL, SQLite (untested)
├── apps/ios/                      # SwiftUI shell + transport protocol (untested, no .xcodeproj yet)
├── docs/                          # concept + implementation docs, bitchat lift plan, first task
├── protocol/spec/                 # wire format notes (placeholder)
├── tools/                         # ghost-inspector, network-simulator (not started)
├── tests/scenarios/                # split/merge, expiry, creator-leaves-media-remains (not started)
└── scripts/build-ios-xcframework.sh  # unverified cross-compile + packaging script
```

## Why Rust + Swift, why iOS-only for now

`ghostnet-core` (Rust) owns the semantics that must behave identically across platforms eventually — object model, signing/verification, TTL, local feed, sync. Native Swift owns CoreBluetooth, permissions, lifecycle, and UI. iOS ships first; Android later is "add Kotlin bindings + a native UI," not a rewrite, because the hard logic already lives in Rust. Full reasoning in `docs/GhostNet_Implementation.md` §1–5.

## Why bitchat matters here

The BLE mesh transport is the single hardest and riskiest part of this project (concept doc §17). [bitchat](https://github.com/permissionlesstech/bitchat) (public domain, Unlicense) already ships a mature, tested BLE mesh stack — discovery, multi-hop relay, fragmentation, Noise Protocol encryption, and file transfer — on the App Store today. Rather than re-deriving that from a networking spike, the plan is to adapt specific pieces of it. See `docs/bitchat-lift-plan.md` for exactly what to reuse, what to study-then-rewrite, and what to ignore.

## Getting started

1. Read `CLAUDE.md`.
2. `cd crates/ghostnet-core && cargo build && cargo test` — this is genuinely the first thing that needs to happen; see that crate's README for the one dependency snag to expect.
3. Follow `apps/ios/README.md` to create the Xcode project and wire in the generated bindings.
4. Hand `docs/first-claude-code-task.md` to Claude Code.
