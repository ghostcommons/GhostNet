//! ghostnet-core: the portable semantics of GhostNet.
//!
//! Owns: signed immutable object model, canonical serialization, Ed25519
//! identity/signing, SQLite persistence, TTL/expiry, and the local feed
//! query. Deliberately does NOT own: transport (BLE/Wi-Fi/etc — that's the
//! native platform layer's job), UI, or anything platform-specific.
//!
//! Exposed to Swift (and later Kotlin) via UniFFI proc-macros — see
//! `uniffi-bindgen.rs` and `../../docs/GhostNet_Implementation.md`.
//!
//! Builds and tests pass (verified 2026-08-14, see README.md), and as of
//! Milestone 2 the object model + wire encoding have been exercised over a
//! real BLE link between two physical iOS devices, not just in-process
//! (see `apps/apple/Transport/GhostNetBLETransport.swift` and
//! `docs/bitchat-lift-plan.md`).
//!
//! Milestone 3 (see `docs/carry-ttl-scope-semantics.md`) added object
//! references (so a comment/reaction can point at what it's about) and
//! made TTL mandatory and bounded: every object must expire, "no expiry"
//! is no longer representable, and a child object's TTL is clamped to its
//! parent's remaining lifetime at creation time. `PROTOCOL_VERSION` bumped
//! to 2 because `references` and the now-required `expires_at` are both
//! part of the signed canonical fields.
//!
//! Milestone 4 changed `feed()`'s return shape from a flat list to
//! `Vec<FeedPost>` — each post with its comments already threaded.
//! `FeedPost`/`CommentNode`/`ReactionTally` are read models only, never
//! wire-encoded, so their shape can keep evolving without another
//! `PROTOCOL_VERSION` bump — only `SignedObjectRecord` is sent over the
//! wire.
//!
//! Milestone 5 added reactions and un-react. A `"reaction"` object
//! references its target the same way a comment does — a post, but also a
//! comment or nested reply, since the parent-exists/unexpired rule was
//! never post-specific; `CommentNode.reactions` and `FeedPost.reactions`
//! are each that node's own tally. A `"retraction"` object references the
//! specific reaction it cancels, and is special-cased in
//! `create_object_at`: it must be authored by the same identity as the
//! reaction it targets (checked at creation time — an honest client won't
//! let you retract someone else's reaction, though `ingest_object` will
//! still store a forged one from a peer, same as it stores anything else
//! validly signed; the mismatch is instead caught at aggregation time in
//! `feed()`), its target must actually be a `"reaction"`, and its TTL is
//! forced to *exactly* match the target reaction's `expires_at` rather
//! than the usual `min(requested, parent)` clamp — a shorter-lived
//! retraction could otherwise itself expire before the reaction it cancels
//! does, letting the reaction reappear in the tally for whatever time
//! remained. `feed()`'s tally aggregation treats the single most recent
//! event per `(author, reaction_type)` as authoritative, not a running
//! add/remove count, so react → retract → react again correctly ends up
//! counted. Ordering ties (`now_unix()` has whole-second resolution, and a
//! toggle button's fast react/un-react tap is exactly the case that hits
//! it) are resolved structurally where possible — a retraction is causally
//! guaranteed to be at least as recent as its own target reaction, tie or
//! not, see `effective_event_for_instance` — and fall back to a
//! deterministic but arbitrary `(created_at, id)` comparison only between
//! genuinely unrelated events, which has no structural resolution
//! available.
//!
//! Milestone 6 added Ghost membership: `join_ghost`/`leave_ghost`/
//! `is_member`, backed by a new `ghost_memberships` table, gate the
//! *public* `feed()` and `create_object()` with a `GhostNetError::NotMember`
//! error — but not `create_object_at` (the internal, `now`-injectable test
//! seam) and not `ingest_object`, which stays fully ungated by membership
//! on purpose: storage must never depend on membership
//! (docs/carry-ttl-scope-semantics.md's storage/propagation/visibility
//! independence). `leave_ghost` touches only `ghost_memberships`, never
//! `objects` — leaving a Ghost is not the same as an object expiring, and
//! cached objects/their TTLs are completely unaffected by it. There's no
//! `switch_ghost` primitive; switching is `leave_ghost` then `join_ghost`,
//! composed by the caller (`ContentView.swift`'s picker `onChange`).

uniffi::setup_scaffolding!();

use rand::rngs::OsRng;
use ed25519_dalek::{Signature, Signer, SigningKey, Verifier, VerifyingKey};
use rusqlite::{Connection, OptionalExtension};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex};
use std::time::{SystemTime, UNIX_EPOCH};

/// Bump whenever the wire/object format changes in a way older clients
/// can't parse. Keep this even though there's only one client today —
/// see CLAUDE.md invariant on versioning from commit one.
pub const PROTOCOL_VERSION: u32 = 2;

/// Every object must expire — see docs/carry-ttl-scope-semantics.md's
/// "TTL is absolute and never resets" section. `ttl_seconds` below this is
/// rejected outright (an object can't be born already-dead).
const MIN_TTL_SECONDS: i64 = 1;

/// Default per-type ceiling — matches the design doc's suggested
/// `STANDARD_SOCIAL_MAX_TTL` (7 days), not its higher
/// `ABSOLUTE_PROTOCOL_MAX_TTL` (30 days) tier, which nothing currently
/// needs and isn't built here.
const DEFAULT_MAX_TTL_SECONDS: i64 = 7 * 24 * 60 * 60;

/// Per-object-type TTL ceiling, checked on both authoring
/// (`create_object`) and ingest. All three types in scope right now share
/// one value — the point of this being a lookup keyed by `object_type`,
/// rather than one flat constant, is that need/offer, poll, photo/video,
/// lost-and-found, and event-announcement can each get their own tighter
/// entry later (see docs/carry-ttl-scope-semantics.md's suggested ranges)
/// without changing the shape of this check. An object_type this function
/// doesn't recognize falls back to the default rather than being
/// rejected — keeps the protocol forward-compatible with a future object
/// type an older client doesn't know about yet, instead of hard-failing
/// on anything unfamiliar.
fn max_ttl_seconds_for(object_type: &str) -> i64 {
    match object_type {
        "post" | "comment" | "reaction" | "retraction" => DEFAULT_MAX_TTL_SECONDS,
        _ => DEFAULT_MAX_TTL_SECONDS,
    }
}

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum GhostNetError {
    #[error("storage error: {0}")]
    Storage(String),
    #[error("crypto error: {0}")]
    Crypto(String),
    #[error("invalid object: {0}")]
    InvalidObject(String),
    /// Returned by `feed()` and `create_object()` when the caller isn't
    /// currently a member of the given `ghost_scope` — see Milestone 6 /
    /// docs/carry-ttl-scope-semantics.md's storage/propagation/visibility
    /// split. Never returned by `ingest_object`, which stays ungated by
    /// membership on purpose: storage must never depend on membership.
    #[error("not a member of ghost: {0}")]
    NotMember(String),
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct Identity {
    pub public_key_hex: String,
}

/// A signed, immutable social object — the only unit of synchronization.
/// Never model a post as a mutable row: a reaction is a new object
/// referencing another object's id, not an update to it.
///
/// `Serialize`/`Deserialize` here are for the *wire* encoding
/// (`encode_object`/`decode_object` below) — the full record, including
/// `id`/`signature_hex`, as sent between peers over a transport like BLE.
/// Distinct from `CanonicalFields`, which excludes `id`/`signature_hex`
/// because those are derived from it, not inputs to it.
#[derive(Debug, Clone, Serialize, Deserialize, uniffi::Record)]
pub struct SignedObjectRecord {
    pub id: String,
    pub object_type: String,
    pub author_public_key_hex: String,
    pub created_at: i64,
    pub expires_at: i64,
    pub ghost_scope: String,
    pub payload: String,
    pub signature_hex: String,
    /// The `id` of the object this one is about — a comment's parent
    /// post, a reaction's target, a retraction's target reaction. `None`
    /// for top-level objects like posts. Signed (part of
    /// `CanonicalFields`), so a relay can't reattach a comment to a
    /// different post without invalidating the signature. Not validated
    /// for existence on ingest — a comment may legitimately arrive before
    /// its post over BLE; that's a local-authoring-time check only, see
    /// `GhostNetCore::create_object`.
    pub references: Option<String>,
}

/// Fields that are actually signed and hashed. `id` and `signature_hex` are
/// derived from this, not part of it — including them would be circular.
#[derive(Serialize)]
struct CanonicalFields<'a> {
    protocol_version: u32,
    object_type: &'a str,
    author_public_key_hex: &'a str,
    created_at: i64,
    expires_at: i64,
    ghost_scope: &'a str,
    payload: &'a str,
    references: Option<&'a str>,
}

/// Safety valve on comment-thread traversal, not a product limit — see
/// `build_comment_thread`'s doc comment for why a traversal cycle is
/// actually provably unreachable given today's data model, and why this
/// cap (and the visited-set below) are kept anyway.
const MAX_COMMENT_THREAD_DEPTH: u32 = 64;

/// One node in a threaded comment reply tree, pre-order flattened rather
/// than a recursive struct — UniFFI handles `Vec<Record>` cleanly across
/// the FFI boundary; a self-referential record is a needless risk this
/// doesn't need to take. `depth` is 0 for a direct reply to the post, 1
/// for a reply to a depth-0 comment, and so on — Swift renders indentation
/// from this rather than walking any tree itself. `reactions` is this
/// specific comment's own tally — a reaction can target a comment exactly
/// the way it targets a post (the parent-exists/unexpired rule from
/// Milestone 3 was never post-specific), so a reply can be reacted to too.
#[derive(Debug, Clone, uniffi::Record)]
pub struct CommentNode {
    pub comment: SignedObjectRecord,
    pub depth: u32,
    pub reactions: Vec<ReactionTally>,
}

/// Aggregated reaction count for one reaction type on a post or comment.
#[derive(Debug, Clone, uniffi::Record)]
pub struct ReactionTally {
    pub reaction_type: String,
    pub count: u32,
}

/// `feed()`'s per-post read model: the post itself, its comments already
/// threaded (each with its own reaction tally), its own reactions already
/// tallied. None of this is wire-encoded — see the module doc comment.
#[derive(Debug, Clone, uniffi::Record)]
pub struct FeedPost {
    pub post: SignedObjectRecord,
    pub comments: Vec<CommentNode>,
    pub reactions: Vec<ReactionTally>,
}

