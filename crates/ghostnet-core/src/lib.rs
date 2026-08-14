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
//! NOTE: this crate has not been compiled in this repo yet. It was written
//! in a sandbox with no Rust toolchain available (network access to
//! rustup/crates.io was blocked). Run `cargo build && cargo test` as the
//! first real step — see README.md for the dependency-version snag to
//! expect on that first build.

uniffi::setup_scaffolding!();

use rand::rngs::OsRng;
use ed25519_dalek::{Signature, Signer, SigningKey, Verifier, VerifyingKey};
use rusqlite::Connection;
use serde::Serialize;
use sha2::{Digest, Sha256};
use std::sync::{Arc, Mutex};
use std::time::{SystemTime, UNIX_EPOCH};

/// Bump whenever the wire/object format changes in a way older clients
/// can't parse. Keep this even though there's only one client today —
/// see CLAUDE.md invariant on versioning from commit one.
pub const PROTOCOL_VERSION: u32 = 1;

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
#[derive(Debug, Clone, uniffi::Record)]
pub struct SignedObjectRecord {
    pub id: String,
    pub object_type: String,
    pub author_public_key_hex: String,
    pub created_at: i64,
    pub expires_at: Option<i64>,
    pub ghost_scope: String,
    pub payload: String,
    pub signature_hex: String,
}

/// Fields that are actually signed and hashed. `id` and `signature_hex` are
/// derived from this, not part of it — including them would be circular.
#[derive(Serialize)]
struct CanonicalFields<'a> {
    protocol_version: u32,
    object_type: &'a str,
    author_public_key_hex: &'a str,
    created_at: i64,
    expires_at: Option<i64>,
    ghost_scope: &'a str,
    payload: &'a str,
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
                expires_at INTEGER,
                ghost_scope TEXT NOT NULL,
                payload TEXT NOT NULL,
                signature_hex TEXT NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_objects_scope_created
                ON objects (ghost_scope, created_at DESC);
            CREATE TABLE IF NOT EXISTS identity (
                id INTEGER PRIMARY KEY CHECK (id = 0),
                signing_key_bytes BLOB NOT NULL
            );",
        )
        .map_err(|e| GhostNetError::Storage(e.to_string()))?;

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

    /// Author, sign, and persist a new object locally. `ttl_seconds` of
    /// `None` means no expiry (use sparingly — content should expire by
    /// default per the concept doc's ephemerality philosophy).
    pub fn create_object(
        &self,
        object_type: String,
        ghost_scope: String,
        payload: String,
        ttl_seconds: Option<i64>,
    ) -> Result<SignedObjectRecord, GhostNetError> {
        let state = self.inner.lock().expect("core mutex poisoned");
        let now = now_unix();
        let expires_at = ttl_seconds.map(|ttl| now + ttl);
        let author_public_key_hex = hex::encode(state.signing_key.verifying_key().to_bytes());

        let fields = CanonicalFields {
            protocol_version: PROTOCOL_VERSION,
            object_type: &object_type,
            author_public_key_hex: &author_public_key_hex,
            created_at: now,
            expires_at,
            ghost_scope: &ghost_scope,
            payload: &payload,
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
        };
        insert_record(&state.db, &record)?;
        Ok(record)
    }

    /// Validate and persist an object received from a peer. Returns `true`
    /// if newly stored, `false` if it was a duplicate or already expired.
    /// Returns an error only for objects that fail validation (bad
    /// signature, tampered content, malformed fields) — these should never
    /// be re-propagated to other peers.
    pub fn ingest_object(&self, record: SignedObjectRecord) -> Result<bool, GhostNetError> {
        verify_record(&record)?;

        let now = now_unix();
        if let Some(exp) = record.expires_at {
            if exp <= now {
                return Ok(false);
            }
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
                "SELECT id, object_type, author_public_key_hex, created_at, expires_at, ghost_scope, payload, signature_hex
                 FROM objects
                 WHERE ghost_scope = ?1 AND (expires_at IS NULL OR expires_at > ?2)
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
            .execute(
                "DELETE FROM objects WHERE expires_at IS NOT NULL AND expires_at <= ?1",
                [now],
            )
            .map_err(|e| GhostNetError::Storage(e.to_string()))?;
        Ok(n as u32)
    }
}

fn insert_record(db: &Connection, r: &SignedObjectRecord) -> Result<(), GhostNetError> {
    db.execute(
        "INSERT OR IGNORE INTO objects
            (id, object_type, author_public_key_hex, created_at, expires_at, ghost_scope, payload, signature_hex)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
        rusqlite::params![
            r.id,
            r.object_type,
            r.author_public_key_hex,
            r.created_at,
            r.expires_at,
            r.ghost_scope,
            r.payload,
            r.signature_hex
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
        core.create_object("post".into(), "ghost-1".into(), "hello ghost".into(), None)
            .unwrap();
        let feed = core.feed("ghost-1".into()).unwrap();
        assert_eq!(feed.len(), 1);
        assert_eq!(feed[0].payload, "hello ghost");
    }

    #[test]
    fn feed_is_scoped_per_ghost() {
        let core = GhostNetCore::new(temp_db_path()).unwrap();
        core.create_object("post".into(), "ghost-1".into(), "in scope".into(), None)
            .unwrap();
        core.create_object("post".into(), "ghost-2".into(), "other ghost".into(), None)
            .unwrap();
        let feed = core.feed("ghost-1".into()).unwrap();
        assert_eq!(feed.len(), 1);
        assert_eq!(feed[0].payload, "in scope");
    }

    #[test]
    fn expired_object_excluded_from_feed() {
        let core = GhostNetCore::new(temp_db_path()).unwrap();
        core.create_object("post".into(), "ghost-1".into(), "short lived".into(), Some(-1))
            .unwrap();
        let feed = core.feed("ghost-1".into()).unwrap();
        assert!(feed.is_empty(), "expired object should not appear in the feed");
    }

    #[test]
    fn purge_expired_removes_rows() {
        let core = GhostNetCore::new(temp_db_path()).unwrap();
        core.create_object("post".into(), "ghost-1".into(), "will expire".into(), Some(-1))
            .unwrap();
        let removed = core.purge_expired().unwrap();
        assert_eq!(removed, 1);
    }

    #[test]
    fn tampered_payload_fails_ingest() {
        let core_a = GhostNetCore::new(temp_db_path()).unwrap();
        let mut record = core_a
            .create_object("post".into(), "ghost-1".into(), "original".into(), None)
            .unwrap();
        record.payload = "tampered".into();

        let core_b = GhostNetCore::new(temp_db_path()).unwrap();
        let result = core_b.ingest_object(record);
        assert!(result.is_err(), "tampering with the payload must invalidate the content hash");
    }

    #[test]
    fn valid_object_ingests_once_and_dedupes() {
        let core_a = GhostNetCore::new(temp_db_path()).unwrap();
        let record = core_a
            .create_object("post".into(), "ghost-1".into(), "shared".into(), None)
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
        let record = core_a
            .create_object("post".into(), "ghost-1".into(), "stale by the time it arrives".into(), Some(-5))
            .unwrap();

        let core_b = GhostNetCore::new(temp_db_path()).unwrap();
        let stored = core_b.ingest_object(record).unwrap();
        assert!(!stored);
        assert!(core_b.feed("ghost-1".into()).unwrap().is_empty());
    }
}
