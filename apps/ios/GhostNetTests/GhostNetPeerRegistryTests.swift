import XCTest
@testable import GhostNet

final class GhostNetPeerRegistryTests: XCTestCase {

    func testNewPeerIsNotConnectedUntilALinkIsMarkedUp() {
        var registry = GhostNetPeerRegistry()
        registry.updateLastSeen("peer-1", at: Date()) // no-op: unknown peer
        XCTAssertFalse(registry.isConnected("peer-1"))
    }

    func testCentralLinkAloneMeansConnected() {
        var registry = GhostNetPeerRegistry()
        registry.markCentralLinkUp("peer-1")
        XCTAssertTrue(registry.isConnected("peer-1"))
        XCTAssertEqual(registry.connectedPeerIDs, ["peer-1"])
    }

    func testPeripheralLinkAloneMeansConnected() {
        var registry = GhostNetPeerRegistry()
        registry.markPeripheralLinkUp("peer-1")
        XCTAssertTrue(registry.isConnected("peer-1"))
    }

    func testStaysConnectedWhenOneOfTwoLinksDrops() {
        // The redundant-dual-link scenario documented in
        // GhostNetBLETransport.swift: both central and peripheral links up,
        // one drops — should still read as connected via the other.
        var registry = GhostNetPeerRegistry()
        registry.markCentralLinkUp("peer-1")
        registry.markPeripheralLinkUp("peer-1")
        registry.markCentralLinkDown("peer-1")
        XCTAssertTrue(registry.isConnected("peer-1"), "peripheral link should keep the peer connected")
    }

    func testDisconnectedOnlyWhenBothLinksDrop() {
        var registry = GhostNetPeerRegistry()
        registry.markCentralLinkUp("peer-1")
        registry.markPeripheralLinkUp("peer-1")
        registry.markCentralLinkDown("peer-1")
        registry.markPeripheralLinkDown("peer-1")
        XCTAssertFalse(registry.isConnected("peer-1"))
    }

    func testSnapshotsReflectConnectionState() {
        var registry = GhostNetPeerRegistry()
        registry.markCentralLinkUp("peer-1")
        registry.markCentralLinkUp("peer-2")
        registry.markCentralLinkDown("peer-2")

        let snapshots = registry.snapshots().sorted { $0.peerID < $1.peerID }
        XCTAssertEqual(snapshots.map(\.peerID), ["peer-1", "peer-2"])
        XCTAssertEqual(snapshots.map(\.isConnected), [true, false])
    }

    func testRemoveStaleDropsOnlyDisconnectedPeersPastCutoff() {
        var registry = GhostNetPeerRegistry()
        let now = Date()

        registry.markCentralLinkUp("connected-peer", now: now)
        registry.markCentralLinkUp("stale-disconnected-peer", now: now)
        registry.markCentralLinkDown("stale-disconnected-peer", now: now)
        registry.markCentralLinkUp("recent-disconnected-peer", now: now)
        registry.markCentralLinkDown("recent-disconnected-peer", now: now.addingTimeInterval(90))

        let removed = registry.removeStale(notSeenSince: now.addingTimeInterval(60))

        XCTAssertEqual(removed, ["stale-disconnected-peer"])
        XCTAssertTrue(registry.isConnected("connected-peer"), "still-connected peers must never be removed regardless of lastSeen")
        XCTAssertFalse(registry.isConnected("recent-disconnected-peer"))
        XCTAssertNotNil(registry.snapshots().first { $0.peerID == "recent-disconnected-peer" })
    }
}