fn canonical_bytes(f: &CanonicalFields) -> Result<Vec<u8>, GhostNetError> {
    let mut buf = Vec::new();
    ciborium::ser::into_writer(f, &mut buf)
        .map_err(|e| GhostNetError::InvalidObject(format!("canonical encoding failed: {e}")))?;
    Ok(buf)
}

fn content_hash(bytes: &[u8]) -> String {
    let mut hasher = Sha256::new();
    hasher.update(bytes);
    hex::encode(hasher.finalize())
}

fn now_unix() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .expect("system clock before 1970")
        .as_secs() as i64
}

/// CBOR-encodes a full `SignedObjectRecord` (including `id`/`signature_hex`)
/// for transport between peers — e.g. over BLE. This is the wire format a
/// transport layer sends as opaque bytes; it does not itself validate
/// anything. Callers on the receiving end must still round-trip through
/// `decode_object` and `GhostNetCore::ingest_object`, which re-derives the
/// hash and verifies the signature before trusting the result — the
/// transport layer only moves bytes, per CLAUDE.md's platform-ownership
/// split.
#[uniffi::export]
pub fn encode_object(record: SignedObjectRecord) -> Result<Vec<u8>, GhostNetError> {
    let mut buf = Vec::new();
    ciborium::ser::into_writer(&record, &mut buf)
        .map_err(|e| GhostNetError::InvalidObject(format!("wire encoding failed: {e}")))?;
    Ok(buf)
}

/// Inverse of `encode_object`. Does not verify the signature or content
/// hash — malformed CBOR is rejected here, but a well-formed, tampered
/// record decodes successfully and is only caught by
/// `GhostNetCore::ingest_object`'s `verify_record` call. Never treat a
/// successful `decode_object` as validation.
#[uniffi::export]
pub fn decode_object(bytes: Vec<u8>) -> Result<SignedObjectRecord, GhostNetError> {
    ciborium::de::from_reader(bytes.as_slice())
        .map_err(|e| GhostNetError::InvalidObject(format!("wire decoding failed: {e}")))
}

/// The shared core. One instance per local SQLite database (in practice,
/// one per app install). Thread-safe via an internal mutex; UniFFI objects
/// are used from multiple threads on the Swift side.
#[derive(uniffi::Object)]
pub struct GhostNetCore {
    inner: Mutex<CoreState>,
}

struct CoreState {
    db: Connection,
    signing_key: SigningKey,
}

#[uniffi::export]
impl GhostNetCore {
    /// Opens (or creates) the local database at `db_path` and loads or
    /// generates the device's identity keypair.
    #[uniffi::constructor]
    pub fn new(db_path: String) -> Result<Arc<Self>, GhostNetError> {
        let db = Connection::open(&db_path).map_err(|e| GhostNetError::Storage(e.to_string()))?;
        db.execute_batch(
            "CREATE TABLE IF NOT EXISTS objects (
                id TEXT PRIMARY KEY,
                object_type TEXT NOT NULL,
                author_public_key_hex TEXT NOT NULL,
                created_at INTEGER NOT NULL,
                expires_at INTEGER NOT NULL,
                ghost_scope TEXT NOT NULL,
                payload TEXT NOT NULL,
                signature_hex TEXT NOT NULL,
                references_id TEXT
            );
            CREATE INDEX IF NOT EXISTS idx_objects_scope_created
                ON objects (ghost_scope, created_at DESC);
            CREATE TABLE IF NOT EXISTS identity (
                id INTEGER PRIMARY KEY CHECK (id = 0),
                signing_key_bytes BLOB NOT NULL
            );
            CREATE TABLE IF NOT EXISTS ghost_memberships (
                ghost_scope TEXT PRIMARY KEY,
                is_member INTEGER NOT NULL,
                updated_at INTEGER NOT NULL
            );",
        )
        .map_err(|e| GhostNetError::Storage(e.to_string()))?;

        // Best-effort migrations for local dev DBs created before
        // Milestone 3 — no real user data to protect yet (see CLAUDE.md
        // item 5), so these are deliberately best-effort rather than a
        // full migration framework. Both are no-ops against a database
        // already created with the current schema.
        let _ = db.execute("ALTER TABLE objects ADD COLUMN references_id TEXT", []);
        // Pre-Milestone-3 rows may have a NULL expires_at (TTL used to be
        // optional). expires_at is non-optional in Rust now, so a NULL
        // row would fail to deserialize out of query_map — clean those up
        // rather than let feed()/lookups error on legacy rows. Nothing
        // valid can have NULL here going forward.
        let _ = db.execute("DELETE FROM objects WHERE expires_at IS NULL", []);

        let signing_key = load_or_create_identity(&db)?;

        Ok(Arc::new(Self {
            inner: Mutex::new(CoreState { db, signing_key }),
        }))
    }

    /// This device's public identity. Ephemeral by default — GhostNet
    /// doesn't assume a persistent public profile (concept doc §8).
    pub fn identity(&self) -> Identity {
        let state = self.inner.lock().expect("core mutex poisoned");
        Identity {
            public_key_hex: hex::encode(state.signing_key.verifying_key().to_bytes()),
        }
    }

    /// Join a Ghost — required before `feed()` or `create_object()` will
    /// work for that scope. Manual for now (there's no physical Ghost
    /// detection yet), not a stand-in for real membership semantics later.
    pub fn join_ghost(&self, ghost_scope: String) -> Result<(), GhostNetError> {
        let state = self.inner.lock().expect("core mutex poisoned");
        set_membership(&state.db, &ghost_scope, true)
    }

    /// Leave a Ghost — ends live feed access, but touches only
    /// `ghost_memberships`, never `objects`. Leaving is not expiry:
    /// already-cached objects and their TTLs are completely unaffected
    /// (docs/carry-ttl-scope-semantics.md's "leaving a Ghost is not the
    /// same as object expiry"). There's no separate "switch" primitive —
    /// switching Ghosts is `leave_ghost` on the old scope followed by
    /// `join_ghost` on the new one, composed by the caller.
    pub fn leave_ghost(&self, ghost_scope: String) -> Result<(), GhostNetError> {
        let state = self.inner.lock().expect("core mutex poisoned");
        set_membership(&state.db, &ghost_scope, false)
    }

    /// Whether this device currently considers itself a member of
    /// `ghost_scope`. `false` for a scope that's never been joined at all,
    /// same as one explicitly left.
    pub fn is_member(&self, ghost_scope: String) -> bool {
        let state = self.inner.lock().expect("core mutex poisoned");
        is_member_of(&state.db, &ghost_scope)
    }

    /// Author, sign, and persist a new object locally.
    ///
    /// `ttl_seconds` is required and must be in
    /// `MIN_TTL_SECONDS..=max_ttl_seconds_for(&object_type)` — every
    /// object must expire, per docs/carry-ttl-scope-semantics.md; there is
    /// no "no expiry" option anywhere in this API.
    ///
    /// `references`, if set, must be the id of an object that exists
    /// locally and hasn't expired — you can only comment on/react to
    /// something you can actually see, which in practice means it's
    /// already in your local feed. The new object's `expires_at` is then
    /// clamped to `min(created_at + ttl_seconds, parent.expires_at)`, so a
    /// comment/reaction can never outlive what it's about.
    ///
    /// Requires the caller to currently be a member of `ghost_scope` — see
    /// `join_ghost`. This check lives here, not in `create_object_at` (the
    /// internal, `now`-injectable helper this delegates to): membership is
    /// a production-authoring concern, not something the timestamp-control
    /// test seam needs to also simulate.
    pub fn create_object(
        &self,
        object_type: String,
        ghost_scope: String,
        payload: String,
        ttl_seconds: i64,
        references: Option<String>,
    ) -> Result<SignedObjectRecord, GhostNetError> {
        let state = self.inner.lock().expect("core mutex poisoned");
        if !is_member_of(&state.db, &ghost_scope) {
            return Err(GhostNetError::NotMember(ghost_scope));
        }
        create_object_at(&state, now_unix(), object_type, ghost_scope, payload, ttl_seconds, references)
    }

    /// Validate and persist an object received from a peer. Returns `true`
    /// if newly stored, `false` if it was a duplicate or already expired.
    /// Returns an error only for objects that fail validation (bad
    /// signature, tampered content, malformed fields, TTL exceeding the
    /// ceiling for its claimed type) — these should never be
    /// re-propagated to other peers.
    pub fn ingest_object(&self, record: SignedObjectRecord) -> Result<bool, GhostNetError> {
        verify_record(&record)?;

        let now = now_unix();
        if record.expires_at <= now {
            return Ok(false);
        }

        // Independent of create_object's own ceiling check — this is what
        // actually stops a peer (not just this device) from propagating
        // an object whose TTL was never legal in the first place. See
        // docs/carry-ttl-scope-semantics.md and CLAUDE.md item on TTL:
        // create_object's ceiling stops this device from authoring
        // out-of-bounds data; this stops honest peers from storing and
        // re-propagating someone else's.
        let ceiling = max_ttl_seconds_for(&record.object_type);
        if record.expires_at - record.created_at > ceiling {
            return Err(GhostNetError::InvalidObject(format!(
                "expires_at exceeds the max TTL ({ceiling}s) for object_type {:?}",
                record.object_type
            )));
        }

        let state = self.inner.lock().expect("core mutex poisoned");
        let exists: bool = state
            .db
            .query_row("SELECT 1 FROM objects WHERE id = ?1", [&record.id], |_| Ok(true))
            .unwrap_or(false);
        if exists {
            return Ok(false);
        }
        insert_record(&state.db, &record)?;
        Ok(true)
    }

    /// Local feed for a Ghost scope: non-expired top-level objects (those
    /// with `references == None` — structural, not `object_type ==
    /// "post"`, so a future top-level type like need/offer or poll isn't
    /// hardcoded out), newest first, each with its comments already
    /// threaded and reactions already tallied. No ranking beyond recency
    /// yet — that's a later milestone.
    ///
    /// Requires the caller to currently be a member of `ghost_scope` —
    /// leaving a Ghost ends live feed access immediately, even though
    /// cached objects for it are untouched (see `leave_ghost`).
    pub fn feed(&self, ghost_scope: String) -> Result<Vec<FeedPost>, GhostNetError> {
        let state = self.inner.lock().expect("core mutex poisoned");
        if !is_member_of(&state.db, &ghost_scope) {
            return Err(GhostNetError::NotMember(ghost_scope));
        }
        let now = now_unix();
        let mut stmt = state
            .db
            .prepare(
                "SELECT id, object_type, author_public_key_hex, created_at, expires_at, ghost_scope, payload, signature_hex, references_id
                 FROM objects
                 WHERE ghost_scope = ?1 AND expires_at > ?2
                 ORDER BY created_at ASC, id ASC",
            )
            .map_err(|e| GhostNetError::Storage(e.to_string()))?;

        let rows = stmt
            .query_map((ghost_scope, now), |row| {
                Ok(SignedObjectRecord {
                    id: row.get(0)?,
                    object_type: row.get(1)?,
                    author_public_key_hex: row.get(2)?,
                    created_at: row.get(3)?,
                    expires_at: row.get(4)?,
                    ghost_scope: row.get(5)?,
                    payload: row.get(6)?,
                    signature_hex: row.get(7)?,
                    references: row.get(8)?,
                })
            })
            .map_err(|e| GhostNetError::Storage(e.to_string()))?;

        let mut all = Vec::new();
        for r in rows {
            all.push(r.map_err(|e| GhostNetError::Storage(e.to_string()))?);
        }

        // Ascending fetch order means each parent's children land in this
        // map already sorted by (created_at, id) — no separate sort needed
        // when threading below. Only "comment" objects get threaded; a
        // reaction/retraction or any other future type with `references`
        // set is deliberately excluded here, not crashed on — reactions
        // are tallied separately below into `reactions`.
        let mut comments_by_parent: HashMap<&str, Vec<&SignedObjectRecord>> = HashMap::new();
        // Keyed by the target post id.
        let mut reactions_by_parent: HashMap<&str, Vec<&SignedObjectRecord>> = HashMap::new();
        // Keyed by the target *reaction's* id, not the post — a retraction
        // references the specific reaction it cancels.
        let mut retractions_by_parent: HashMap<&str, Vec<&SignedObjectRecord>> = HashMap::new();
        for r in &all {
            let Some(parent) = &r.references else { continue };
            match r.object_type.as_str() {
                "comment" => comments_by_parent.entry(parent.as_str()).or_default().push(r),
                "reaction" => reactions_by_parent.entry(parent.as_str()).or_default().push(r),
                "retraction" => retractions_by_parent.entry(parent.as_str()).or_default().push(r),
                _ => continue,
            };
        }

        let mut posts: Vec<FeedPost> = all
            .iter()
            .filter(|r| r.references.is_none())
            .map(|post| {
                let mut comments = Vec::new();
                let mut visited = HashSet::new();
                build_comment_thread(
                    &post.id, 0, &comments_by_parent, &reactions_by_parent, &retractions_by_parent,
                    &mut visited, &mut comments,
                );
                let reactions = tally_reactions(
                    reactions_by_parent.get(post.id.as_str()).map(Vec::as_slice).unwrap_or(&[]),
                    &retractions_by_parent,
                );
                FeedPost { post: post.clone(), comments, reactions }
            })
            .collect();

        posts.sort_by(|a, b| b.post.created_at.cmp(&a.post.created_at).then(b.post.id.cmp(&a.post.id)));
        Ok(posts)
    }

    /// Delete expired objects. Call periodically (e.g. on app foreground).
    /// Returns the number of rows removed.
    pub fn purge_expired(&self) -> Result<u32, GhostNetError> {
        let state = self.inner.lock().expect("core mutex poisoned");
        let now = now_unix();
        let n = state
            .db
            .execute("DELETE FROM objects WHERE expires_at <= ?1", [now])
            .map_err(|e| GhostNetError::Storage(e.to_string()))?;
        Ok(n as u32)
    }
}

