import Foundation

// Transport abstraction — modeled on bitchat's `Transport.swift` shape
// (see docs/bitchat-lift-plan.md), trimmed to what GhostNet actually needs.
// GhostNet's own invariant: "GhostNet has transports; GhostNet is not a
// transport" — nothing above this protocol should know or care whether
// it's talking to BLE, Wi-Fi Aware, or LAN.
//
// As of Milestone 2, `GhostNetBLETransport.swift` is the real
// implementation (single-hop BLE, no Noise encryption yet — see that
// file's header for full scope notes and docs/bitchat-lift-plan.md's
// 2026-08-17 addendum for what was and wasn't adapted from bitchat).

struct GhostNetPeerSnapshot: Equatable {
    let peerID: String
    let isConnected: Bool
    let lastSeen: Date
}

enum GhostNetTransportEvent {
    case peerDiscovered(GhostNetPeerSnapshot)
    case peerLost(peerID: String)
    /// Raw bytes of a `SignedObjectRecord`, CBOR-encoded, received from a
    /// peer. The transport layer does not parse or validate these — that's
    /// `ghostnet-core`'s job (`GhostNetCore.ingestObject`). The transport's
    /// only responsibility is getting bytes from one device to another.
    case objectBytesReceived(peerID: String, bytes: Data)
}

protocol GhostNetTransportDelegate: AnyObject {
    func didReceive(_ event: GhostNetTransportEvent)
}

protocol GhostNetTransport: AnyObject {
    var delegate: GhostNetTransportDelegate? { get set }
    var localPeerID: String { get }

    func start()
    func stop()

    func currentPeers() -> [GhostNetPeerSnapshot]

    /// Send raw object bytes to a specific peer, or broadcast to all
    /// connected peers if `peerID` is nil. "Broadcast" means every direct
    /// link this device currently has — there is no multi-hop relay/fanout
    /// yet (single-hop only through Milestone 2).
    func send(objectBytes: Data, to peerID: String?)
}
