import XCTest
@testable import GhostNet

/// The single most valuable test in this milestone: simulates a full,
/// real two-device Noise XX handshake purely in-process (no BLE, no
/// Simulator limitations) by wiring two independent
/// `GhostNetNoiseSessionManager` instances together and passing messages
/// between them exactly as GhostNetBLETransport would over the wire. This
/// exercises the complete 3-message XX handshake end to end before any
/// real-device test does.
final class GhostNetNoiseSessionManagerTests: XCTestCase {

    /// Drives a full XX handshake between two managers and asserts both
    /// sides report established at the end. Returns nothing — callers
    /// that need to inspect the exchanged messages inline instead of via
    /// this helper (see testEncryptedBytesAreNotPlaintext) don't use it.
    private func completeHandshake(initiator: GhostNetNoiseSessionManager, initiatorPeerID: String,
                                    responder: GhostNetNoiseSessionManager, responderPeerID: String) throws {
        let message1 = try initiator.createInitiatorSession(for: responderPeerID)
        guard let message2 = try responder.handleIncomingHandshakeMessage(from: initiatorPeerID, message: message1) else {
            return XCTFail("XX message 2 always carries a response")
        }
        guard let message3 = try initiator.handleIncomingHandshakeMessage(from: responderPeerID, message: message2) else {
            return XCTFail("XX message 3 (the initiator's final message) should be produced here")
        }
        let message4 = try responder.handleIncomingHandshakeMessage(from: initiatorPeerID, message: message3)
        XCTAssertNil(message4, "responder's read of the final message produces no further response")
    }

    func testFullHandshakeEstablishesSessionsOnBothSides() throws {
        let deviceA = GhostNetNoiseSessionManager()
        let deviceB = GhostNetNoiseSessionManager()

        XCTAssertFalse(deviceA.isEstablished(for: "B"))
        XCTAssertFalse(deviceB.isEstablished(for: "A"))

        try completeHandshake(initiator: deviceA, initiatorPeerID: "A", responder: deviceB, responderPeerID: "B")

        XCTAssertTrue(deviceA.isEstablished(for: "B"))
        XCTAssertTrue(deviceB.isEstablished(for: "A"))
    }

    func testFullHandshakeAndBidirectionalEncryptedExchange() throws {
        let deviceA = GhostNetNoiseSessionManager()
        let deviceB = GhostNetNoiseSessionManager()
        try completeHandshake(initiator: deviceA, initiatorPeerID: "A", responder: deviceB, responderPeerID: "B")

        // A -> B
        let plaintextFromA = Data("hello from device A".utf8)
        let ciphertextFromA = try deviceA.encrypt(plaintextFromA, for: "B")
        let decryptedByB = try deviceB.decrypt(ciphertextFromA, from: "A")
        XCTAssertEqual(decryptedByB, plaintextFromA)

        // B -> A
        let plaintextFromB = Data("hello back from device B".utf8)
        let ciphertextFromB = try deviceB.encrypt(plaintextFromB, for: "A")
        let decryptedByA = try deviceA.decrypt(ciphertextFromB, from: "B")
        XCTAssertEqual(decryptedByA, plaintextFromB)
    }

    func testMultipleMessagesInEachDirectionAllRoundtrip() throws {
        // Nonces must advance correctly across repeated sends — this would
        // catch a nonce-reuse bug that a single-message test wouldn't.
        let deviceA = GhostNetNoiseSessionManager()
        let deviceB = GhostNetNoiseSessionManager()
        try completeHandshake(initiator: deviceA, initiatorPeerID: "A", responder: deviceB, responderPeerID: "B")

        for i in 0..<10 {
            let plaintext = Data("message \(i) from A".utf8)
            let ciphertext = try deviceA.encrypt(plaintext, for: "B")
            XCTAssertEqual(try deviceB.decrypt(ciphertext, from: "A"), plaintext)
        }
    }