/// The actual body of `create_object`, taking `now` as a parameter instead
/// of calling `now_unix()` internally. `GhostNetCore::create_object` is the
/// only production caller (with the real time); tests use this directly to
/// deterministically simulate elapsed time (e.g. "an object created 100
/// seconds ago with a 1-second TTL is already expired") without sleeping
/// or adding a test-only public API.
fn create_object_at(
    state: &CoreState,
    now: i64,
    object_type: String,
    ghost_scope: String,
    payload: String,
    ttl_seconds: i64,
    references: Option<String>,
) -> Result<SignedObjectRecord, GhostNetError> {
    let ceiling = max_ttl_seconds_for(&object_type);
    if ttl_seconds < MIN_TTL_SECONDS || ttl_seconds > ceiling {
        return Err(GhostNetError::InvalidObject(format!(
            "ttl_seconds must be between {MIN_TTL_SECONDS} and {ceiling} for object_type {object_type:?}"
        )));
    }

    let author_public_key_hex = hex::encode(state.signing_key.verifying_key().to_bytes());

    let mut expires_at = now + ttl_seconds;
    if let Some(parent_id) = &references {
        let parent = lookup_local_object(&state.db, parent_id)?
            .filter(|p| p.expires_at > now)
            .ok_or_else(|| {
                GhostNetError::InvalidObject(
                    "references must point to a locally known, unexpired object".into(),
                )
            })?;

        if object_type == "retraction" {
            if parent.object_type != "reaction" {
                return Err(GhostNetError::InvalidObject(
                    "a retraction must reference a reaction, not any other object type".into(),
                ));
            }
            if parent.author_public_key_hex != author_public_key_hex {
                return Err(GhostNetError::InvalidObject(
                    "a retraction must be authored by the same identity as the reaction it targets".into(),
                ));
            }
            // Exact match, not the usual min(requested, parent) clamp — a
            // shorter-lived retraction could otherwise expire before the
            // reaction it cancels does, letting the reaction reappear in
            // the tally for whatever time remained. See the module doc
            // comment and docs/carry-ttl-scope-semantics.md.
            expires_at = parent.expires_at;
        } else {
            expires_at = expires_at.min(parent.expires_at);
        }
    }

    let fields = CanonicalFields {
        protocol_version: PROTOCOL_VERSION,
        object_type: &object_type,
        author_public_key_hex: &author_public_key_hex,
        created_at: now,
        expires_at,
        ghost_scope: &ghost_scope,
        payload: &payload,
        references: references.as_deref(),
    };
    let bytes = canonical_bytes(&fields)?;
    let id = content_hash(&bytes);
    let signature: Signature = state.signing_key.sign(&bytes);

    let record = SignedObjectRecord {
        id,
        object_type,
        author_public_key_hex,
        created_at: now,
        expires_at,
        ghost_scope,
        payload,
        signature_hex: hex::encode(signature.to_bytes()),
        references,
    };
    insert_record(&state.db, &record)?;
    Ok(record)
}

/// DFS pre-order over `comments_by_parent`, starting from `parent_id`,
/// appending each comment found with its `depth`.
///
/// The `visited` cycle guard and `MAX_COMMENT_THREAD_DEPTH` cap are both
/// defense-in-depth, not protection against a reachable bug: since
/// `SignedObjectRecord.references` is a single, immutable, signed field
/// fixed at creation, a comment can only ever be "the child of" the one
/// parent its own `references` names. A node can't also be a descendant of
/// itself, because that would require its `references` to simultaneously
/// equal two different values. A traversal cycle reachable from a real
/// post is therefore not constructible even by a malicious peer that
/// bypasses `create_object`'s own local-existence check entirely (they can
/// still forge a mutually-referencing pair of comments, but nothing in
/// that pair can *also* point at a real post — the single `references`
/// slot is already spent pointing at the other forged comment). Kept
/// anyway as cheap insurance against a future data-model change (e.g.
/// multi-target references) silently reintroducing the possibility —
/// tested directly against a synthetic cyclic map in
/// `comment_thread_cycle_guard_terminates`, since real `SignedObjectRecord`s
/// can't actually construct one to test against.
fn build_comment_thread<'a>(
    parent_id: &str,
    depth: u32,
    comments_by_parent: &HashMap<&str, Vec<&'a SignedObjectRecord>>,
    reactions_by_parent: &HashMap<&str, Vec<&'a SignedObjectRecord>>,
    retractions_by_parent: &HashMap<&str, Vec<&'a SignedObjectRecord>>,
    visited: &mut HashSet<String>,
    out: &mut Vec<CommentNode>,
) {
    if depth >= MAX_COMMENT_THREAD_DEPTH {
        return;
    }
    let Some(children) = comments_by_parent.get(parent_id) else {
        return;
    };
    for child in children {
        if !visited.insert(child.id.clone()) {
            continue;
        }
        let reactions = tally_reactions(
            reactions_by_parent.get(child.id.as_str()).map(Vec::as_slice).unwrap_or(&[]),
            retractions_by_parent,
        );
        out.push(CommentNode { comment: (*child).clone(), depth, reactions });
        build_comment_thread(&child.id, depth + 1, comments_by_parent, reactions_by_parent, retractions_by_parent, visited, out);
    }
}

/// Aggregates one post's reaction objects into tallies. Per `(author,
/// reaction_type)`, the single most recent event — by `(created_at, id)`,
/// where a reaction instance is an "add" event and a retraction validly
/// targeting one of that author's instances is a "remove" event — decides
/// whether that author currently counts, not a running add/remove total.
/// This makes the tally a deterministic, order-independent pure function
/// of whatever objects a given device happens to have locally: every peer
/// computes the same result from the same object set regardless of the
/// order objects arrived in, which matters because nothing in this
/// peer-to-peer system hands out a canonical arrival order.
///
/// A retraction only counts as a "remove" if its own author matches the
/// target reaction's author — `create_object_at` already enforces this at
/// creation time for an honest client, but this is the defense-in-depth
/// check for a forged retraction from a different author that still made
/// it through `ingest_object` (which only checks signature/hash/expiry,
/// never cross-object authorization; see the module doc comment).
fn tally_reactions<'a>(
    post_reactions: &[&'a SignedObjectRecord],
    retractions_by_parent: &HashMap<&str, Vec<&'a SignedObjectRecord>>,
) -> Vec<ReactionTally> {
    let mut groups: HashMap<(&str, &str), Vec<&SignedObjectRecord>> = HashMap::new();
    for r in post_reactions {
        groups.entry((r.author_public_key_hex.as_str(), r.payload.as_str())).or_default().push(r);
    }

    let mut counts: HashMap<&str, u32> = HashMap::new();
    for ((_, reaction_type), instances) in &groups {
        let mut latest: Option<(i64, &str, bool)> = None; // (created_at, id, is_add)
        for instance in instances {
            let (created_at, id, is_add) = effective_event_for_instance(instance, retractions_by_parent);
            consider_event(&mut latest, created_at, id, is_add);
        }
        if let Some((_, _, true)) = latest {
            *counts.entry(reaction_type).or_insert(0) += 1;
        }
    }

    let mut tallies: Vec<ReactionTally> = counts
        .into_iter()
        .map(|(reaction_type, count)| ReactionTally { reaction_type: reaction_type.to_string(), count })
        .collect();
    tallies.sort_by(|a, b| a.reaction_type.cmp(&b.reaction_type));
    tallies
}

