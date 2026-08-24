# ghostnet-core

The shared Rust core: signed object model, Ed25519 identity, SQLite persistence, TTL/expiry, local feed query. Exposed to Swift via UniFFI proc-macros (no `.udl` file — see `src/lib.rs`).

## Status: builds and tests pass

Verified on 2026-08-14 (macOS, rustc 1.97.1 / cargo 1.97.1): `cargo build` and `cargo test` both succeed as-is, and the `ed25519-dalek`/`rand_core` version snag described below did not occur with the dependency versions Cargo resolved on that run — flagging it in case a future `cargo update` reintroduces it. Milestone 2 (2026-08-17) added the wire encode/decode functions below and 4 more tests; the object model itself has now been exercised over a real BLE link between two physical devices, not just in-process. Milestone 3 (2026-08-18, see `docs/carry-ttl-scope-semantics.md`) added object references — so a comment/reaction can point at what it's about — and made TTL mandatory and per-object-type bounded: no object can be created without an expiry, replication can never reset or extend one, and a child object's TTL is clamped to its parent's remaining lifetime. 14 more tests, including a simulated multi-hop relay asserting `expires_at` never changes in transit. Milestone 4 (2026-08-18) changed `feed()` to return each post with its comments already threaded (depth-first, cycle-guarded, capped at 64 levels) instead of a flat list — see "What's implemented" below. 7 more tests. Milestone 5 (2026-08-19) added reactions and un-react (`"reaction"`/`"retraction"` object types, same-author validation, exact-TTL-match for retractions, most-recent-event-wins tally aggregation — see "What's implemented"), including reactions on comments and nested replies, not just posts. Also fixed a real ordering bug found while building it: `now_unix()`'s whole-second resolution meant a reaction and its own retraction created in the same second — the toggle UI's normal fast tap-tap path — could tie, and the original tiebreak fell back to comparing content-hash ids lexically, unrelated to which event actually happened later. `effective_event_for_instance` now resolves that specific tie structurally (a retraction is always causally at or after its own target reaction); a residual tie between fully unrelated events still falls back to the arbitrary-but-deterministic id comparison, since there's no structural information to resolve it with. 13 more tests. Milestone 6 (2026-08-19) added Ghost membership — `join_ghost`/`leave_ghost`/`is_member`, gating the public `feed()`/`create_object()` with a `NotMember` error while `ingest_object` stays fully ungated — see "What's implemented". This gated essentially the whole prior test suite (every test that touches `feed()`/`create_object()` now needs to join first), so most of this milestone's diff is threading that through rather than new production logic. 6 new tests specific to membership itself.

```bash
cd crates/ghostnet-core
cargo build
cargo test   # 52 passed; 0 failed
```

### Possible snag on a future build

`ed25519-dalek` v2's `rand_core` dependency and the top-level `rand` crate's `rand_core` re-export don't always line up automatically depending on which patch versions Cargo resolves — `OsRng` from `rand::rngs::OsRng` needs to satisfy the `CryptoRngCore` bound `SigningKey::generate` expects. If `cargo build` complains about `OsRng` not implementing the right trait, either:

- pin `rand = "0.8.5"` explicitly, or
- switch to `ed25519_dalek::SigningKey::generate` with `rand_core::OsRng` (the `rand_core` crate directly, added as an explicit dependency) instead of `rand::rngs::OsRng`.

This is a common, well-documented version-alignment issue in the Rust crypto ecosystem, not a sign anything else is wrong.

## Generating Swift bindings

For ad hoc regeneration against a host build (this crate is a workspace member, so the `target/` dir is at the repo root, not under `crates/ghostnet-core/`):

```bash
cargo build --lib
cargo run --features=uniffi/cli --bin uniffi-bindgen generate \
  --library ../../target/debug/libghostnet_core.dylib \
  --language swift \
  --out-dir ../../apps/apple/Generated
```

(`.dylib` on macOS, `.so` on Linux — match whatever `cargo build` actually produced.) This generates `ghostnet_core.swift` plus a C header/modulemap that the Xcode project needs to import.

For the real device+simulator build, use `scripts/build-xcframework.sh` from the repo root instead — it cross-compiles for `aarch64-apple-ios`, `aarch64-apple-ios-sim`, and (since the macOS platform-support milestone, 2026-08-23) `aarch64-apple-darwin`, regenerates the bindings, and packages all three into `apps/apple/GhostNetCore.xcframework`. Verified working on 2026-08-14 (iOS slices) and 2026-08-23 (macOS slice); see the comment block at the top of that script for a header-search-path gotcha it works around (`module.modulemap` getting picked up twice and Clang erroring with "redefinition of module").

