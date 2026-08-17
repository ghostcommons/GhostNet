import XCTest
@testable import GhostNet

final class GhostNetScanDutyPolicyTests: XCTestCase {

    func testStaysContinuousWhenIsolatedOrSparselyConnected() {
        // connectedCount <= 2 always forces continuous, even with duty
        // cycling enabled — a lone device in a crowd must stay maximally
        // discoverable (concept doc §17 vs. "usefulness at low density").
        let plan = GhostNetScanDutyPolicy.plan(
            dutyEnabled: true, appIsActive: true, connectedCount: 2, hasRecentTraffic: false
        )
        XCTAssertEqual(plan, .continuous)
    }

    func testStaysContinuousWithRecentTrafficEvenWhenDenselyConnected() {
        let plan = GhostNetScanDutyPolicy.plan(
            dutyEnabled: true, appIsActive: true, connectedCount: 10, hasRecentTraffic: true
        )
        XCTAssertEqual(plan, .continuous)
    }

    func testStaysContinuousWhenDutyCyclingDisabled() {
        let plan = GhostNetScanDutyPolicy.plan(
            dutyEnabled: false, appIsActive: true, connectedCount: 10, hasRecentTraffic: false
        )
        XCTAssertEqual(plan, .continuous)
    }

    func testDutyCyclesWhenDenselyConnectedAndIdle() {
        let plan = GhostNetScanDutyPolicy.plan(
            dutyEnabled: true, appIsActive: true, connectedCount: 5, hasRecentTraffic: false,
            highDegreeThreshold: 4
        )
        guard case .dutyCycle = plan else {
            return XCTFail("expected duty cycling once above the high-degree threshold")
        }
    }

    func testUsesDenseTimingAtOrAboveThreshold() {
        let plan = GhostNetScanDutyPolicy.plan(
            dutyEnabled: true, appIsActive: true, connectedCount: 4, hasRecentTraffic: false,
            highDegreeThreshold: 4, denseOnDuration: 1.0, denseOffDuration: 2.0,
            sparseOnDuration: 9.0, sparseOffDuration: 9.0
        )
        XCTAssertEqual(plan, .dutyCycle(onDuration: 1.0, offDuration: 2.0))
    }

    func testUsesSparseTimingBelowThreshold() {
        let plan = GhostNetScanDutyPolicy.plan(
            dutyEnabled: true, appIsActive: true, connectedCount: 3, hasRecentTraffic: false,
            highDegreeThreshold: 4, denseOnDuration: 1.0, denseOffDuration: 2.0,
            sparseOnDuration: 9.0, sparseOffDuration: 8.0
        )
        XCTAssertEqual(plan, .dutyCycle(onDuration: 9.0, offDuration: 8.0))
    }
}
