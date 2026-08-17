import XCTest
@testable import GhostNet

final class GhostNetConnectionSchedulerTests: XCTestCase {

    private func candidate(
        id: String = "p1", rssi: Int = -50, isConnectable: Bool = true, discoveredAt: Date = Date()
    ) -> GhostNetConnectionCandidate<String> {
        // `Peripheral` is generic; a plain String stand-in keeps these
        // tests decoupled from CoreBluetooth (which the Simulator can't
        // exercise anyway).
        GhostNetConnectionCandidate(peripheral: id, peripheralID: id, rssi: rssi, isConnectable: isConnectable, discoveredAt: discoveredAt)
    }

    func testIgnoresNonConnectableCandidates() {
        let scheduler = GhostNetConnectionScheduler<String>()
        let decision = scheduler.handleDiscovery(
            candidate(isConnectable: false), connectedOrConnectingCount: 0,
            existingState: nil, peripheralState: .disconnected, now: Date()
        )
        XCTAssertEqual(decision, .ignore)
    }

    func testConnectsToAStrongNewCandidateWhenBelowLinkCap() {
        let scheduler = GhostNetConnectionScheduler<String>(maxCentralLinks: 6, connectRateLimitInterval: 0)
        let decision = scheduler.handleDiscovery(
            candidate(rssi: -50), connectedOrConnectingCount: 0,
            existingState: nil, peripheralState: .disconnected, now: Date()
        )
        XCTAssertEqual(decision, .connectNow)
    }

    func testQueuesWhenAtOrAboveMaxLinks() {
        let scheduler = GhostNetConnectionScheduler<String>(maxCentralLinks: 1, connectRateLimitInterval: 0)
        let decision = scheduler.handleDiscovery(
            candidate(), connectedOrConnectingCount: 1,
            existingState: nil, peripheralState: .disconnected, now: Date()
        )
        XCTAssertEqual(decision, .queued)
        XCTAssertEqual(scheduler.candidateCount, 1)
    }

    func testQueuesWhenBelowDynamicRSSIThreshold() {
        let scheduler = GhostNetConnectionScheduler<String>(dynamicRSSIThreshold: -90)
        let decision = scheduler.handleDiscovery(
            candidate(rssi: -95), connectedOrConnectingCount: 0,
            existingState: nil, peripheralState: .disconnected, now: Date()
        )
        XCTAssertEqual(decision, .queued)
    }

    func testIgnoresRediscoveryWhileAlreadyConnected() {
        let scheduler = GhostNetConnectionScheduler<String>(connectRateLimitInterval: 0)
        let state = GhostNetExistingConnectionState(isConnecting: false, isConnected: true, lastConnectionAttempt: nil)
        let decision = scheduler.handleDiscovery(
            candidate(), connectedOrConnectingCount: 1,
            existingState: state, peripheralState: .connected, now: Date()
        )
        XCTAssertEqual(decision, .ignore)
    }

    func testIgnoresRapidRediscoveryRightAfterAConnectAttempt() {
        let scheduler = GhostNetConnectionScheduler<String>(connectRateLimitInterval: 0)
        let now = Date()
        let state = GhostNetExistingConnectionState(isConnecting: true, isConnected: false, lastConnectionAttempt: now)
        let decision = scheduler.handleDiscovery(
            candidate(), connectedOrConnectingCount: 1,
            existingState: state, peripheralState: .connecting, now: now.addingTimeInterval(0.5)
        )
        XCTAssertEqual(decision, .ignore)
    }

    func testGlobalRateLimitDelaysBackToBackConnects() {
        let scheduler = GhostNetConnectionScheduler<String>(connectRateLimitInterval: 1.0)
        let now = Date()
        scheduler.recordConnectionAttempt(at: now)

        let decision = scheduler.handleDiscovery(
            candidate(id: "p2"), connectedOrConnectingCount: 0,
            existingState: nil, peripheralState: .disconnected, now: now.addingTimeInterval(0.1)
        )
        guard case .scheduleRetry = decision else {
            return XCTFail("expected a scheduled retry within the rate-limit window, got \(decision)")
        }
    }

    func testNextCandidatePrefersStrongerSignal() {
        let scheduler = GhostNetConnectionScheduler<String>(connectRateLimitInterval: 0)
        let now = Date()
        scheduler.enqueue(candidate(id: "weak", rssi: -80, discoveredAt: now))
        scheduler.enqueue(candidate(id: "strong", rssi: -40, discoveredAt: now))

        let decision = scheduler.nextCandidate(
            connectedOrConnectingCount: 0, isAlreadyConnectingOrConnected: { _ in false }, now: now
        )
        guard case let .connect(chosen) = decision else {
            return XCTFail("expected a connect decision, got \(decision)")
        }
        XCTAssertEqual(chosen.peripheralID, "strong")
    }

    func testNextCandidateReturnsNoneWhenAtLinkCap() {
        let scheduler = GhostNetConnectionScheduler<String>(maxCentralLinks: 2)
        let decision = scheduler.nextCandidate(
            connectedOrConnectingCount: 2, isAlreadyConnectingOrConnected: { _ in false }, now: Date()
        )
        guard case .none = decision else {
            return XCTFail("expected .none once at the link cap, got \(decision)")
        }
    }

    func testResetClearsQueueAndBackoffState() {
        let scheduler = GhostNetConnectionScheduler<String>()
        scheduler.enqueue(candidate())
        scheduler.recordConnectionTimeout(peripheralID: "p1", at: Date())
        XCTAssertEqual(scheduler.candidateCount, 1)

        scheduler.reset()
        XCTAssertEqual(scheduler.candidateCount, 0)
    }
}
