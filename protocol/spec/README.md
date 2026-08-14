# protocol/spec

Placeholder. Once `ghostnet-core`'s object model stabilizes past Phase 1, this should hold: the CBOR wire format for `SignedObjectRecord` with a versioned schema description, example fixtures (valid objects, tampered objects, expired objects) shared between Rust tests and any future non-Rust client, and the peer announce/inventory-exchange format referenced in `docs/GhostNet_Implementation.md` §9.

Nothing here yet — `crates/ghostnet-core/src/lib.rs` is the current source of truth for the object format.