/// Resolves a single reaction instance down to its own effective event —
/// either its own "add" (`created_at`, `id`, `true`), or the "remove" from
/// the most recent of its own valid retractions if any exist.
///
/// `now_unix()` has whole-second resolution, so a reaction and a retraction
/// created within the same second — exactly what happens when a user taps
/// react then immediately taps un-react, the toggle UI's normal fast path —
/// can tie on `created_at`. For *this specific pair*, the tie isn't
/// actually ambiguous: `create_object_at`'s local-existence rule means a
/// retraction can only be created once its target reaction already exists,
/// so a retraction is always causally at or after its own target, even
/// when the clock can't tell them apart. This function resolves that tie
/// correctly (retraction wins) rather than falling through to the
/// order-agnostic `(created_at, id)` comparison `consider_event` uses for
/// comparing events with no such structural relationship — e.g. this
/// instance's effective event against a *different*, independent reaction
/// instance from the same author (a re-react after a retraction). That
/// residual case has no structural tiebreak available and is a real,
/// accepted limitation of coarse wall-clock ordering in a system with no
/// synchronized clocks — not resolved here.
fn effective_event_for_instance<'a>(
    instance: &'a SignedObjectRecord,
    retractions_by_parent: &HashMap<&str, Vec<&'a SignedObjectRecord>>,
) -> (i64, &'a str, bool) {
    let mut best_retraction: Option<(i64, &'a str)> = None;
    if let Some(retractions) = retractions_by_parent.get(instance.id.as_str()) {
        for r in retractions {
            if r.author_public_key_hex != instance.author_public_key_hex {
                continue;
            }
            let candidate = (r.created_at, r.id.as_str());
            best_retraction = Some(match best_retraction {
                Some(current) if current > candidate => current,
                _ => candidate,
            });
        }
    }
    match best_retraction {
        Some((created_at, id)) if created_at >= instance.created_at => (created_at, id, false),
        _ => (instance.created_at, instance.id.as_str(), true),
    }
}

/// Keeps `latest` set to whichever candidate has the greatest `(created_at,
/// id)` seen so far — `id` (a content hash) breaks ties deterministically
/// between events with identical `created_at`, which `now_unix()`'s
/// second-granularity makes a real possibility, not just a theoretical one.
fn consider_event<'a>(latest: &mut Option<(i64, &'a str, bool)>, created_at: i64, id: &'a str, is_add: bool) {
    let candidate = (created_at, id, is_add);
    match latest {
        None => *latest = Some(candidate),
        Some(current) if (candidate.0, candidate.1) > (current.0, current.1) => *latest = Some(candidate),
        Some(_) => {}
    }
}

fn set_membership(db: &Connection, ghost_scope: &str, is_member: bool) -> Result<(), GhostNetError> {
    db.execute(
        "INSERT INTO ghost_memberships (ghost_scope, is_member, updated_at) VALUES (?1, ?2, ?3)
         ON CONFLICT(ghost_scope) DO UPDATE SET is_member = excluded.is_member, updated_at = excluded.updated_at",
        rusqlite::params![ghost_scope, is_member as i64, now_unix()],
    )
    .map_err(|e| GhostNetError::Storage(e.to_string()))?;
    Ok(())
}

fn is_member_of(db: &Connection, ghost_scope: &str) -> bool {
    db.query_row(
        "SELECT is_member FROM ghost_memberships WHERE ghost_scope = ?1",
        [ghost_scope],
        |row| row.get::<_, i64>(0),
    )
    .map(|v| v != 0)
    .unwrap_or(false)
}

fn lookup_local_object(db: &Connection, id: &str) -> Result<Option<SignedObjectRecord>, GhostNetError> {
    db.query_row(
        "SELECT id, object_type, author_public_key_hex, created_at, expires_at, ghost_scope, payload, signature_hex, references_id
         FROM objects WHERE id = ?1",
        [id],
        |row| {
            Ok(SignedObjectRecord {
                id: row.get(0)?,
                object_type: row.get(1)?,
                author_public_key_hex: row.get(2)?,
                created_at: row.get(3)?,
                expires_at: row.get(4)?,
                ghost_scope: row.get(5)?,
                payload: row.get(6)?,
                signature_hex: row.get(7)?,
                references: row.get(8)?,
            })
        },
    )
    .optional()
    .map_err(|e| GhostNetError::Storage(e.to_string()))
}

fn insert_record(db: &Connection, r: &SignedObjectRecord) -> Result<(), GhostNetError> {
    db.execute(
        "INSERT OR IGNORE INTO objects
            (id, object_type, author_public_key_hex, created_at, expires_at, ghost_scope, payload, signature_hex, references_id)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
        rusqlite::params![
            r.id,
            r.object_type,
            r.author_public_key_hex,
            r.created_at,
            r.expires_at,
            r.ghost_scope,
            r.payload,
            r.signature_hex,
            r.references
        ],
    )
    .map_err(|e| GhostNetError::Storage(e.to_string()))?;
    Ok(())
}

/// Re-derives the content hash and verifies the signature. This is the
/// gate every object from a peer must pass before it's stored or
/// re-propagated (implementation doc §9, step 7: "every received object
/// is validated, deduplicated, persisted").
fn verify_record(r: &SignedObjectRecord) -> Result<(), GhostNetError> {
    let fields = CanonicalFields {
        protocol_version: PROTOCOL_VERSION,
        object_type: &r.object_type,
        author_public_key_hex: &r.author_public_key_hex,
        created_at: r.created_at,
        expires_at: r.expires_at,
        ghost_scope: &r.ghost_scope,
        payload: &r.payload,
        references: r.references.as_deref(),
    };
    let bytes = canonical_bytes(&fields)?;

    let expected_id = content_hash(&bytes);
    if expected_id != r.id {
        return Err(GhostNetError::InvalidObject(
            "content hash does not match object fields".into(),
        ));
    }

    let pk_bytes = hex::decode(&r.author_public_key_hex)
        .map_err(|_| GhostNetError::InvalidObject("author_public_key_hex is not valid hex".into()))?;
    let pk_arr: [u8; 32] = pk_bytes
        .as_slice()
        .try_into()
        .map_err(|_| GhostNetError::InvalidObject("public key must be 32 bytes".into()))?;
    let verifying_key =
        VerifyingKey::from_bytes(&pk_arr).map_err(|e| GhostNetError::Crypto(e.to_string()))?;

    let sig_bytes = hex::decode(&r.signature_hex)
        .map_err(|_| GhostNetError::InvalidObject("signature_hex is not valid hex".into()))?;
    let sig_arr: [u8; 64] = sig_bytes
        .as_slice()
        .try_into()
        .map_err(|_| GhostNetError::InvalidObject("signature must be 64 bytes".into()))?;
    let signature = Signature::from_bytes(&sig_arr);

    verifying_key
        .verify(&bytes, &signature)
        .map_err(|_| GhostNetError::Crypto("signature verification failed".into()))?;

    Ok(())
}