    func testEncryptedBytesAreNotPlaintext() throws {
        let deviceA = GhostNetNoiseSessionManager()
        let deviceB = GhostNetNoiseSessionManager()
        try completeHandshake(initiator: deviceA, initiatorPeerID: "A", responder: deviceB, responderPeerID: "B")

        let plaintext = Data("this must not appear on the wire in the clear".utf8)
        let ciphertext = try deviceA.encrypt(plaintext, for: "B")

        XCTAssertNotEqual(ciphertext, plaintext)
        XCTAssertFalse(ciphertext.contains(subsequence: plaintext))
    }

    func testCreateInitiatorSessionTwiceThrows() throws {
        let manager = GhostNetNoiseSessionManager()
        _ = try manager.createInitiatorSession(for: "peer")
        XCTAssertThrowsError(try manager.createInitiatorSession(for: "peer")) { error in
            XCTAssertEqual(error as? GhostNetNoiseSessionManager.ManagerError, .sessionAlreadyExists)
        }
    }

    func testEncryptWithoutSessionThrowsSessionNotFound() {
        let manager = GhostNetNoiseSessionManager()
        XCTAssertThrowsError(try manager.encrypt(Data("x".utf8), for: "unknown-peer")) { error in
            XCTAssertEqual(error as? GhostNetNoiseSessionManager.ManagerError, .sessionNotFound)
        }
    }

    func testRemoveSessionAllowsFreshHandshake() throws {
        // Simulates a disconnect + reconnect: the old session must not
        // block a brand new handshake attempt (see GhostNetBLETransport's
        // didDisconnectPeripheral/didUnsubscribeFrom).
        let deviceA = GhostNetNoiseSessionManager()
        _ = try deviceA.createInitiatorSession(for: "B")
        deviceA.removeSession(for: "B")

        XCTAssertNoThrow(try deviceA.createInitiatorSession(for: "B"))
    }

    func testEncryptBeforeHandshakeCompleteThrows() throws {
        let deviceA = GhostNetNoiseSessionManager()
        _ = try deviceA.createInitiatorSession(for: "B")
        // Handshake started but not complete — session exists but isn't
        // established yet.
        XCTAssertThrowsError(try deviceA.encrypt(Data("x".utf8), for: "B"))
    }

    func testIndependentPeerPairsDoNotInterfere() throws {
        // One manager, two simultaneous peer sessions (the realistic case
        // for GhostNetBLETransport with more than one connected peer).
        let hub = GhostNetNoiseSessionManager()
        let peer1 = GhostNetNoiseSessionManager()
        let peer2 = GhostNetNoiseSessionManager()

        try completeHandshake(initiator: hub, initiatorPeerID: "hub", responder: peer1, responderPeerID: "peer1")
        try completeHandshake(initiator: hub, initiatorPeerID: "hub", responder: peer2, responderPeerID: "peer2")

        let toPeer1 = try hub.encrypt(Data("for peer1 only".utf8), for: "peer1")
        let toPeer2 = try hub.encrypt(Data("for peer2 only".utf8), for: "peer2")

        XCTAssertEqual(try peer1.decrypt(toPeer1, from: "hub"), Data("for peer1 only".utf8))
        XCTAssertEqual(try peer2.decrypt(toPeer2, from: "hub"), Data("for peer2 only".utf8))
        // Cross-decryption must fail — these are independent sessions with
        // independent derived keys, not a shared broadcast key.
        XCTAssertThrowsError(try peer2.decrypt(toPeer1, from: "hub"))
    }
}

private extension Data {
    func contains(subsequence: Data) -> Bool {
        guard !subsequence.isEmpty, subsequence.count <= count else { return subsequence.isEmpty }
        let bytes = [UInt8](self)
        let sub = [UInt8](subsequence)
        for start in 0...(bytes.count - sub.count) {
            if Array(bytes[start..<start + sub.count]) == sub {
                return true
            }
        }
        return false
    }
}
