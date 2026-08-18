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
//! (see `apps/ios/Transport/GhostNetBLETransport.swift` and
//! `docs/bitchat-lift-plan.md`).
//!
//! Milestone 3 (see `docs/carry-ttl-scope-semantics.md`) added object
//! references (so a comment/reaction can point at what it's about) and
//! made TTL mandatory and bounded: every object must expire, "no expiry"
//! is no longer representable, and a child object's TTL is clamped to its
//! parent's remaining lifetime at creation time. `PROTOCOL_VERSION` bumped
//! to 2 because `references` and the now-required `expires_at` are both
//! part of the signed canonical fields.

uniffi::setup_scaffolding!();

use rand::rngs::OsRng;
use ed25519_dalek::{Signature, Signer, SigningKey, Verifier, VerifyingKey};
use rusqlite::{Connection, OptionalExtension};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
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
        "post" | "comment" | "reaction" => DEFAULT_MAX_TTL_SECONDS,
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
    pub fn create_object(
        &self,
        object_type: String,
        ghost_scope: String,
        payload: String,
        ttl_seconds: i64,
        references: Option<String>,
    ) -> Result<SignedObjectRecord, GhostNetError> {
        let state = self.inner.lock().expect("core mutex poisoned");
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

    /// Local feed for a Ghost scope: non-expired objects, newest first.
    /// No ranking beyond recency yet — that's a later milestone.
    pub fn feed(&self, ghost_scope: String) -> Result<Vec<SignedObjectRecord>, GhostNetError> {
        let state = self.inner.lock().expect("core mutex poisoned");
        let now = now_unix();
        let mut stmt = state
            .db
            .prepare(
                "SELECT id, object_type, author_public_key_hex, created_at, expires_at, ghost_scope, payload, signature_hex, references_id
                 FROM objects
                 WHERE ghost_scope = ?1 AND expires_at > ?2
                 ORDER BY created_at DESC",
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

        let mut out = Vec::new();
        for r in rows {
            out.push(r.map_err(|e| GhostNetError::Storage(e.to_string()))?);
        }
        Ok(out)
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

    let mut expires_at = now + ttl_seconds;
    if let Some(parent_id) = &references {
        let parent = lookup_local_object(&state.db, parent_id)?
            .filter(|p| p.expires_at > now)
            .ok_or_else(|| {
                GhostNetError::InvalidObject(
                    "references must point to a locally known, unexpired object".into(),
                )
            })?;
        expires_at = expires_at.min(parent.expires_at);
    }

    let author_public_key_hex = hex::encode(state.signing_key.verifying_key().to_bytes());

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
        let core = GhostNetCore::new(temp_db_path()).unwrap();
        core.create_object("post".into(), "ghost-1".into(), "hello ghost".into(), 3600, None)
            .unwrap();
        let feed = core.feed("ghost-1".into()).unwrap();
        assert_eq!(feed.len(), 1);
        assert_eq!(feed[0].payload, "hello ghost");
    }

    #[test]
    fn feed_is_scoped_per_ghost() {
        let core = GhostNetCore::new(temp_db_path()).unwrap();
        core.create_object("post".into(), "ghost-1".into(), "in scope".into(), 3600, None)
            .unwrap();
        core.create_object("post".into(), "ghost-2".into(), "other ghost".into(), 3600, None)
            .unwrap();
        let feed = core.feed("ghost-1".into()).unwrap();
        assert_eq!(feed.len(), 1);
        assert_eq!(feed[0].payload, "in scope");
    }

    #[test]
    fn expired_object_excluded_from_feed() {
        // ttl_seconds must be positive now, so "already expired at
        // creation" is simulated via create_object_at with a `now` in the
        // past, not a negative ttl (create_object itself rejects those —
        // see ttl_below_minimum_rejected).
        let core = GhostNetCore::new(temp_db_path()).unwrap();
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
        let core_a = GhostNetCore::new(temp_db_path()).unwrap();
        let mut record = core_a
            .create_object("post".into(), "ghost-1".into(), "original".into(), 3600, None)
            .unwrap();
        record.payload = "tampered".into();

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
        let core_a = GhostNetCore::new(temp_db_path()).unwrap();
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
        let core_a = GhostNetCore::new(temp_db_path()).unwrap();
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

        let core_b = GhostNetCore::new(temp_db_path()).unwrap();
        let stored = core_b.ingest_object(record).unwrap();
        assert!(!stored);
        assert!(core_b.feed("ghost-1".into()).unwrap().is_empty());
    }

    #[test]
    fn wire_encode_decode_roundtrips() {
        let core = GhostNetCore::new(temp_db_path()).unwrap();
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
        let core_a = GhostNetCore::new(temp_db_path()).unwrap();
        let record = core_a
            .create_object("post".into(), "ghost-1".into(), "via BLE".into(), 3600, None)
            .unwrap();

        let bytes = encode_object(record).unwrap();
        let decoded = decode_object(bytes).unwrap();

        let core_b = GhostNetCore::new(temp_db_path()).unwrap();
        let stored = core_b.ingest_object(decoded).unwrap();
        assert!(stored);
        assert_eq!(core_b.feed("ghost-1".into()).unwrap()[0].payload, "via BLE");
    }

    #[test]
    fn tampered_bytes_decode_but_fail_ingest() {
        // decode_object only checks CBOR well-formedness, not authenticity —
        // this proves ingest_object is still the real gate even when the
        // tampering happens after the wire hop, not before it (see
        // tampered_payload_fails_ingest for the pre-encode case).
        let core_a = GhostNetCore::new(temp_db_path()).unwrap();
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
        let core = GhostNetCore::new(temp_db_path()).unwrap();
        let result = core.create_object("post".into(), "ghost-1".into(), "x".into(), 0, None);
        assert!(result.is_err(), "an object can't be born already-dead");
    }

    #[test]
    fn ttl_above_ceiling_rejected() {
        let core = GhostNetCore::new(temp_db_path()).unwrap();
        let result = core.create_object(
            "post".into(), "ghost-1".into(), "x".into(), DEFAULT_MAX_TTL_SECONDS + 1, None,
        );
        assert!(result.is_err(), "ttl_seconds must not exceed the ceiling for its object_type");
    }

    #[test]
    fn references_field_round_trips_over_wire() {
        let core = GhostNetCore::new(temp_db_path()).unwrap();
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
        let core_a = GhostNetCore::new(temp_db_path()).unwrap();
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
        let core_a = GhostNetCore::new(temp_db_path()).unwrap();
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
        let core = GhostNetCore::new(temp_db_path()).unwrap();
        let result = core.create_object(
            "comment".into(), "ghost-1".into(), "orphaned".into(), 60, Some("nonexistent-id".into()),
        );
        assert!(result.is_err(), "you can't reference something you don't have locally");
    }

    #[test]
    fn create_object_rejects_reference_to_expired_local_object() {
        let core = GhostNetCore::new(temp_db_path()).unwrap();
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
        let core = GhostNetCore::new(temp_db_path()).unwrap();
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
        let core = GhostNetCore::new(temp_db_path()).unwrap();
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
        let core_a = GhostNetCore::new(temp_db_path()).unwrap();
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
        let feed = core.feed("ghost-1".into()).unwrap();
        assert!(
            feed.iter().all(|r| r.id != "legacy-1"),
            "pre-mandatory-TTL rows with no expiry must be cleaned up, not crash feed()"
        );
    }
}
