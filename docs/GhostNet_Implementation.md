# GhostNet — Implementation Architecture & Technology Stack (v0.1, carried into repo)

> Goal: build GhostNet as a real local-first, infrastructureless social platform — not as a conventional social app with a decentralized feature bolted on.

This document translates the GhostNet product concept into an initial implementation strategy. It is intentionally opinionated but not immutable. The first engineering priority is validating reliable peer discovery, local high-bandwidth transfer, synchronization, and real-device behavior before investing heavily in polished social UI.

## 1. Architectural invariants

- Core GhostNet operation must not require a central server or internet connection.
- Physical co-presence and peer connectivity are first-class inputs to the product.
- Transport must be abstracted; GhostNet must not equal Bluetooth, Wi-Fi Aware, or any single networking API.
- The shared protocol/runtime owns GhostNet semantics; native mobile apps should not independently reinvent them.
- Social objects should be signed, immutable events wherever practical.
- Media should be content-addressed, verified, cached selectively, and transferred progressively.
- Feed generation and ranking should run locally on the user's device.
- The feed must be allowed to end. Do not introduce an infinite global recommendation feed.
- Ghosts and content may expire or disappear. Persistence is not automatically the default.
- Optional relays or internet transports may be added later, but must not become required infrastructure.
- Do not solve core synchronization problems by silently introducing Firebase, Supabase, AWS, or another central backend.
- Use established cryptographic primitives and libraries; never invent custom cryptography.

## 2. Recommended technology stack

| Layer | Choice | Reason |
|---|---|---|
| Apple applications (iOS + macOS) | Swift + SwiftUI, one shared codebase / two native targets (`apps/apple/`, bitchat-style) | Maximum access to Apple peer-networking, lifecycle, media, background APIs; macOS reached full feature parity 2026-08-23 |
| Android application | Kotlin + Jetpack Compose | Native control of Android Wi-Fi/Bluetooth/networking and media APIs (later) |
| Shared protocol/runtime | Rust | Single implementation of objects, sync, identity, replication, ranking, Ghost logic, crypto-facing logic |
| Rust bindings | UniFFI | Expose a stable shared core to Swift (and later Kotlin) |
| Local metadata | SQLite | Reliable local persistence with mature mobile support |
| Media storage | Content-addressed filesystem | Keep large images/video/chunks out of SQLite; identify content by hash |
| Wire encoding | CBOR | Compact binary representation for peer exchange; explicit schema/versioning |
| Discovery/control | Native BLE and/or peer-discovery adapters | Small advertisements/control messages, not bulk video |
| High-bandwidth peer transport | Wi-Fi Aware / native local P2P where supported | Images and video need substantially more bandwidth than BLE |
| Images | Native platform image APIs | Thumbnail/preview generation and efficient decoding |
| Video | AVFoundation/VideoToolbox (iOS) | GhostNet-friendly derivatives and chunks, created locally (later milestone) |
| CI | GitHub Actions | Rust tests, linting, protocol tests, mobile build checks |
| Backend | None for core MVP | A central backend would obscure whether the actual decentralized architecture works |

## 3. High-level architecture

```
┌─────────────────────────────────────────────┐
│               GhostNet Apps                 │
│  iOS + macOS: SwiftUI  (Android: Compose, later) │
├─────────────────────────────────────────────┤
│             Native Platform Layer            │
│ discovery • permissions • lifecycle • media  │
├─────────────────────────────────────────────┤
│             Shared Rust Core                 │
│ ghosts • objects • identity • sync • cache   │
│ ranking • TTL • trust • replication policy   │
├─────────────────────────────────────────────┤
│          Local Persistence / Media           │
│       SQLite + content-addressed files       │
├─────────────────────────────────────────────┤
│             Transport Adapters                │
│ BLE • Wi-Fi Aware • LAN • optional relay      │
└─────────────────────────────────────────────┘
```

## 4. Repository layout (this repo)

