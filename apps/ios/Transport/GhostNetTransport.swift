import Foundation

// Transport abstraction — modeled on bitchat's `Transport.swift` shape
// (see docs/bitchat-lift-plan.md), trimmed to what GhostNet actually needs
// right now. GhostNet's own invariant: "GhostNet has transports; GhostNet
// is not a transport" — nothing above this protocol should know or care
// whether it's talking to BLE, Wi-Fi Aware, or LAN.
//
// No real implementation yet. The real one is adapted from bitchat's
// BLE/* files (BLEPeerRegistry, BLEFragment*, BLEConnectionScheduler,
// BLEFanoutSelector, NoiseEncryptionService — see the lift plan doc for the
// exact list) and requires Xcode + a real device to build and validate.
// `MockTransport` below exists only so the app target compiles before that
// work lands.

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

    /// Send raw object bytes to a specific peer (or broadcast if `peerID`
    /// is nil, once relay/fanout is implemented).
    func send(objectBytes: Data, to peerID: String?)
}

/// Placeholder — does nothing. Swap for the bitchat-derived BLE transport
/// once that adaptation work is done (docs/bitchat-lift-plan.md).
final class MockTransport: GhostNetTransport {
    weak var delegate: GhostNetTransportDelegate?
    let localPeerID: String = UUID().uuidString

    func start() {}
    func stop() {}
    func currentPeers() -> [GhostNetPeerSnapshot] { [] }
    func send(objectBytes: Data, to peerID: String?) {}
}
