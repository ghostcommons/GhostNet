# GhostNet

> Walk into a crowd. Open GhostNet. The people physically around you are the network.

GhostNet is an open-source, infrastructureless social platform where temporary communities form from physical co-presence. There's no server behind the core experience: nearby devices discover each other over Bluetooth and collectively become the social graph, the content storage, the distribution layer, and the feed — for whatever place or crowd you're actually standing in.

## What makes this different from "just another decentralized app"

Plenty of apps are decentralized or offline-capable. GhostNet's actual bet is narrower and stranger: **physical co-presence and changing crowd topology are the primary social organizing mechanism**, not an implementation detail bolted onto a normal feed. A **Ghost** is a temporary social environment inferred from whoever's currently nearby and reachable — a concert crowd, a conference, a train car, a campus quad. Walk in, and you see what's local. Walk out, and it stops following you live. When crowds split, Ghosts can split; when crowds merge, Ghosts can merge; when people move, they can physically carry information from one Ghost into another — not through a server, but the same way a rumor spreads through a room.

That last part is deliberate, not a limitation. Most social platforms are built around effectively infinite content and a feed that never really ends. GhostNet is finite by design: a Ghost can be "caught up," content expires on a schedule nobody can quietly override, and there's no global recommendation feed importing unrelated content just to keep someone scrolling. Popularity can make something travel farther — replicate across hundreds of nearby devices, get carried out of the Ghost it was born in — but popularity can never make it live longer than its own signed expiration time. Disappearance is a feature, not a bug to route around. (Concept doc §7.6 formalizes exactly how content is allowed to cross Ghost boundaries — cached/carried/propagated are independent from visible-in-the-current-feed — without that turning into a global feed through the back door.)

No mandatory central account, no persistent public profile by default — identity is contextual (a pseudonym within a Ghost, not a permanent handle), and continuity across encounters is something two people can deliberately choose ("Remember each other"), not something the platform assumes for you. It's not a decentralized Instagram clone, not blockchain-based, and not permanently tied to Bluetooth specifically — Bluetooth is just the transport that gets a working local-first mesh furthest today.

Full product thesis: [`docs/GhostNet_Concept.md`](docs/GhostNet_Concept.md). Full engineering plan: [`docs/GhostNet_Implementation.md`](docs/GhostNet_Implementation.md).

## Status

Apple platforms (iOS + macOS) — one shared Swift codebase, two native targets, structured after bitchat's own multi-target layout (see `apps/apple/README.md`). No Android work yet.

- **Phase 1 — Core skeleton**: done, verified 2026-08-14. Rust core validates and stores a signed object → SQLite → SwiftUI renders it.
- **Phase 2 — BLE object exchange**: done, verified 2026-08-17 on real hardware (iPhone + iPad, cellular/Wi-Fi off). Single-hop peer discovery and object exchange over CoreBluetooth.
- **Phase 2.5 — Noise Protocol encryption**: done, verified 2026-08-17 on the same hardware. Every BLE link is now Noise-XX encrypted; confirmed on-device (not just via unit tests) that the wire bytes are actually ciphertext, not plaintext CBOR.
- **Phase 3 — Text social layer** (posts, comments, reactions, ephemeral pseudonyms, TTL, local feed): in progress.
  - Object references + mandatory, bounded TTL — done 2026-08-18. Every object must now expire (no "no expiry" option anywhere in the API), TTL is capped per object type, replication can never reset or extend an object's lifetime, and a comment/reaction's TTL is clamped to its parent's remaining lifetime. Formalized in [`docs/carry-ttl-scope-semantics.md`](docs/carry-ttl-scope-semantics.md); the compose flow has a TTL preset picker (1h / 24h / 7d) instead of a hardcoded default.
  - Comments + threaded local feed — done 2026-08-18, verified 2026-08-19 on real hardware (iPhone + iPad): top-level replies, nested (depth 1+) replies, and cross-device threading all confirmed correct on both devices. `feed()` now returns each post with its replies already threaded (depth-first, cycle-guarded, capped at 64 levels deep) instead of a flat object list; the compose flow has a reply box on the post and on every individual comment. Not covered by that test: a reply arriving over BLE before its parent does — the parent was created first in the test run, so that ordering case is still only proven by `feed_hides_orphaned_comment_until_parent_ingested` (Rust unit test), not on real hardware.
  - Reactions + un-react — done 2026-08-19, verified on real hardware (iPhone + iPad): react and un-react confirmed working on posts, comments, and nested replies, tally updating correctly on both devices. Along the way, fixed a real ordering bug — a reaction and its own retraction created in the same wall-clock second (the toggle UI's normal fast tap-tap path, and `now_unix()` only has whole-second resolution) could tie and resolve unpredictably; now resolved structurally, since a retraction is always causally at or after the reaction it targets. See `crates/ghostnet-core/README.md` for the retraction rules (same-author, exact-TTL-match) and the residual limitation (unrelated events tying is still an arbitrary-but-deterministic tiebreak, not fully solved).
  - Ghost membership (join/switch/leave) — done 2026-08-19, build+test verified; not yet run on real hardware. `join_ghost`/`leave_ghost`/`is_member` gate `feed()`/`create_object()` with a `NotMember` error; leaving touches only membership state, never cached objects or their TTLs. Three hardcoded Ghosts (Concert/Train/Campus, no physical detection yet) in the compose UI's picker; the app auto-joins the first one on launch rather than starting in a null state, matching the concept doc's own "open GhostNet → you immediately see what's local" framing.
  - Not yet built: multi-hop relay and real per-Ghost pseudonym rotation.
- **macOS platform support** (permanent, not a one-off testing build) — done 2026-08-23. `apps/ios/` renamed to `apps/apple/`; one shared codebase, two Xcode targets (`GhostNet` for iOS, `GhostNet-macOS` for macOS), matching bitchat's own structure rather than a duplicated app. Full feature parity through Milestone 6 — the Swift source needed zero platform-conditional changes at all (confirmed by grep: nothing in this codebase ever touched `UIKit`/`UIApplication`/iOS background-lifecycle APIs, unlike bitchat's much more mature BLE code), and the macOS build succeeded on the first try. `ghostnet-core` needed zero changes — already platform-agnostic Rust; `scripts/build-xcframework.sh` (renamed from `build-ios-xcframework.sh`) now folds an `aarch64-apple-darwin` slice into the same XCFramework alongside the two iOS slices. Verified: macOS app builds and the `GhostNetTests-macOS` unit test target passes 65/65 (identical shared test source to iOS). Real-hardware verified 2026-08-24: the Mac app runs standalone, and Mac↔iPhone BLE discovery plus Noise-encrypted object exchange both work — see `apps/apple/README.md` for exactly what's confirmed vs. still open (Mac↔iPad specifically untested; join/leave/switch across the Mac↔iPhone link specifically not yet confirmed), including an iOS-Simulator test-launch tooling issue hit during this milestone that's an Xcode/xcodebuild quirk unrelated to GhostNet's own code (see that README for details).

