import Foundation

// GhostNet-native peer registry — not adapted from bitchat's
// BLEPeerRegistry/BLEPeerRegistryStore. Those are built around `PeerID`,
// nicknames, `PeerCapabilities`, and TOFU signing-key pinning across
// announces; GhostNet has none of that yet (no announce protocol in
// Milestone 2 — see docs/bitchat-lift-plan.md's 2026-08-17 addendum). This
// is the ~10% of BLEPeerRegistry's shape GhostNet actually needs: track
// which peers currently have a live link and when they were last seen.
//
// A "peer" here is a BLE connection handle (a `CBPeripheral`/`CBCentral`
// identifier), not a persistent identity — that distinction matters:
// GhostNet's real identity is the Ed25519 key inside each
// `SignedObjectRecord`, verified independently by ghostnet-core regardless
// of which transport link carried the bytes.
//
// Because GhostNet devices act as both BLE central and peripheral
// simultaneously (see GhostNetBLETransport), the same physical peer can
// show up as two independent links if both sides discover each other at
// about the same time — one where we're central (connected to their
// peripheral) and one where we're peripheral (they're subscribed to us).
// This registry tracks both link directions per peer ID and reports
// "connected" if either is up. It does not deduplicate the resulting
// redundant traffic (bitchat's BLERedundantLinkPolicy handles that,
// explicitly deferred as a relay/multi-link concern past Milestone 2's
// single-hop scope) — but that's a harmless inefficiency, not a
// correctness issue, since ghostnet-core's `ingest_object` already dedupes
// by content-hash id.

struct GhostNetPeerLinkInfo: Equatable {
    let peerID: String
    var hasCentralLink: Bool
    var hasPeripheralLink: Bool
    var lastSeen: Date

    var isConnected: Bool {
        hasCentralLink || hasPeripheralLink
    }
}

struct GhostNetPeerRegistry {
    private var peers: [String: GhostNetPeerLinkInfo] = [:]

    var isEmpty: Bool { peers.isEmpty }
    var connectedPeerIDs: [String] { peers.values.filter(\.isConnected).map(\.peerID) }

    func isConnected(_ peerID: String) -> Bool {
        peers[peerID]?.isConnected ?? false
    }

    func snapshots() -> [GhostNetPeerSnapshot] {
        peers.values.map {
            GhostNetPeerSnapshot(peerID: $0.peerID, isConnected: $0.isConnected, lastSeen: $0.lastSeen)
        }
    }

    private mutating func withPeer(_ peerID: String, now: Date, _ mutate: (inout GhostNetPeerLinkInfo) -> Void) {
        var info = peers[peerID] ?? GhostNetPeerLinkInfo(
            peerID: peerID, hasCentralLink: false, hasPeripheralLink: false, lastSeen: now
        )
        info.lastSeen = now
        mutate(&info)
        peers[peerID] = info
    }

    mutating func markCentralLinkUp(_ peerID: String, now: Date = Date()) {
        withPeer(peerID, now: now) { $0.hasCentralLink = true }
    }

    mutating func markCentralLinkDown(_ peerID: String, now: Date = Date()) {
        withPeer(peerID, now: now) { $0.hasCentralLink = false }
    }

    mutating func markPeripheralLinkUp(_ peerID: String, now: Date = Date()) {
        withPeer(peerID, now: now) { $0.hasPeripheralLink = true }
    }

    mutating func markPeripheralLinkDown(_ peerID: String, now: Date = Date()) {
        withPeer(peerID, now: now) { $0.hasPeripheralLink = false }
    }

    mutating func updateLastSeen(_ peerID: String, at date: Date) {
        guard peers[peerID] != nil else { return }
        peers[peerID]?.lastSeen = date
    }

    /// Drops peers with no live link that haven't been seen recently —
    /// keeps the registry from growing unbounded as devices wander in and
    /// out of range over a long session. Returns the removed peer IDs so
    /// the caller can emit `.peerLost` events.
    @discardableResult
    mutating func removeStale(notSeenSince cutoff: Date) -> [String] {
        let staleIDs = peers.values
            .filter { !$0.isConnected && $0.lastSeen < cutoff }
            .map(\.peerID)
        for id in staleIDs {
            peers.removeValue(forKey: id)
        }
        return staleIDs
    }
}
