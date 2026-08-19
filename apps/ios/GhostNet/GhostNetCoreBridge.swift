import Foundation

// Thin wrapper around the UniFFI-generated bindings for `ghostnet-core`
// (`apps/ios/Generated/ghostnet_core.swift`).
//
// Keep app code talking to `GhostNetStore`, not the generated bindings
// directly — if UniFFI's generated names/shapes shift slightly across
// versions, only this file should need to change.

enum GhostNetStoreError: Error {
    case underlying(String)
}

/// App-facing wrapper over the Rust core, plus (as of Milestone 2) the BLE
/// transport. One instance per app launch, backed by a SQLite file in the
/// app's Documents directory.
///
/// Wire-level object exchange: `encodeObject`/`decodeObject` (both
/// UniFFI-exported free functions from ghostnet-core, not methods on
/// `GhostNetCore`) do the CBOR framing; `ghostnet-core` owns that format
/// per CLAUDE.md's platform-ownership split, so this class never encodes
/// or decodes a `SignedObjectRecord` by hand. A newly created local post
/// is broadcast to all connected peers; bytes received from a peer are
/// decoded and handed to `ingestObject`, which re-verifies the signature —
/// this class trusts the transport for nothing except moving bytes.
final class GhostNetStore: GhostNetTransportDelegate {
    private let core: GhostNetCore
    private let transport: GhostNetTransport
    private let ghostScope: String

    /// Connected peer count, for the debug UI (concept doc §19: "peer
    /// discovery and a visible nearby-peer count"). Deliberately a plain
    /// callback rather than `@Published`/`ObservableObject` — this class
    /// is constructed after a throwing setup step (see `open`), which
    /// doesn't fit SwiftUI's `@StateObject` init pattern cleanly, and
    /// nothing else in this codebase uses Combine yet.
    private(set) var connectedPeerCount: Int = 0
    var onPeerCountChanged: ((Int) -> Void)?

    /// Fires when an object arrives from a peer and is newly stored, so
    /// the UI knows to refresh its feed query. `feed(ghostScope:)` stays
    /// the single source of truth, matching Milestone 1's "no ranking
    /// beyond recency, query on demand" design; this is just the
    /// "something changed" signal.
    var onObjectsChanged: (() -> Void)?

    static func open(ghostScope: String, transport: GhostNetTransport) throws -> GhostNetStore {
        let dbURL = try FileManager.default
            .url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("ghostnet.sqlite")

        do {
            let core = try GhostNetCore(dbPath: dbURL.path)
            return GhostNetStore(core: core, transport: transport, ghostScope: ghostScope)
        } catch {
            throw GhostNetStoreError.underlying(String(describing: error))
        }
    }

    private init(core: GhostNetCore, transport: GhostNetTransport, ghostScope: String) {
        self.core = core
        self.transport = transport
        self.ghostScope = ghostScope
        transport.delegate = self
        transport.start()
    }

    func identityPublicKeyHex() -> String {
        core.identity().publicKeyHex
    }

    /// `ttlSeconds` is required — every GhostNet object must expire (see
    /// docs/carry-ttl-scope-semantics.md), so there's no "no expiry" call
    /// path anywhere in this bridge.
    func createTextPost(ghostScope: String, text: String, ttlSeconds: Int64) throws -> GhostNetObject {
        do {
            let record = try core.createObject(
                objectType: "post", ghostScope: ghostScope, payload: text,
                ttlSeconds: ttlSeconds, references: nil)
            broadcast(record)
            return GhostNetObject(record: record)
        } catch {
            throw GhostNetStoreError.underlying(String(describing: error))
        }
    }