See [`apps/apple/README.md`](apps/apple/README.md) for exactly what's implemented file-by-file and what each milestone's real-device test did and didn't cover, and [`crates/ghostnet-core/README.md`](crates/ghostnet-core/README.md) for the Rust core specifically. `docs/first-claude-code-task.md` has the original Milestone 1 task framing (now historical); `docs/bitchat-lift-plan.md` tracks how each BLE-related milestone actually went against that plan, including its addenda.

## Layout

```
ghostnet/
├── CLAUDE.md                      # agent operating instructions — read this first
├── crates/ghostnet-core/          # shared Rust core: objects, identity, TTL, SQLite — builds, tests pass
├── apps/apple/                    # SwiftUI shell + BLE transport, one codebase / two targets (iOS + macOS)
├── docs/                          # concept + implementation docs, carry/TTL/scope semantics, bitchat lift plan, first task
├── protocol/spec/                 # wire format notes (placeholder)
├── tools/                         # ghost-inspector, network-simulator (not started)
├── tests/scenarios/                # split/merge, expiry, creator-leaves-media-remains (not started)
└── scripts/build-xcframework.sh   # cross-compile (iOS + macOS) + packaging script, verified working
```

## Why Rust + Swift, why Apple platforms first

`ghostnet-core` (Rust) owns the semantics that must behave identically across platforms eventually — object model, signing/verification, TTL, local feed, sync. Native Swift owns CoreBluetooth, permissions, lifecycle, and UI, shared as one codebase across iOS and macOS the same way bitchat structures its own multi-platform app — not a rewrite per platform. Android later is "add Kotlin bindings + a native UI," not a rewrite either, because the hard logic already lives in Rust. Full reasoning in `docs/GhostNet_Implementation.md` §1–5.

## Why bitchat matters here

The BLE mesh transport is the single hardest and riskiest part of this project (concept doc §17). [bitchat](https://github.com/permissionlesstech/bitchat) (public domain, Unlicense) already ships a mature, tested BLE mesh stack — discovery, multi-hop relay, fragmentation, Noise Protocol encryption, and file transfer — on the App Store today. Rather than re-deriving that from a networking spike, the plan is to adapt specific pieces of it. See `docs/bitchat-lift-plan.md` for exactly what to reuse, what to study-then-rewrite, and what to ignore.

## Getting started (fresh clone)

1. Read `CLAUDE.md`.
2. `cd crates/ghostnet-core && cargo build && cargo test` — should pass as-is; see that crate's README for a version-alignment snag that's possible on a future `cargo update` even though it didn't occur on the last verified run.
3. `./scripts/build-xcframework.sh` from the repo root, then `cd apps/apple && xcodegen generate` — the `.xcframework` (now with iOS device + iOS simulator + macOS slices) is a build artifact and isn't committed, so this step is needed on every fresh clone. See `apps/apple/README.md`.
4. Open `apps/apple/GhostNet.xcodeproj`, or build/test headlessly per that same README — it now has both a `GhostNet` (iOS) and a `GhostNet-macOS` scheme.
