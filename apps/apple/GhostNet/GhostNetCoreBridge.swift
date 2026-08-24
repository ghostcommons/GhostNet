import Foundation

// Thin wrapper around the UniFFI-generated bindings for `ghostnet-core`
// (`apps/apple/Generated/ghostnet_core.swift`).
//
// Keep app code talking to `GhostNetStore`, not the generated bindings
// directly — if UniFFI's generated names/shapes shift slightly across
// versions, only this file should need to change.

enum GhostNetStoreError: Error {
    /// Surfaced distinctly (not just as `.underlying`) so callers can
    /// drive UI state off it directly — see `ContentView`'s Join/Leave
    /// flow — rather than string-matching a generic error.
    case notMember(String)
    case underlying(String)

    static func wrapping(_ error: Error) -> GhostNetStoreError {
        if case let GhostNetError.NotMember(scope) = error {
            return .notMember(scope)
        }
        return .underlying(String(describing: error))
    }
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
    /// Milestone 6: mutable, not fixed at `open` time — switching Ghosts
    /// (leave old + join new) updates this so `didReceive`'s
    /// "should I refresh the feed" check compares against whichever scope
    /// is actually current, without tearing down and rebuilding the BLE
    /// transport just because the displayed scope changed. Peer discovery
    /// isn't scope-dependent; only what we do with received objects is.
    var currentGhostScope: String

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
            throw GhostNetStoreError.wrapping(error)
        }
    }

    private init(core: GhostNetCore, transport: GhostNetTransport, ghostScope: String) {
        self.core = core
        self.transport = transport
        self.currentGhostScope = ghostScope
        transport.delegate = self
        transport.start()
    }

    func identityPublicKeyHex() -> String {
        core.identity().publicKeyHex
    }

    /// Milestone 6: manual join/leave/switch — there's no physical Ghost
    /// detection yet. `switch` isn't a separate core primitive; it's
    /// `leaveGhost` on the old scope followed by `joinGhost` on the new
    /// one, composed by the caller (`ContentView`).
    func joinGhost(_ ghostScope: String) throws {
        do {
            try core.joinGhost(ghostScope: ghostScope)
        } catch {
            throw GhostNetStoreError.wrapping(error)
        }
    }

    func leaveGhost(_ ghostScope: String) throws {
        do {
            try core.leaveGhost(ghostScope: ghostScope)
        } catch {
            throw GhostNetStoreError.wrapping(error)
        }
    }

    func isMember(_ ghostScope: String) -> Bool {
        core.isMember(ghostScope: ghostScope)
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
            throw GhostNetStoreError.wrapping(error)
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
            throw GhostNetStoreError.wrapping(error)
        }
    }

    /// Milestone 5: reacting to a post. `reactionType` is a free string at
    /// this layer (e.g. an emoji) — `ContentView` restricts it to a small
    /// fixed set, `ghostnet-core` doesn't.
    func createReaction(ghostScope: String, reactionType: String, ttlSeconds: Int64, parentID: String) throws -> GhostNetObject {
        do {
            let record = try core.createObject(
                objectType: "reaction", ghostScope: ghostScope, payload: reactionType,
                ttlSeconds: ttlSeconds, references: parentID)
            broadcast(record)
            return GhostNetObject(record: record)
        } catch {
            throw GhostNetStoreError.wrapping(error)
        }
    }

    /// Milestone 5: un-reacting — `reactionID` must be this device's own
    /// reaction object; `ghostnet-core` rejects retracting anyone else's
    /// (`create_object_rejects_retraction_from_different_author`).
    /// `ttlSeconds` only exists here for call-shape symmetry with the other
    /// create* methods — `ghostnet-core` always overrides it to exactly
    /// match the target reaction's own `expiresAt`, never shorter or
    /// longer (see `retraction_ttl_exactly_matches_target_reaction_regardless_of_requested_ttl`),
    /// so any valid positive value works.
    func createRetraction(ghostScope: String, reactionID: String) throws -> GhostNetObject {
        do {
            let record = try core.createObject(
                objectType: "retraction", ghostScope: ghostScope, payload: "",
                ttlSeconds: Self.retractionPlaceholderTTLSeconds, references: reactionID)
            broadcast(record)
            return GhostNetObject(record: record)
        } catch {
            throw GhostNetStoreError.wrapping(error)
        }
    }

    private static let retractionPlaceholderTTLSeconds: Int64 = 60

    func feed(ghostScope: String) throws -> [GhostNetFeedPost] {
        do {
            return try core.feed(ghostScope: ghostScope).map(GhostNetFeedPost.init(feedPost:))
        } catch {
            throw GhostNetStoreError.wrapping(error)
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
            guard record.ghostScope == currentGhostScope else { return }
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
/// ordered by `ghostnet-core`, nothing here walks it. `reactions` is this
/// specific comment's own tally — a reaction can target a comment or
/// nested reply exactly the way it targets a post.
struct GhostNetCommentNode: Identifiable {
    let comment: GhostNetObject
    let depth: Int
    let reactions: [GhostNetReactionTally]

    var id: String { comment.id }

    init(node: CommentNode) {
        comment = GhostNetObject(record: node.comment)
        depth = Int(node.depth)
        reactions = node.reactions.map(GhostNetReactionTally.init(tally:))
    }
}

/// One aggregated reaction count, decoupled from the generated
/// `ReactionTally` the same way everything else here decouples from its
/// generated counterpart. `ghostnet-core` has already resolved
/// react/retract/react-again history down to this single number — nothing
/// in `ContentView` re-derives it.
struct GhostNetReactionTally: Identifiable {
    let reactionType: String
    let count: Int

    var id: String { reactionType }

    init(tally: ReactionTally) {
        reactionType = tally.reactionType
        count = Int(tally.count)
    }
}

/// App-facing view of a `FeedPost` — a post with its comments already
/// threaded and its reactions already tallied (Milestone 5; always empty
/// before that).
struct GhostNetFeedPost: Identifiable {
    let post: GhostNetObject
    let comments: [GhostNetCommentNode]
    let reactions: [GhostNetReactionTally]

    var id: String { post.id }

    init(feedPost: FeedPost) {
        post = GhostNetObject(record: feedPost.post)
        comments = feedPost.comments.map(GhostNetCommentNode.init(node:))
        reactions = feedPost.reactions.map(GhostNetReactionTally.init(tally:))
    }
}