```
ghostnet/
├── apps/
│   └── apple/               # one Xcode project, two native targets (iOS + macOS), shared Swift sources
├── crates/
│   └── ghostnet-core/       # object model, identity, sync, TTL, ranking, SQLite, UniFFI exports
├── protocol/
│   └── spec/                # wire format notes, fixtures
├── tools/                   # ghost-inspector, network-simulator (later)
├── tests/
│   └── scenarios/           # split/merge, expiry, creator-leaves-media-remains, etc.
└── docs/                    # this document, concept doc, bitchat lift plan
```

Android (`apps/android/`) and a second `ghostnet-transport` crate are deliberately not scaffolded yet — Apple platforms (iOS + macOS) only for now, per current milestone.

## 5–9. Rust core, native layer, object model, storage, sync

See `crates/ghostnet-core/README.md` and `crates/ghostnet-core/src/lib.rs` for the object model, signing, SQLite storage, and TTL logic described in the original spec — builds, tests pass, and as of Milestone 2 has been exercised over a real BLE link between two physical devices (see `docs/bitchat-lift-plan.md`). Full peer synchronization (inventory exchange, prioritized object transfer, anti-entropy) is not implemented yet — the single-hop object exchange proven in Milestone 2 is not the same as that reconciliation logic, which is still Phase 5+.

## 10–13. Transport, networking spike, image/video pipeline

Superseded for the current milestone by the decision to adapt bitchat's BLE mesh stack rather than write a transport spike from scratch — see `docs/bitchat-lift-plan.md`. The image/video content-addressing pipeline described in the concept doc is not yet implemented; it's downstream of a working transport + object store.

## 14. Identity and cryptography

- Generate cryptographic identity material locally (Ed25519, via `ed25519-dalek`).
- Keep private keys device-side.
- Sign authored objects; verify signatures before accepting authorship claims.
- Ephemeral Ghost identities by default; deliberate persistent/remembered identity exchange later.
- No home-grown cryptography — reuse audited primitives (as bitchat does with the Noise Protocol for its BLE sessions).

## 15. Local feed engine

No `GET /feed` endpoint. Feed candidates come from the local object store → eligible objects for current Ghost → local moderation/block filters → ranking function → feed modes → end of feed. Implemented today: chronological feed per Ghost scope with TTL filtering (`GhostNetCore.feed()`). Ranking beyond recency is not implemented yet.

## 16–22. Ghost lifecycle, moderation, testing, phases

Unchanged from the original spec — not re-derived here. See the phase table below, adjusted for the Apple-platforms-first decision (iOS + macOS, Android later).

| Phase | Exit condition |
|---|---|
| Phase 0 — Transport decision | Adapt bitchat's BLE mesh stack instead of a from-scratch spike (see lift plan) — done |
| Phase 1 — Core skeleton | Rust object model, identity, SQLite, UniFFI bindings, minimal SwiftUI shell that can create/ingest/list objects — done, verified 2026-08-14 |
| Phase 2 — One Ghost | BLE-discovered peers exchange objects through the Rust core on real iPhones — done, verified 2026-08-17 on iPhone+iPad (single-hop, no Noise encryption yet) |
| Phase 2.5 — Encrypted links | Noise Protocol sessions over the Milestone 2 BLE transport, deferred from Milestone 2's scope — done, verified 2026-08-17 on iPhone+iPad |
| Phase 3 — Text social layer | Posts, comments, reactions, ephemeral pseudonyms, TTL, local feed — in progress; object references + mandatory/bounded TTL, comments + threaded local feed, and reactions + un-react all done and verified on real hardware (2026-08-18–19); Ghost membership (join/switch/leave, a prerequisite for real per-Ghost pseudonyms) done 2026-08-19, build+test verified, not yet on real hardware; ephemeral pseudonyms/relay not yet built. See README.md for current milestone-by-milestone status |
| Phase 4 — Images | Thumbnail + preview manifests, peer retrieval, caching |
| Phase 5 — Reconciliation | Split devices into groups, reunite, reconcile |
| Phase 6+ | Video, real Ghost split/merge behavior, product polish, Android |

## 23. Coding-agent operating instructions

See root `CLAUDE.md` — kept there rather than duplicated here so it stays the single source of truth for agent sessions.
