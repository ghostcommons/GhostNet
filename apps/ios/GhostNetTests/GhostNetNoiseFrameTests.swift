import XCTest
@testable import GhostNet

final class GhostNetNoiseFrameTests: XCTestCase {

    func testPackUnpackRoundTripsHandshakeType() {
        let payload = Data("handshake bytes".utf8)
        let framed = GhostNetNoiseFrame.pack(.handshake, payload)
        let unpacked = GhostNetNoiseFrame.unpack(framed)

        XCTAssertEqual(unpacked?.type, .handshake)
        XCTAssertEqual(unpacked?.payload, payload)
    }

    func testPackUnpackRoundTripsEncryptedPayloadType() {
        let payload = Data("ciphertext bytes".utf8)
        let framed = GhostNetNoiseFrame.pack(.encryptedPayload, payload)
        let unpacked = GhostNetNoiseFrame.unpack(framed)

        XCTAssertEqual(unpacked?.type, .encryptedPayload)
        XCTAssertEqual(unpacked?.payload, payload)
    }

    func testPackUnpackRoundTripsEmptyPayload() {
        let framed = GhostNetNoiseFrame.pack(.handshake, Data())
        let unpacked = GhostNetNoiseFrame.unpack(framed)

        XCTAssertEqual(unpacked?.type, .handshake)
        XCTAssertEqual(unpacked?.payload, Data())
    }

    func testUnpackRejectsEmptyData() {
        XCTAssertNil(GhostNetNoiseFrame.unpack(Data()))
    }

    func testUnpackRejectsUnknownTypeTag() {
        let garbage = Data([0xFF]) + Data("whatever".utf8)
        XCTAssertNil(GhostNetNoiseFrame.unpack(garbage))
    }

    func testDifferentFrameTypesProduceDifferentWireBytes() {
        let payload = Data("same payload".utf8)
        let handshakeFramed = GhostNetNoiseFrame.pack(.handshake, payload)
        let encryptedFramed = GhostNetNoiseFrame.pack(.encryptedPayload, payload)
        XCTAssertNotEqual(handshakeFramed, encryptedFramed)
        XCTAssertEqual(handshakeFramed.first, GhostNetNoiseFrameType.handshake.rawValue)
        XCTAssertEqual(encryptedFramed.first, GhostNetNoiseFrameType.encryptedPayload.rawValue)
    }
}
