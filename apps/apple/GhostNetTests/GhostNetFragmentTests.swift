import XCTest
@testable import GhostNet

final class GhostNetFragmentTests: XCTestCase {

    func testSingleFragmentRoundTrips() {
        let payload = Data("hello ghost".utf8)
        let fragments = GhostNetOutboundFragmentPlanner.plan(payload, maxChunkSize: 100)
        XCTAssertEqual(fragments.count, 1)

        var buffer = GhostNetFragmentAssemblyBuffer()
        let header = GhostNetFragmentHeader(wireBytes: fragments[0])
        XCTAssertNotNil(header)
        let result = buffer.append(header!)

        guard case let .complete(reassembled) = result else {
            return XCTFail("single fragment should complete immediately")
        }
        XCTAssertEqual(reassembled, payload)
    }

    func testMultiFragmentRoundTripsInOrder() {
        let payload = Data((0..<500).map { UInt8($0 % 256) })
        let fragments = GhostNetOutboundFragmentPlanner.plan(payload, maxChunkSize: 50)
        XCTAssertGreaterThan(fragments.count, 1)

        var buffer = GhostNetFragmentAssemblyBuffer()
        var reassembled: Data?
        for wireBytes in fragments {
            let header = GhostNetFragmentHeader(wireBytes: wireBytes)!
            if case let .complete(data) = buffer.append(header) {
                reassembled = data
            }
        }
        XCTAssertEqual(reassembled, payload)
    }

    func testMultiFragmentRoundTripsOutOfOrder() {
        // BLE delivery across concurrent messages can interleave; a
        // transport that only worked with in-order fragments would be a
        // real-device-only bug this test catches without hardware.
        let payload = Data((0..<500).map { UInt8($0 % 256) })
        let fragments = GhostNetOutboundFragmentPlanner.plan(payload, maxChunkSize: 50).shuffled()

        var buffer = GhostNetFragmentAssemblyBuffer()
        var reassembled: Data?
        for wireBytes in fragments {
            let header = GhostNetFragmentHeader(wireBytes: wireBytes)!
            if case let .complete(data) = buffer.append(header) {
                reassembled = data
            }
        }
        XCTAssertEqual(reassembled, payload)
    }

    func testInterleavedConcurrentStreamsDoNotCrossContaminate() {
        let payloadA = Data("message A ".utf8 + Data(repeating: 0xAA, count: 200))
        let payloadB = Data("message B ".utf8 + Data(repeating: 0xBB, count: 200))
        let fragmentsA = GhostNetOutboundFragmentPlanner.plan(payloadA, maxChunkSize: 40, fragmentID: 1)
        let fragmentsB = GhostNetOutboundFragmentPlanner.plan(payloadB, maxChunkSize: 40, fragmentID: 2)

        var buffer = GhostNetFragmentAssemblyBuffer()
        var results: [Data] = []
        // Interleave: A0 B0 A1 B1 A2 B2 ...
        for i in 0..<max(fragmentsA.count, fragmentsB.count) {
            if i < fragmentsA.count, case let .complete(d) = buffer.append(GhostNetFragmentHeader(wireBytes: fragmentsA[i])!) {
                results.append(d)
            }
            if i < fragmentsB.count, case let .complete(d) = buffer.append(GhostNetFragmentHeader(wireBytes: fragmentsB[i])!) {
                results.append(d)
            }
        }

        XCTAssertTrue(results.contains(payloadA))
        XCTAssertTrue(results.contains(payloadB))
    }

    func testMalformedHeaderIsRejectedNotCrashed() {
        XCTAssertNil(GhostNetFragmentHeader(wireBytes: Data([0, 1, 2])))
        XCTAssertNil(GhostNetFragmentHeader(wireBytes: Data(repeating: 0xFF, count: 20)))
    }

    func testAssemblyBufferEvictsOldestWhenAtCapacity() {
        var buffer = GhostNetFragmentAssemblyBuffer(maxInFlight: 2)
        let now = Date()

        // Start 3 distinct 2-fragment streams, never completing any —
        // the 3rd start should evict the oldest (id: 1).
        _ = buffer.append(GhostNetFragmentHeader(fragmentID: 1, index: 0, total: 2, chunkData: Data([1])), now: now)
        _ = buffer.append(GhostNetFragmentHeader(fragmentID: 2, index: 0, total: 2, chunkData: Data([2])), now: now.addingTimeInterval(1))
        _ = buffer.append(GhostNetFragmentHeader(fragmentID: 3, index: 0, total: 2, chunkData: Data([3])), now: now.addingTimeInterval(2))

        // Completing stream 1 now should NOT complete (it was evicted) —
        // this re-starts it as a fresh 1-of-2 stream instead.
        let result = buffer.append(GhostNetFragmentHeader(fragmentID: 1, index: 1, total: 2, chunkData: Data([1])), now: now.addingTimeInterval(3))
        XCTAssertEqual(result, .incomplete)
    }

    func testEmptyPayloadPlansOneEmptyFragment() {
        let fragments = GhostNetOutboundFragmentPlanner.plan(Data(), maxChunkSize: 50)
        XCTAssertEqual(fragments.count, 1)

        var buffer = GhostNetFragmentAssemblyBuffer()
        let header = GhostNetFragmentHeader(wireBytes: fragments[0])!
        guard case let .complete(data) = buffer.append(header) else {
            return XCTFail("empty payload should still complete as a single fragment")
        }
        XCTAssertEqual(data, Data())
    }
}