fn load_or_create_identity(db: &Connection) -> Result<SigningKey, GhostNetError> {
    let existing: Option<Vec<u8>> = db
        .query_row("SELECT signing_key_bytes FROM identity WHERE id = 0", [], |row| row.get(0))
        .ok();

    if let Some(bytes) = existing {
        let arr: [u8; 32] = bytes
            .as_slice()
            .try_into()
            .map_err(|_| GhostNetError::Storage("stored identity key is corrupt".into()))?;
        return Ok(SigningKey::from_bytes(&arr));
    }

    let mut csprng = OsRng;
    let signing_key = SigningKey::generate(&mut csprng);
    db.execute(
        "INSERT INTO identity (id, signing_key_bytes) VALUES (0, ?1)",
        [signing_key.to_bytes().to_vec()],
    )
    .map_err(|e| GhostNetError::Storage(e.to_string()))?;
    Ok(signing_key)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_db_path() -> String {
        format!(
            "/tmp/ghostnet-core-test-{}-{}.sqlite",
            now_unix(),
            rand::random::<u64>()
        )
    }

    /// Most tests just need one core, already a member of one scope, so
    /// `feed()`/`create_object()` work without every test having to spell
    /// out its own `join_ghost` call. Tests exercising membership itself,
    /// multiple scopes, or `ingest_object` without ever calling `feed()`
    /// (which stays ungated by membership) construct a core directly
    /// instead.
    fn new_joined_core(ghost_scope: &str) -> Arc<GhostNetCore> {
        let core = GhostNetCore::new(temp_db_path()).unwrap();
        core.join_ghost(ghost_scope.into()).unwrap();
        core
    }

    #[test]
    fn identity_is_stable_across_reopen() {
        let path = temp_db_path();
        let core1 = GhostNetCore::new(path.clone()).unwrap();
        let id1 = core1.identity();
        drop(core1);
        let core2 = GhostNetCore::new(path).unwrap();
        let id2 = core2.identity();
        assert_eq!(id1.public_key_hex, id2.public_key_hex);
    }

    #[test]
    fn create_and_feed_roundtrip() {
        let core = new_joined_core("ghost-1");
        core.create_object("post".into(), "ghost-1".into(), "hello ghost".into(), 3600, None)
            .unwrap();
        let feed = core.feed("ghost-1".into()).unwrap();
        assert_eq!(feed.len(), 1);
        assert_eq!(feed[0].post.payload, "hello ghost");
        assert!(feed[0].comments.is_empty());
    }

    #[test]
    fn feed_is_scoped_per_ghost() {
        let core = new_joined_core("ghost-1");
        core.join_ghost("ghost-2".into()).unwrap();
        core.create_object("post".into(), "ghost-1".into(), "in scope".into(), 3600, None)
            .unwrap();
        core.create_object("post".into(), "ghost-2".into(), "other ghost".into(), 3600, None)
            .unwrap();
        let feed = core.feed("ghost-1".into()).unwrap();
        assert_eq!(feed.len(), 1);
        assert_eq!(feed[0].post.payload, "in scope");
    }

    #[test]
    fn expired_object_excluded_from_feed() {
        // ttl_seconds must be positive now, so "already expired at
        // creation" is simulated via create_object_at with a `now` in the
        // past, not a negative ttl (create_object itself rejects those —
        // see ttl_below_minimum_rejected). create_object_at bypasses
        // membership gating (it's not the public entry point), but the
        // feed() call below still needs it.
        let core = new_joined_core("ghost-1");
        {
            let state = core.inner.lock().unwrap();
            create_object_at(&state, now_unix() - 100, "post".into(), "ghost-1".into(), "short lived".into(), 1, None)
                .unwrap();
        }
        let feed = core.feed("ghost-1".into()).unwrap();
        assert!(feed.is_empty(), "expired object should not appear in the feed");
    }

    #[test]
    fn purge_expired_removes_rows() {
        let core = GhostNetCore::new(temp_db_path()).unwrap();
        {
            let state = core.inner.lock().unwrap();
            create_object_at(&state, now_unix() - 100, "post".into(), "ghost-1".into(), "will expire".into(), 1, None)
                .unwrap();
        }
        let removed = core.purge_expired().unwrap();
        assert_eq!(removed, 1);
    }

    #[test]
    fn tampered_payload_fails_ingest() {
        let core_a = new_joined_core("ghost-1");
        let mut record = core_a
            .create_object("post".into(), "ghost-1".into(), "original".into(), 3600, None)
            .unwrap();
        record.payload = "tampered".into();

        // core_b never calls feed()/create_object() here, just
        // ingest_object directly, so it doesn't need to join anything —
        // ingest_object stays ungated by membership on purpose.
        let core_b = GhostNetCore::new(temp_db_path()).unwrap();
        let result = core_b.ingest_object(record);
        assert!(result.is_err(), "tampering with the payload must invalidate the content hash");
    }

    #[test]
    fn tampered_expires_at_fails_ingest() {
        // Distinct from tampered_payload_fails_ingest — proves expires_at
        // specifically is signature-covered, i.e. a relay can't extend an
        // object's lifetime in transit (docs/carry-ttl-scope-semantics.md:
        // "attention must never make it live longer").
        let core_a = new_joined_core("ghost-1");
        let mut record = core_a
            .create_object("post".into(), "ghost-1".into(), "original".into(), 3600, None)
            .unwrap();
        record.expires_at += 999_999;

        let core_b = GhostNetCore::new(temp_db_path()).unwrap();
        let result = core_b.ingest_object(record);
        assert!(result.is_err(), "tampering expires_at must invalidate the signature");
    }

    #[test]
    fn valid_object_ingests_once_and_dedupes() {
        let core_a = new_joined_core("ghost-1");
        let record = core_a
            .create_object("post".into(), "ghost-1".into(), "shared".into(), 3600, None)
            .unwrap();

        let core_b = GhostNetCore::new(temp_db_path()).unwrap();
        let first = core_b.ingest_object(record.clone()).unwrap();
        let second = core_b.ingest_object(record).unwrap();
        assert!(first, "first ingest of a valid new object should succeed");
        assert!(!second, "re-ingesting the same object id should be a no-op, not an error");
    }

    #[test]
    fn already_expired_incoming_object_is_dropped_not_stored() {
        // Simulates receiving an object from a peer whose TTL already lapsed
        // in transit — implementation doc: "expired/blocked/invalid objects
        // are not blindly propagated."
        let core_a = GhostNetCore::new(temp_db_path()).unwrap();
        let record = {
            let state = core_a.inner.lock().unwrap();
            create_object_at(
                &state, now_unix() - 100, "post".into(), "ghost-1".into(),
                "stale by the time it arrives".into(), 5, None,
            )
            .unwrap()
        };

        let core_b = new_joined_core("ghost-1");
        let stored = core_b.ingest_object(record).unwrap();
        assert!(!stored);
        assert!(core_b.feed("ghost-1".into()).unwrap().is_empty());
    }

    #[test]
    fn wire_encode_decode_roundtrips() {
        let core = new_joined_core("ghost-1");
        let record = core
            .create_object("post".into(), "ghost-1".into(), "over the air".into(), 3600, None)
            .unwrap();

        let bytes = encode_object(record.clone()).unwrap();
        let decoded = decode_object(bytes).unwrap();

        assert_eq!(decoded.id, record.id);
        assert_eq!(decoded.payload, record.payload);
        assert_eq!(decoded.signature_hex, record.signature_hex);
    }

    #[test]
    fn decoded_wire_object_still_ingests_and_verifies() {
        // Proves the full loop a transport layer relies on: encode on the
        // sender, decode on the receiver, then ingest_object still does real
        // signature verification — decode_object itself proves nothing.
        let core_a = new_joined_core("ghost-1");
        let record = core_a
            .create_object("post".into(), "ghost-1".into(), "via BLE".into(), 3600, None)
            .unwrap();

        let bytes = encode_object(record).unwrap();
        let decoded = decode_object(bytes).unwrap();

        let core_b = new_joined_core("ghost-1");
        let stored = core_b.ingest_object(decoded).unwrap();
        assert!(stored);
        assert_eq!(core_b.feed("ghost-1".into()).unwrap()[0].post.payload, "via BLE");
    }

    #[test]
    fn tampered_bytes_decode_but_fail_ingest() {
        // decode_object only checks CBOR well-formedness, not authenticity —
        // this proves ingest_object is still the real gate even when the
        // tampering happens after the wire hop, not before it (see
        // tampered_payload_fails_ingest for the pre-encode case).
        let core_a = new_joined_core("ghost-1");
        let record = core_a
            .create_object("post".into(), "ghost-1".into(), "original".into(), 3600, None)
            .unwrap();
        let bytes = encode_object(record).unwrap();

        let mut decoded = decode_object(bytes).unwrap();
        decoded.payload = "tampered after decode".into();

        let core_b = GhostNetCore::new(temp_db_path()).unwrap();
        assert!(core_b.ingest_object(decoded).is_err());
    }

    #[test]
    fn decode_object_rejects_garbage_bytes() {
        let result = decode_object(vec![0xFF, 0x00, 0x01, 0x02]);
        assert!(result.is_err(), "malformed CBOR must not decode into a record");
    }

    #[test]
    fn ttl_below_minimum_rejected() {
        // Joined first so this fails for the TTL reason it's testing, not
        // because of membership gating.
        let core = new_joined_core("ghost-1");
        let result = core.create_object("post".into(), "ghost-1".into(), "x".into(), 0, None);
        assert!(result.is_err(), "an object can't be born already-dead");
    }

    #[test]
    fn ttl_above_ceiling_rejected() {
        let core = new_joined_core("ghost-1");
        let result = core.create_object(
            "post".into(), "ghost-1".into(), "x".into(), DEFAULT_MAX_TTL_SECONDS + 1, None,
        );
        assert!(result.is_err(), "ttl_seconds must not exceed the ceiling for its object_type");
    }

    #[test]
    fn create_object_fails_with_not_member_when_not_joined() {
        let core = GhostNetCore::new(temp_db_path()).unwrap();
        let result = core.create_object("post".into(), "ghost-1".into(), "x".into(), 3600, None);
        assert!(matches!(result, Err(GhostNetError::NotMember(scope)) if scope == "ghost-1"));
    }

    #[test]
    fn feed_fails_with_not_member_when_not_joined() {
        let core = GhostNetCore::new(temp_db_path()).unwrap();
        let result = core.feed("ghost-1".into());
        assert!(matches!(result, Err(GhostNetError::NotMember(scope)) if scope == "ghost-1"));
    }

    #[test]
    fn leave_ghost_revokes_feed_access_but_preserves_objects_and_their_ttls() {
        let core = new_joined_core("ghost-1");
        let record = core
            .create_object("post".into(), "ghost-1".into(), "hello".into(), 3600, None)
            .unwrap();
        assert!(core.feed("ghost-1".into()).is_ok());

        core.leave_ghost("ghost-1".into()).unwrap();

        assert!(
            matches!(core.feed("ghost-1".into()), Err(GhostNetError::NotMember(_))),
            "leaving must end live feed access immediately"
        );
        assert!(!core.is_member("ghost-1".into()));

        // leave_ghost must not have touched the objects table at all —
        // look the row up directly rather than through feed() (which is
        // now correctly inaccessible).
        let state = core.inner.lock().unwrap();
        let still_cached = lookup_local_object(&state.db, &record.id).unwrap();
        drop(state);
        let still_cached = still_cached.expect("leaving a Ghost must not delete its cached objects");
        assert_eq!(still_cached.expires_at, record.expires_at, "leaving must not touch TTL either");
    }

    #[test]
    fn rejoining_restores_access_to_still_cached_objects() {
        let core = new_joined_core("ghost-1");
        core.create_object("post".into(), "ghost-1".into(), "still here".into(), 3600, None)
            .unwrap();
        core.leave_ghost("ghost-1".into()).unwrap();
        assert!(core.feed("ghost-1".into()).is_err());

        core.join_ghost("ghost-1".into()).unwrap();
        let feed = core.feed("ghost-1".into()).unwrap();
        assert_eq!(feed.len(), 1);
        assert_eq!(feed[0].post.payload, "still here");
    }

    #[test]
    fn is_member_is_false_for_a_scope_that_was_never_joined() {
        let core = GhostNetCore::new(temp_db_path()).unwrap();
        assert!(!core.is_member("never-joined-ghost".into()));
    }

    #[test]
    fn switching_is_leave_then_join_and_old_scope_becomes_inaccessible() {
        // No dedicated core primitive for "switch" — this is exactly the
        // leave-then-join composition the caller (Swift) performs.
        let core = new_joined_core("concert-ghost");
        core.create_object("post".into(), "concert-ghost".into(), "at the show".into(), 3600, None)
            .unwrap();

        core.leave_ghost("concert-ghost".into()).unwrap();
        core.join_ghost("train-ghost".into()).unwrap();

        assert!(!core.is_member("concert-ghost".into()));
        assert!(core.is_member("train-ghost".into()));
        assert!(matches!(core.feed("concert-ghost".into()), Err(GhostNetError::NotMember(_))));
        assert!(core.feed("train-ghost".into()).unwrap().is_empty());
    }

    #[test]
    fn references_field_round_trips_over_wire() {
        let core = new_joined_core("ghost-1");
        let parent = core
            .create_object("post".into(), "ghost-1".into(), "parent".into(), 3600, None)
            .unwrap();
        let child = core
            .create_object("comment".into(), "ghost-1".into(), "child".into(), 60, Some(parent.id.clone()))
            .unwrap();

        let bytes = encode_object(child.clone()).unwrap();
        let decoded = decode_object(bytes).unwrap();
        assert_eq!(decoded.references, Some(parent.id));
        assert_eq!(decoded.references, child.references);
    }

    #[test]
    fn tampered_references_fails_ingest() {
        let core_a = new_joined_core("ghost-1");
        let parent = core_a
            .create_object("post".into(), "ghost-1".into(), "parent".into(), 3600, None)
            .unwrap();
        let other = core_a
            .create_object("post".into(), "ghost-1".into(), "other".into(), 3600, None)
            .unwrap();
        let mut child = core_a
            .create_object("comment".into(), "ghost-1".into(), "child".into(), 60, Some(parent.id))
            .unwrap();

        // Re-attach the comment to a different post after the fact.
        child.references = Some(other.id);

        let core_b = GhostNetCore::new(temp_db_path()).unwrap();
        let result = core_b.ingest_object(child);
        assert!(result.is_err(), "tampering references must invalidate the signature");
    }

    #[test]
    fn ingest_accepts_object_whose_reference_target_is_unknown_locally() {
        // A comment may legitimately arrive before its post over BLE —
        // ingest_object must not require the referenced object to already
        // exist locally (that check is authoring-time only).
        let core_a = new_joined_core("ghost-1");
        let parent = core_a
            .create_object("post".into(), "ghost-1".into(), "parent".into(), 3600, None)
            .unwrap();
        let child = core_a
            .create_object("comment".into(), "ghost-1".into(), "child".into(), 60, Some(parent.id))
            .unwrap();

        let core_b = GhostNetCore::new(temp_db_path()).unwrap();
        // core_b never ingests `parent` at all.
        let stored = core_b.ingest_object(child).unwrap();
        assert!(stored, "a child object should still ingest even if its parent isn't locally known");
    }

    #[test]
    fn create_object_rejects_reference_to_unknown_local_object() {
        let core = new_joined_core("ghost-1");
        let result = core.create_object(
            "comment".into(), "ghost-1".into(), "orphaned".into(), 60, Some("nonexistent-id".into()),
        );
        assert!(result.is_err(), "you can't reference something you don't have locally");
    }

    #[test]
    fn create_object_rejects_reference_to_expired_local_object() {
        let core = new_joined_core("ghost-1");
        let parent = {
            let state = core.inner.lock().unwrap();
            create_object_at(&state, now_unix() - 100, "post".into(), "ghost-1".into(), "will be expired".into(), 1, None)
                .unwrap()
        };
        let result = core.create_object("comment".into(), "ghost-1".into(), "too late".into(), 60, Some(parent.id));
        assert!(result.is_err(), "you can't comment on something that's already expired, even if it's still cached pending purge");
    }

    #[test]
    fn child_ttl_is_clamped_to_parent_remaining_lifetime() {
        let core = new_joined_core("ghost-1");
        let parent = core
            .create_object("post".into(), "ghost-1".into(), "short parent".into(), 60, None)
            .unwrap();
        let child = core
            .create_object("comment".into(), "ghost-1".into(), "long child request".into(), 3600, Some(parent.id))
            .unwrap();
        assert_eq!(child.expires_at, parent.expires_at, "child TTL must be clamped down to the parent's remaining lifetime");
    }

    #[test]
    fn child_ttl_uses_requested_value_when_shorter_than_parent() {
        let core = new_joined_core("ghost-1");
        let parent = core
            .create_object("post".into(), "ghost-1".into(), "long parent".into(), DEFAULT_MAX_TTL_SECONDS, None)
            .unwrap();
        let child = core
            .create_object("comment".into(), "ghost-1".into(), "short child".into(), 60, Some(parent.id))
            .unwrap();
        assert_eq!(child.expires_at, child.created_at + 60, "clamping must not extend a child's TTL past what it requested");
        assert!(child.expires_at < parent.expires_at);
    }

    #[test]
    fn absolute_ttl_is_unchanged_across_multiple_relay_hops() {
        // The core absolute-TTL guarantee from docs/carry-ttl-scope-semantics.md:
        // "attention may make an object travel farther, but attention must
        // never make it live longer." Simulates 3 relay hops and asserts
        // created_at/expires_at are byte-identical at every hop.
        let core_a = new_joined_core("ghost-1");
        let original = core_a
            .create_object("post".into(), "ghost-1".into(), "well-traveled".into(), 3600, None)
            .unwrap();

        let mut current_bytes = encode_object(original.clone()).unwrap();
        for _ in 0..3 {
            let hop_core = GhostNetCore::new(temp_db_path()).unwrap();
            let decoded = decode_object(current_bytes.clone()).unwrap();
            assert_eq!(decoded.created_at, original.created_at, "created_at must not change across hops");
            assert_eq!(decoded.expires_at, original.expires_at, "expires_at must not change across hops");
            hop_core.ingest_object(decoded.clone()).unwrap();
            current_bytes = encode_object(decoded).unwrap();
        }
    }

    #[test]
    fn ingest_rejects_object_exceeding_max_ttl_for_its_type() {
        // Hand-constructs a validly signed record whose TTL exceeds the
        // ceiling — bypassing create_object's own check entirely — to
        // prove ingest_object independently enforces the ceiling rather
        // than trusting the author's client to have checked it.
        let mut csprng = OsRng;
        let signing_key = SigningKey::generate(&mut csprng);
        let author_public_key_hex = hex::encode(signing_key.verifying_key().to_bytes());
        let now = now_unix();
        let excessive_expires_at = now + DEFAULT_MAX_TTL_SECONDS + 1000;

        let fields = CanonicalFields {
            protocol_version: PROTOCOL_VERSION,
            object_type: "post",
            author_public_key_hex: &author_public_key_hex,
            created_at: now,
            expires_at: excessive_expires_at,
            ghost_scope: "ghost-1",
            payload: "sneaky long-lived post",
            references: None,
        };
        let bytes = canonical_bytes(&fields).unwrap();
        let id = content_hash(&bytes);
        let signature: Signature = signing_key.sign(&bytes);
        let record = SignedObjectRecord {
            id,
            object_type: "post".into(),
            author_public_key_hex,
            created_at: now,
            expires_at: excessive_expires_at,
            ghost_scope: "ghost-1".into(),
            payload: "sneaky long-lived post".into(),
            signature_hex: hex::encode(signature.to_bytes()),
            references: None,
        };

        let core_b = GhostNetCore::new(temp_db_path()).unwrap();
        let result = core_b.ingest_object(record);
        assert!(result.is_err(), "ingest_object must independently enforce the max-TTL ceiling");
    }

    #[test]
    fn opening_pre_milestone_3_database_migrates_successfully() {
        let path = temp_db_path();
        {
            let conn = Connection::open(&path).unwrap();
            conn.execute_batch(
                "CREATE TABLE objects (
                    id TEXT PRIMARY KEY,
                    object_type TEXT NOT NULL,
                    author_public_key_hex TEXT NOT NULL,
                    created_at INTEGER NOT NULL,
                    expires_at INTEGER,
                    ghost_scope TEXT NOT NULL,
                    payload TEXT NOT NULL,
                    signature_hex TEXT NOT NULL
                );
                CREATE TABLE identity (
                    id INTEGER PRIMARY KEY CHECK (id = 0),
                    signing_key_bytes BLOB NOT NULL
                );",
            )
            .unwrap();
        }

        let core = GhostNetCore::new(path).unwrap();
        core.join_ghost("ghost-1".into()).unwrap();
        let parent = core
            .create_object("post".into(), "ghost-1".into(), "post-migration".into(), 3600, None)
            .unwrap();
        let child = core
            .create_object("comment".into(), "ghost-1".into(), "child".into(), 60, Some(parent.id.clone()))
            .unwrap();
        assert_eq!(child.references, Some(parent.id));
    }

    #[test]
    fn legacy_rows_with_null_expiry_are_cleaned_up_on_open() {
        let path = temp_db_path();
        {
            let conn = Connection::open(&path).unwrap();
            conn.execute_batch(
                "CREATE TABLE objects (
                    id TEXT PRIMARY KEY,
                    object_type TEXT NOT NULL,
                    author_public_key_hex TEXT NOT NULL,
                    created_at INTEGER NOT NULL,
                    expires_at INTEGER,
                    ghost_scope TEXT NOT NULL,
                    payload TEXT NOT NULL,
                    signature_hex TEXT NOT NULL
                );
                CREATE TABLE identity (
                    id INTEGER PRIMARY KEY CHECK (id = 0),
                    signing_key_bytes BLOB NOT NULL
                );
                INSERT INTO objects (id, object_type, author_public_key_hex, created_at, expires_at, ghost_scope, payload, signature_hex)
                VALUES ('legacy-1', 'post', 'deadbeef', 0, NULL, 'ghost-1', 'never expires', 'ff');",
            )
            .unwrap();
        }

        let core = GhostNetCore::new(path).unwrap();
        core.join_ghost("ghost-1".into()).unwrap();
        let feed = core.feed("ghost-1".into()).unwrap();
        assert!(
            feed.iter().all(|r| r.post.id != "legacy-1"),
            "pre-mandatory-TTL rows with no expiry must be cleaned up, not crash feed()"
        );
    }

    #[test]
    fn feed_threads_nested_replies_with_correct_depth() {
        let core = new_joined_core("ghost-1");
        let post = core
            .create_object("post".into(), "ghost-1".into(), "post".into(), 3600, None)
            .unwrap();
        let reply0 = core
            .create_object("comment".into(), "ghost-1".into(), "depth0".into(), 60, Some(post.id.clone()))
            .unwrap();
        let reply1 = core
            .create_object("comment".into(), "ghost-1".into(), "depth1".into(), 60, Some(reply0.id.clone()))
            .unwrap();
        core.create_object("comment".into(), "ghost-1".into(), "depth2".into(), 60, Some(reply1.id.clone()))
            .unwrap();

        let feed = core.feed("ghost-1".into()).unwrap();
        let depths: Vec<_> = feed[0].comments.iter().map(|c| (c.comment.payload.clone(), c.depth)).collect();
        assert_eq!(
            depths,
            vec![("depth0".to_string(), 0), ("depth1".to_string(), 1), ("depth2".to_string(), 2)],
            "pre-order flattening must put a reply immediately after its parent, depth incrementing per level"
        );
    }

    #[test]
    fn feed_orders_sibling_comments_by_created_at() {
        let core = new_joined_core("ghost-1");
        let post = core
            .create_object("post".into(), "ghost-1".into(), "post".into(), 3600, None)
            .unwrap();
        let now = now_unix();
        {
            let state = core.inner.lock().unwrap();
            create_object_at(&state, now, "comment".into(), "ghost-1".into(), "first".into(), 60, Some(post.id.clone())).unwrap();
            create_object_at(&state, now + 1, "comment".into(), "ghost-1".into(), "second".into(), 60, Some(post.id.clone())).unwrap();
            create_object_at(&state, now + 2, "comment".into(), "ghost-1".into(), "third".into(), 60, Some(post.id.clone())).unwrap();
        }
        let feed = core.feed("ghost-1".into()).unwrap();
        let payloads: Vec<_> = feed[0].comments.iter().map(|c| c.comment.payload.clone()).collect();
        assert_eq!(payloads, vec!["first", "second", "third"]);
    }

    #[test]
    fn feed_thread_respects_max_comment_depth() {
        let core = new_joined_core("ghost-1");
        let post = core
            .create_object("post".into(), "ghost-1".into(), "post".into(), 3600, None)
            .unwrap();
        let mut parent_id = post.id.clone();
        for i in 0..70 {
            let reply = core
                .create_object("comment".into(), "ghost-1".into(), format!("reply-{i}"), 60, Some(parent_id.clone()))
                .unwrap();
            parent_id = reply.id;
        }

        let feed = core.feed("ghost-1".into()).unwrap();
        assert_eq!(
            feed[0].comments.len(),
            MAX_COMMENT_THREAD_DEPTH as usize,
            "a reply chain deeper than the cap must be truncated, not crash or hang"
        );
        assert_eq!(feed[0].comments.last().unwrap().depth, MAX_COMMENT_THREAD_DEPTH - 1);
    }

    fn fake_comment_record(id: &str, references: &str) -> SignedObjectRecord {
        SignedObjectRecord {
            id: id.into(),
            object_type: "comment".into(),
            author_public_key_hex: "deadbeef".into(),
            created_at: 0,
            expires_at: i64::MAX,
            ghost_scope: "ghost-1".into(),
            payload: id.into(),
            signature_hex: "00".into(),
            references: Some(references.into()),
        }
    }

    #[test]
    fn comment_thread_cycle_guard_terminates() {
        // Real SignedObjectRecords can't form a traversal cycle reachable
        // from a post (see build_comment_thread's doc comment) — this
        // constructs a synthetic adjacency map directly, bypassing that
        // constraint, to prove the guard mechanism itself works rather
        // than relying on the guarantee that it's never exercised.
        let a = fake_comment_record("a", "post");
        let b = fake_comment_record("b", "a");
        let c = fake_comment_record("c", "b");

        let mut map: HashMap<&str, Vec<&SignedObjectRecord>> = HashMap::new();
        map.entry("post").or_default().push(&a);
        map.entry("a").or_default().push(&b);
        map.entry("b").or_default().push(&c);
        map.entry("c").or_default().push(&a); // cycle: post -> a -> b -> c -> a

        let empty: HashMap<&str, Vec<&SignedObjectRecord>> = HashMap::new();
        let mut out = Vec::new();
        let mut visited = HashSet::new();
        build_comment_thread("post", 0, &map, &empty, &empty, &mut visited, &mut out);

        let ids: Vec<_> = out.iter().map(|n| n.comment.id.clone()).collect();
        assert_eq!(ids, vec!["a", "b", "c"], "cycle guard must stop before revisiting a node");
    }

    #[test]
    fn feed_hides_orphaned_comment_until_parent_ingested() {
        let core_a = new_joined_core("ghost-1");
        let post = core_a
            .create_object("post".into(), "ghost-1".into(), "post".into(), 3600, None)
            .unwrap();
        let comment = core_a
            .create_object("comment".into(), "ghost-1".into(), "comment".into(), 60, Some(post.id.clone()))
            .unwrap();

        let core_b = new_joined_core("ghost-1");
        core_b.ingest_object(comment.clone()).unwrap();
        assert!(
            core_b.feed("ghost-1".into()).unwrap().is_empty(),
            "a comment shouldn't surface anywhere before its post arrives"
        );

        core_b.ingest_object(post).unwrap();
        let feed = core_b.feed("ghost-1".into()).unwrap();
        assert_eq!(feed.len(), 1);
        assert_eq!(feed[0].comments.len(), 1);
        assert_eq!(feed[0].comments[0].comment.payload, "comment");
    }

    #[test]
    fn feed_top_level_items_are_defined_by_missing_references_not_object_type() {
        let core = new_joined_core("ghost-1");
        core.create_object("notice".into(), "ghost-1".into(), "a future top-level type".into(), 3600, None)
            .unwrap();
        let feed = core.feed("ghost-1".into()).unwrap();
        assert_eq!(feed.len(), 1);
        assert_eq!(feed[0].post.object_type, "notice");
    }

    #[test]
    fn feed_ignores_non_comment_children_for_now() {
        let core = new_joined_core("ghost-1");
        let post = core
            .create_object("post".into(), "ghost-1".into(), "post".into(), 3600, None)
            .unwrap();
        core.create_object("reaction".into(), "ghost-1".into(), "👍".into(), 60, Some(post.id.clone()))
            .unwrap();

        let feed = core.feed("ghost-1".into()).unwrap();
        assert_eq!(feed.len(), 1);
        assert!(
            feed[0].comments.is_empty(),
            "a reaction must never leak into the comment thread, even though it's now tallied separately (Milestone 5)"
        );
        assert_eq!(feed[0].reactions.len(), 1);
        assert_eq!(feed[0].reactions[0].reaction_type, "👍");
        assert_eq!(feed[0].reactions[0].count, 1);
    }

    fn sign_record(
        signing_key: &SigningKey,
        object_type: &str,
        ghost_scope: &str,
        payload: &str,
        created_at: i64,
        expires_at: i64,
        references: Option<&str>,
    ) -> SignedObjectRecord {
        let author_public_key_hex = hex::encode(signing_key.verifying_key().to_bytes());
        let fields = CanonicalFields {
            protocol_version: PROTOCOL_VERSION,
            object_type,
            author_public_key_hex: &author_public_key_hex,
            created_at,
            expires_at,
            ghost_scope,
            payload,
            references,
        };
        let bytes = canonical_bytes(&fields).unwrap();
        let id = content_hash(&bytes);
        let signature: Signature = signing_key.sign(&bytes);
        SignedObjectRecord {
            id,
            object_type: object_type.into(),
            author_public_key_hex,
            created_at,
            expires_at,
            ghost_scope: ghost_scope.into(),
            payload: payload.into(),
            signature_hex: hex::encode(signature.to_bytes()),
            references: references.map(String::from),
        }
    }

    #[test]
    fn reaction_and_retraction_round_trip() {
        let core = new_joined_core("ghost-1");
        let post = core
            .create_object("post".into(), "ghost-1".into(), "post".into(), 3600, None)
            .unwrap();
        let reaction = core
            .create_object("reaction".into(), "ghost-1".into(), "👍".into(), 60, Some(post.id.clone()))
            .unwrap();

        let feed = core.feed("ghost-1".into()).unwrap();
        assert_eq!(feed[0].reactions.len(), 1);
        assert_eq!(feed[0].reactions[0].count, 1);

        core.create_object("retraction".into(), "ghost-1".into(), "".into(), 60, Some(reaction.id.clone()))
            .unwrap();

        let feed = core.feed("ghost-1".into()).unwrap();
        assert!(feed[0].reactions.is_empty(), "an active retraction must remove the reaction from the tally");
    }

    #[test]
    fn react_retract_react_again_ends_up_counted() {
        let core = new_joined_core("ghost-1");
        let post = core
            .create_object("post".into(), "ghost-1".into(), "post".into(), 3600, None)
            .unwrap();

        let now = now_unix();
        let first_reaction;
        {
            let state = core.inner.lock().unwrap();
            first_reaction = create_object_at(&state, now, "reaction".into(), "ghost-1".into(), "👍".into(), 60, Some(post.id.clone())).unwrap();
        }
        {
            let state = core.inner.lock().unwrap();
            create_object_at(&state, now + 1, "retraction".into(), "ghost-1".into(), "".into(), 60, Some(first_reaction.id.clone())).unwrap();
        }
        {
            let state = core.inner.lock().unwrap();
            create_object_at(&state, now + 2, "reaction".into(), "ghost-1".into(), "👍".into(), 60, Some(post.id.clone())).unwrap();
        }

        let feed = core.feed("ghost-1".into()).unwrap();
        assert_eq!(feed[0].reactions.len(), 1);
        assert_eq!(feed[0].reactions[0].count, 1, "react -> retract -> react again must end up counted");
    }

    #[test]
    fn create_object_rejects_retraction_from_different_author() {
        let core_a = new_joined_core("ghost-1");
        let post = core_a
            .create_object("post".into(), "ghost-1".into(), "post".into(), 3600, None)
            .unwrap();
        let reaction = core_a
            .create_object("reaction".into(), "ghost-1".into(), "👍".into(), 60, Some(post.id.clone()))
            .unwrap();

        // Joined so this fails for the author-mismatch reason it's
        // testing, not because core_b isn't a member.
        let core_b = new_joined_core("ghost-1");
        core_b.ingest_object(reaction.clone()).unwrap();
        let result = core_b.create_object("retraction".into(), "ghost-1".into(), "".into(), 60, Some(reaction.id));
        assert!(result.is_err(), "core_b's identity differs from the reaction's author — it can't retract core_a's reaction");
    }

    #[test]
    fn create_object_rejects_retraction_targeting_non_reaction() {
        let core = new_joined_core("ghost-1");
        let post = core
            .create_object("post".into(), "ghost-1".into(), "post".into(), 3600, None)
            .unwrap();
        let result = core.create_object("retraction".into(), "ghost-1".into(), "".into(), 60, Some(post.id));
        assert!(result.is_err(), "a retraction must target a reaction, not a post");
    }

    #[test]
    fn retraction_ttl_exactly_matches_target_reaction_regardless_of_requested_ttl() {
        let core = new_joined_core("ghost-1");
        let post = core
            .create_object("post".into(), "ghost-1".into(), "post".into(), 3600, None)
            .unwrap();

        let reaction = core
            .create_object("reaction".into(), "ghost-1".into(), "👍".into(), 120, Some(post.id.clone()))
            .unwrap();
        let retraction = core
            .create_object("retraction".into(), "ghost-1".into(), "".into(), 5, Some(reaction.id.clone()))
            .unwrap();
        assert_eq!(retraction.expires_at, reaction.expires_at, "a short requested ttl must be ignored in favor of an exact match");

        let reaction2 = core
            .create_object("reaction".into(), "ghost-1".into(), "❤️".into(), 60, Some(post.id.clone()))
            .unwrap();
        let retraction2 = core
            .create_object("retraction".into(), "ghost-1".into(), "".into(), DEFAULT_MAX_TTL_SECONDS, Some(reaction2.id.clone()))
            .unwrap();
        assert_eq!(retraction2.expires_at, reaction2.expires_at, "a long requested ttl must also be ignored in favor of an exact match");
    }

    #[test]
    fn feed_tally_ignores_forged_retraction_from_different_author_even_when_ingested() {
        // A forged retraction can't be created through create_object (see
        // create_object_rejects_retraction_from_different_author), but
        // nothing stops a peer from hand-signing one and broadcasting it —
        // ingest_object only checks signature/hash/expiry/ceiling, never
        // cross-object authorization, so it still gets stored. The defense
        // has to live in aggregation instead.
        let core = new_joined_core("ghost-1");
        let post = core
            .create_object("post".into(), "ghost-1".into(), "post".into(), 3600, None)
            .unwrap();
        let reaction = core
            .create_object("reaction".into(), "ghost-1".into(), "👍".into(), 60, Some(post.id.clone()))
            .unwrap();

        let mut csprng = OsRng;
        let forger_key = SigningKey::generate(&mut csprng);
        let forged_retraction = sign_record(
            &forger_key, "retraction", "ghost-1", "", reaction.created_at + 1, reaction.expires_at, Some(&reaction.id),
        );

        let stored = core.ingest_object(forged_retraction).unwrap();
        assert!(stored, "a validly-signed retraction still gets stored regardless of authorization");

        let feed = core.feed("ghost-1".into()).unwrap();
        assert_eq!(feed[0].reactions.len(), 1);
        assert_eq!(feed[0].reactions[0].count, 1, "a retraction from a different author than the reaction must not affect the tally");
    }

    #[test]
    fn feed_tally_is_order_independent_across_two_devices() {
        // Controlled, strictly-increasing timestamps rather than real
        // create_object() calls: this test is specifically about ingest
        // *order* not mattering, not about same-second created_at ties
        // between reaction2 and retraction (an unrelated pair — see
        // effective_event_for_instance's doc comment for why that specific
        // tie has no structural resolution and would make this test
        // legitimately flaky if left to real wall-clock timing).
        let core_a = new_joined_core("ghost-1");
        let post = core_a
            .create_object("post".into(), "ghost-1".into(), "post".into(), 3600, None)
            .unwrap();
        let now = now_unix();
        let reaction;
        let retraction;
        let reaction2;
        {
            let state = core_a.inner.lock().unwrap();
            reaction = create_object_at(&state, now, "reaction".into(), "ghost-1".into(), "👍".into(), 60, Some(post.id.clone())).unwrap();
        }
        {
            let state = core_a.inner.lock().unwrap();
            retraction = create_object_at(&state, now + 1, "retraction".into(), "ghost-1".into(), "".into(), 60, Some(reaction.id.clone())).unwrap();
        }
        {
            let state = core_a.inner.lock().unwrap();
            reaction2 = create_object_at(&state, now + 2, "reaction".into(), "ghost-1".into(), "👍".into(), 60, Some(post.id.clone())).unwrap();
        }

        let core_b = new_joined_core("ghost-1");
        core_b.ingest_object(post.clone()).unwrap();
        core_b.ingest_object(reaction.clone()).unwrap();
        core_b.ingest_object(retraction.clone()).unwrap();
        core_b.ingest_object(reaction2.clone()).unwrap();

        let core_c = new_joined_core("ghost-1");
        core_c.ingest_object(reaction2).unwrap();
        core_c.ingest_object(post).unwrap();
        core_c.ingest_object(retraction).unwrap();
        core_c.ingest_object(reaction).unwrap();

        let feed_b = core_b.feed("ghost-1".into()).unwrap();
        let feed_c = core_c.feed("ghost-1".into()).unwrap();
        assert_eq!(feed_b[0].reactions.len(), 1);
        assert_eq!(feed_c[0].reactions.len(), 1);
        assert_eq!(feed_b[0].reactions[0].count, feed_c[0].reactions[0].count);
        assert_eq!(feed_b[0].reactions[0].count, 1, "same objects, different arrival order, must still tally the same");
    }

    #[test]
    fn feed_reaction_tally_counts_distinct_authors() {
        let core_a = new_joined_core("ghost-1");
        let post = core_a
            .create_object("post".into(), "ghost-1".into(), "post".into(), 3600, None)
            .unwrap();
        core_a
            .create_object("reaction".into(), "ghost-1".into(), "👍".into(), 60, Some(post.id.clone()))
            .unwrap();

        let core_b = new_joined_core("ghost-1");
        core_b.ingest_object(post.clone()).unwrap();
        let reaction_b = core_b
            .create_object("reaction".into(), "ghost-1".into(), "👍".into(), 60, Some(post.id.clone()))
            .unwrap();

        core_a.ingest_object(reaction_b).unwrap();
        let feed = core_a.feed("ghost-1".into()).unwrap();
        assert_eq!(feed[0].reactions.len(), 1);
        assert_eq!(feed[0].reactions[0].count, 2);
    }

    #[test]
    fn feed_reaction_tally_separates_by_type() {
        let core = new_joined_core("ghost-1");
        let post = core
            .create_object("post".into(), "ghost-1".into(), "post".into(), 3600, None)
            .unwrap();
        core.create_object("reaction".into(), "ghost-1".into(), "👍".into(), 60, Some(post.id.clone()))
            .unwrap();
        core.create_object("reaction".into(), "ghost-1".into(), "❤️".into(), 60, Some(post.id.clone()))
            .unwrap();

        let feed = core.feed("ghost-1".into()).unwrap();
        assert_eq!(feed[0].reactions.len(), 2);
        let types: HashSet<String> = feed[0].reactions.iter().map(|t| t.reaction_type.clone()).collect();
        assert!(types.contains("👍"));
        assert!(types.contains("❤️"));
    }

    #[test]
    fn feed_reaction_tally_output_order_is_deterministic() {
        let core = new_joined_core("ghost-1");
        let post = core
            .create_object("post".into(), "ghost-1".into(), "post".into(), 3600, None)
            .unwrap();
        core.create_object("reaction".into(), "ghost-1".into(), "zzz".into(), 60, Some(post.id.clone()))
            .unwrap();
        core.create_object("reaction".into(), "ghost-1".into(), "aaa".into(), 60, Some(post.id.clone()))
            .unwrap();

        let feed = core.feed("ghost-1".into()).unwrap();
        let types: Vec<_> = feed[0].reactions.iter().map(|t| t.reaction_type.clone()).collect();
        assert_eq!(types, vec!["aaa".to_string(), "zzz".to_string()]);
    }

    #[test]
    fn feed_reaction_on_a_comment_is_tallied_on_that_comment_not_the_post() {
        // A reaction can target a comment exactly the way it targets a
        // post — the parent-exists/unexpired rule from Milestone 3 was
        // never post-specific — but until this the *read model* had no
        // field to surface a comment's own tally through.
        let core = new_joined_core("ghost-1");
        let post = core
            .create_object("post".into(), "ghost-1".into(), "post".into(), 3600, None)
            .unwrap();
        let comment = core
            .create_object("comment".into(), "ghost-1".into(), "a comment".into(), 60, Some(post.id.clone()))
            .unwrap();
        core.create_object("reaction".into(), "ghost-1".into(), "👍".into(), 60, Some(comment.id.clone()))
            .unwrap();

        let feed = core.feed("ghost-1".into()).unwrap();
        assert!(feed[0].reactions.is_empty(), "the post itself wasn't reacted to");
        assert_eq!(feed[0].comments.len(), 1);
        assert_eq!(feed[0].comments[0].reactions.len(), 1);
        assert_eq!(feed[0].comments[0].reactions[0].reaction_type, "👍");
        assert_eq!(feed[0].comments[0].reactions[0].count, 1);
    }

    #[test]
    fn feed_reaction_on_a_nested_reply_is_tallied_at_the_right_depth() {
        let core = new_joined_core("ghost-1");
        let post = core
            .create_object("post".into(), "ghost-1".into(), "post".into(), 3600, None)
            .unwrap();
        let top_level_comment = core
            .create_object("comment".into(), "ghost-1".into(), "depth0".into(), 60, Some(post.id.clone()))
            .unwrap();
        let nested_reply = core
            .create_object("comment".into(), "ghost-1".into(), "depth1".into(), 60, Some(top_level_comment.id.clone()))
            .unwrap();
        core.create_object("reaction".into(), "ghost-1".into(), "❤️".into(), 60, Some(nested_reply.id.clone()))
            .unwrap();

        let feed = core.feed("ghost-1".into()).unwrap();
        assert_eq!(feed[0].comments.len(), 2);
        let depth0_node = feed[0].comments.iter().find(|n| n.depth == 0).unwrap();
        let depth1_node = feed[0].comments.iter().find(|n| n.depth == 1).unwrap();
        assert!(depth0_node.reactions.is_empty(), "the top-level comment wasn't reacted to");
        assert_eq!(depth1_node.reactions.len(), 1);
        assert_eq!(depth1_node.reactions[0].reaction_type, "❤️");
        assert_eq!(depth1_node.reactions[0].count, 1);
    }

    #[test]
    fn un_react_works_on_a_comment_reaction_too() {
        let core = new_joined_core("ghost-1");
        let post = core
            .create_object("post".into(), "ghost-1".into(), "post".into(), 3600, None)
            .unwrap();
        let comment = core
            .create_object("comment".into(), "ghost-1".into(), "a comment".into(), 60, Some(post.id.clone()))
            .unwrap();
        let reaction = core
            .create_object("reaction".into(), "ghost-1".into(), "👍".into(), 60, Some(comment.id.clone()))
            .unwrap();
        core.create_object("retraction".into(), "ghost-1".into(), "".into(), 60, Some(reaction.id.clone()))
            .unwrap();

        let feed = core.feed("ghost-1".into()).unwrap();
        assert!(
            feed[0].comments[0].reactions.is_empty(),
            "retracting a comment's reaction must work the same way as retracting a post's"
        );
    }
}