    /// Milestone 4: `parentID` is required — a comment always references
    /// what it's about, which may be a post (a depth-0 reply) or another
    /// comment (a depth-1+ reply — see `ContentView`'s per-comment reply
    /// boxes). `GhostNetCore` clamps its TTL to the parent's remaining
    /// lifetime and rejects the call if the parent isn't locally known and
    /// unexpired; see ghostnet-core's
    /// `create_object_rejects_reference_to_unknown_local_object`).
    func createComment(ghostScope: String, text: String, ttlSeconds: Int64, parentID: String) throws -> GhostNetObject {
        do {
            let record = try core.createObject(
                objectType: "comment", ghostScope: ghostScope, payload: text,
                ttlSeconds: ttlSeconds, references: parentID)
            broadcast(record)
            return GhostNetObject(record: record)
        } catch {
            throw GhostNetStoreError.underlying(String(describing: error))
        }
    }

    func feed(ghostScope: String) throws -> [GhostNetFeedPost] {
        do {
            return try core.feed(ghostScope: ghostScope).map(GhostNetFeedPost.init(feedPost:))
        } catch {
            throw GhostNetStoreError.underlying(String(describing: error))
        }
    }

    private func broadcast(_ record: SignedObjectRecord) {
        guard let bytes = try? encodeObject(record: record) else { return }
        transport.send(objectBytes: bytes, to: nil)
    }

    // MARK: - GhostNetTransportDelegate

    func didReceive(_ event: GhostNetTransportEvent) {
        switch event {
        case .peerDiscovered, .peerLost:
            let count = transport.currentPeers().filter(\.isConnected).count
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.connectedPeerCount = count
                self.onPeerCountChanged?(count)
            }

        case .objectBytesReceived(_, let bytes):
            // decode_object only checks CBOR well-formedness; ingest_object
            // is the real gate (content-hash + signature verification) —
            // see ghostnet-core's decoded_wire_object_still_ingests_and_verifies
            // and tampered_bytes_decode_but_fail_ingest tests.
            guard let record = try? decodeObject(bytes: bytes) else { return }
            guard let stored = try? core.ingestObject(record: record), stored else { return }
            guard record.ghostScope == ghostScope else { return }
            DispatchQueue.main.async { [weak self] in
                self?.onObjectsChanged?()
            }
        }
    }
}

/// App-facing view of a `SignedObjectRecord`, decoupled from the generated
/// UniFFI type so SwiftUI views don't import generated code directly.
struct GhostNetObject: Identifiable {
    let id: String
    let objectType: String
    let authorPublicKeyHex: String
    let createdAt: Date
    let expiresAt: Date
    let ghostScope: String
    let payload: String

    init(record: SignedObjectRecord) {
        id = record.id
        objectType = record.objectType
        authorPublicKeyHex = record.authorPublicKeyHex
        createdAt = Date(timeIntervalSince1970: TimeInterval(record.createdAt))
        expiresAt = Date(timeIntervalSince1970: TimeInterval(record.expiresAt))
        ghostScope = record.ghostScope
        payload = record.payload
    }
}

/// One node in a threaded comment reply tree, decoupled from the generated
/// `CommentNode` the same way `GhostNetObject` decouples from
/// `SignedObjectRecord`. `depth` (0 = direct reply to the post) drives
/// indentation in `ContentView` — the tree is already flattened and
/// ordered by `ghostnet-core`, nothing here walks it.
struct GhostNetCommentNode: Identifiable {
    let comment: GhostNetObject
    let depth: Int

    var id: String { comment.id }

    init(node: CommentNode) {
        comment = GhostNetObject(record: node.comment)
        depth = Int(node.depth)
    }
}

/// App-facing view of a `FeedPost` — a post with its comments already
/// threaded. Reaction tallies aren't surfaced yet (always empty until
/// Milestone 5 builds reactions) — left off this wrapper entirely rather
/// than exposed as a permanently-empty array nothing reads.
struct GhostNetFeedPost: Identifiable {
    let post: GhostNetObject
    let comments: [GhostNetCommentNode]

    var id: String { post.id }

    init(feedPost: FeedPost) {
        post = GhostNetObject(record: feedPost.post)
        comments = feedPost.comments.map(GhostNetCommentNode.init(node:))
    }
}