## What's implemented

- `GhostNetCore::new(db_path)` — opens/creates SQLite, loads or generates an Ed25519 identity.
- `create_object(object_type, ghost_scope, payload, ttl_seconds, references)` — builds a `SignedObjectRecord`, canonically CBOR-encodes it, hashes it (SHA-256) for the id, signs it, stores it. `ttl_seconds` is required and bounded per `object_type` (`max_ttl_seconds_for`, currently 7 days for post/comment/reaction). `references`, if set, must point at a locally known, unexpired object — the new object's TTL is then clamped to that parent's remaining lifetime, never allowed to extend it.
- `ingest_object(record)` — re-derives the hash and verifies the signature before ever storing or trusting a peer-supplied object. Rejects tampered or malformed objects, and objects whose TTL exceeds the ceiling for their claimed type, with an error; silently drops (returns `false` for) duplicates and already-expired objects, per the implementation doc's "expired/blocked/invalid objects are not blindly propagated."
- `feed(ghost_scope)` — chronological, TTL-filtered feed for a scope, returning `Vec<FeedPost>`: each top-level object (`references == None` — structural, not `object_type == "post"`, so a future top-level type isn't hardcoded out) paired with its comments already threaded (`CommentNode { comment, depth, reactions }`, depth-first, siblings ordered by `(created_at, id)`, cycle-guarded, capped at 64 levels — see `build_comment_thread`'s doc comment for why a reachable cycle is actually provably impossible given the single-parent-pointer data model, and why the guard is kept anyway) and its own reactions tallied (`ReactionTally`). A reaction/retraction can target a comment or nested reply the same way it targets a post — `CommentNode.reactions` is that specific comment's own tally, computed the same way as the post's. `FeedPost`/`CommentNode`/`ReactionTally` are read models only, never wire-encoded. No ranking beyond recency yet.
- `create_object("reaction", ...)` — references its target (post, comment, or reply); `create_object("retraction", ...)` — references the specific reaction it cancels, must be authored by that reaction's own author, must target something that's actually a `"reaction"`, and gets its `expires_at` forced to exactly match the target reaction's rather than the usual parent-clamp (see `create_object_at`'s doc comment for why an exact match, not just a shorter-or-equal clamp, is required for correctness). `feed()`'s tally treats the single most recent event per `(author, reaction_type)` as authoritative — see `tally_reactions`/`effective_event_for_instance`.
- `join_ghost(ghost_scope)` / `leave_ghost(ghost_scope)` / `is_member(ghost_scope)` — backed by a `ghost_memberships` table. `feed()` and `create_object()` both require current membership, returning `GhostNetError::NotMember` otherwise; `ingest_object` stays fully ungated (storage must never depend on membership — docs/carry-ttl-scope-semantics.md). `leave_ghost` touches only `ghost_memberships`, never `objects` — leaving isn't expiry, cached objects and their TTLs are unaffected. No `switch_ghost`; a switch is `leave_ghost` then `join_ghost`, composed by the caller.
- `purge_expired()` — deletes expired rows.
- `encode_object(record)` / `decode_object(bytes)` — CBOR wire framing of a full `SignedObjectRecord` for transport (e.g. BLE). Free functions, not `GhostNetCore` methods, since they don't touch the database or identity. Decoding is not validation — `ingest_object` still re-verifies the signature; see the transport-layer tests (`wire_encode_decode_roundtrips`, `decoded_wire_object_still_ingests_and_verifies`, `tampered_bytes_decode_but_fail_ingest`, `decode_object_rejects_garbage_bytes`).

## What's not implemented yet (deliberately — see CLAUDE.md, small vertical slices)

- Peer synchronization / inventory exchange (implementation doc §9) — this crate handles a single object at a time; the "which objects does peer X have that I don't" logic doesn't exist yet.
- Media manifests / chunking (concept doc §5).
- Ranking beyond recency (concept doc §9).
- Blocking, muting, rate limits (concept doc §15).
- Ghost split/merge logic (concept doc §3, implementation doc §16) — membership itself exists now (`join_ghost`/`leave_ghost`/`is_member`), but there's no concept of Ghosts splitting/merging/reconciling as crowds physically move; `ghost_scope` is still just a caller-provided string with no discovery or lifecycle of its own.
