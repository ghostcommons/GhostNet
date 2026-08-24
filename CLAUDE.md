# GhostNet — agent operating instructions

Read `docs/GhostNet_Concept.md` and `docs/GhostNet_Implementation.md` before making any architectural decision. They are the product/engineering spec, not background reading.

## Current phase

**Apple platforms (iOS + macOS), Phase 3 (text social layer).** One shared Swift codebase, two native targets — not a duplicate app, see `apps/apple/README.md` — structured after bitchat's own multi-target layout. No Android work yet. No Rust cross-compilation for Android yet.

Phase 1 (core skeleton: Rust core validates/stores an object → SQLite → SwiftUI renders it) and Phase 2 (BLE discovery → real-device object exchange, single-hop, no relay, Noise-encrypted) are both done — verified on real hardware (Phase 1: 2026-08-14; Phase 2: 2026-08-17, iPhone + iPad, including the Noise encryption pass). macOS support (full feature parity through Milestone 6, on the same shared codebase) landed 2026-08-23. See `README.md` and `apps/apple/README.md` for current, maintained status — don't rely on this file for milestone tracking, it goes stale.

The current goal is Phase 3, per `docs/GhostNet_Implementation.md`'s phase table: posts, comments, reactions, ephemeral pseudonyms, TTL, local feed. Not media, not multi-hop relay yet.

## Non-negotiable invariants

- No central server or internet dependency for core operation. Ever, for the core loop.
- Do not add Firebase, Supabase, AWS, or any hosted backend to solve a sync problem. If sync seems to require one, that's a design bug — stop and reconsider.
- Do not invent cryptography. Use audited crates (`ed25519-dalek`, and later the Noise Protocol via a proven implementation) only.
- Social objects are signed and immutable. Never model a post as a mutable server-style row. A reaction is a new object referencing another object, not an update.
- `ghostnet-core` (Rust) owns: object model, canonical serialization, signing/verification, SQLite persistence, TTL/expiry, local feed ranking, sync/dedup logic. It must behave identically regardless of which platform calls it.
- Native Swift owns: CoreBluetooth, permissions, app lifecycle, camera/media capture, UI. It should get "dumb" — call into Rust, render what comes back.
- The feed must be allowed to end. Never add a global recommendation feed or infinite scroll as a "quick fix" for an empty local feed. An empty feed is correct behavior, not a bug.
- Content expires by default. Persistence is opt-in (TTL, pinning), not the default assumption.
- Keep the wire/object format versioned from the very first commit (`protocol_version` field), even though there's only one client right now.

## Working style

1. State the milestone's acceptance criteria before writing code for it.
2. Small vertical slices. Do not build the whole app in one pass.
3. Add tests with every change to `ghostnet-core`. No exceptions — this crate is the part that must be correct on both platforms eventually.
4. Do not trust compilation as evidence anything works. BLE/networking claims need a real-device test; note in the PR/commit what was actually run and observed.
5. Document platform limitations and failed experiments in `docs/` rather than silently working around them.
6. When adapting code from `bitchat` (see `docs/bitchat-lift-plan.md`), keep attribution comments pointing at the source file and commit, and strip anything bitchat-specific (Nostr fallback, Cashu tokens, nicknames/favorites, groups, boards, voice) rather than carrying it along unused.

