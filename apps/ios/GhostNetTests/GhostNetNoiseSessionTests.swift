import XCTest
import CryptoKit
@testable import GhostNet

final class GhostNetNoiseSessionTests: XCTestCase {

    /// XX message flow through `GhostNetNoiseSession.processHandshakeMessage`:
    /// msg1 = initiator.startHandshake()                      (initiator writes pattern 0)
    /// msg2 = responder.processHandshakeMessage(msg1)          (reads 0, writes 1 — not complete yet, non-nil)
    /// msg3 = initiator.processHandshakeMessage(msg2)          (reads 1 — not complete, writes 2 — NOW complete, non-nil)
    /// msg4 = responder.processHandshakeMessage(msg3)          (reads 2 — complete, returns nil)
    /// The initiator establishes when producing msg3; the responder
    /// establishes when consuming it (call that returns msg4 == nil).
    private func completeHandshake() throws -> (initiator: GhostNetNoiseSession, responder: GhostNetNoiseSession) {
        let initiator = GhostNetNoiseSession(peerID: "responder-peer", role: .initiator, localStaticKey: Curve25519.KeyAgreement.PrivateKey())
        let responder = GhostNetNoiseSession(peerID: "initiator-peer", role: .responder, localStaticKey: Curve25519.KeyAgreement.PrivateKey())

        let message1 = try initiator.startHandshake()
        guard let message2 = try responder.processHandshakeMessage(message1) else {
            XCTFail("responder's message 2 must not be nil")
            return (initiator, responder)
        }
        guard let message3 = try initiator.processHandshakeMessage(message2) else {
            XCTFail("initiator's message 3 must not be nil")
            return (initiator, responder)
        }
        let message4 = try responder.processHandshakeMessage(message3)
        XCTAssertNil(message4, "responder's final read produces no further response")

        return (initiator, responder)
    }

    func testStateTransitionsFromUninitializedToEstablished() throws {
        let initiator = GhostNetNoiseSession(peerID: "peer", role: .initiator, localStaticKey: Curve25519.KeyAgreement.PrivateKey())
        let responder = GhostNetNoiseSession(peerID: "peer", role: .responder, localStaticKey: Curve25519.KeyAgreement.PrivateKey())
        XCTAssertEqual(initiator.getState(), .uninitialized)
        XCTAssertFalse(initiator.isEstablished())

        let message1 = try initiator.startHandshake()
        XCTAssertEqual(initiator.getState(), .handshaking)

        let message2 = try XCTUnwrap(try responder.processHandshakeMessage(message1))
        let message3 = try XCTUnwrap(try initiator.processHandshakeMessage(message2))
        _ = try responder.processHandshakeMessage(message3)

        // The initiator establishes as soon as it produces message3 (see
        // completeHandshake()'s doc comment above).
        XCTAssertTrue(initiator.isEstablished())
        XCTAssertEqual(initiator.getState(), .established)
    }

    func testEncryptDecryptRoundTrip() throws {
        let (initiator, responder) = try completeHandshake()

        let plaintext = Data("across the mesh".utf8)
        let ciphertext = try initiator.encrypt(plaintext)
        let decrypted = try responder.decrypt(ciphertext)
        XCTAssertEqual(decrypted, plaintext)
    }

    func testBidirectionalEncryptDecrypt() throws {
        let (initiator, responder) = try completeHandshake()

        let fromInitiator = try initiator.encrypt(Data("initiator says hi".utf8))
        XCTAssertEqual(try responder.decrypt(fromInitiator), Data("initiator says hi".utf8))

        let fromResponder = try responder.encrypt(Data("responder says hi back".utf8))
        XCTAssertEqual(try initiator.decrypt(fromResponder), Data("responder says hi back".utf8))
    }

    func testEncryptBeforeEstablishedThrows() {
        let session = GhostNetNoiseSession(peerID: "peer", role: .initiator, localStaticKey: Curve25519.KeyAgreement.PrivateKey())
        XCTAssertThrowsError(try session.encrypt(Data("x".utf8))) { error in
            XCTAssertEqual(error as? GhostNetNoiseSessionError, .notEstablished)
        }
    }

    func testDecryptBeforeEstablishedThrows() {
        let session = GhostNetNoiseSession(peerID: "peer", role: .initiator, localStaticKey: Curve25519.KeyAgreement.PrivateKey())
        XCTAssertThrowsError(try session.decrypt(Data(repeating: 0, count: 32))) { error in
            XCTAssertEqual(error as? GhostNetNoiseSessionError, .notEstablished)
        }
    }

    func testStartHandshakeTwiceThrows() throws {
        let session = GhostNetNoiseSession(peerID: "peer", role: .initiator, localStaticKey: Curve25519.KeyAgreement.PrivateKey())
        _ = try session.startHandshake()
        XCTAssertThrowsError(try session.startHandshake()) { error in
            XCTAssertEqual(error as? GhostNetNoiseSessionError, .invalidState)
        }
    }

    func testOversizedPlaintextRejectedEvenWhenEstablished() throws {
        let (initiator, _) = try completeHandshake()
        let oversized = Data(repeating: 0x41, count: GhostNetNoiseSessionLimits.maxMessageSize + 1)
        XCTAssertThrowsError(try initiator.encrypt(oversized)) { error in
            XCTAssertEqual(error as? GhostNetNoiseSessionError, .messageTooLarge)
        }
    }

    func testResetClearsStateBackToUninitializedAndIsReusable() throws {
        let session = GhostNetNoiseSession(peerID: "peer", role: .initiator, localStaticKey: Curve25519.KeyAgreement.PrivateKey())
        _ = try session.startHandshake()
        XCTAssertEqual(session.getState(), .handshaking)

        session.reset()
        XCTAssertEqual(session.getState(), .uninitialized)
        XCTAssertFalse(session.isEstablished())

        // Must be usable again after reset (simulates a reconnect reusing
        // the same session object — though GhostNetNoiseSessionManager
        // actually creates a fresh instance rather than resetting one in
        // place; this confirms reset() itself leaves no stale state either
        // way).
        XCTAssertNoThrow(try session.startHandshake())
    }

    func testRemoteStaticPublicKeyAvailableAfterHandshake() throws {
        let initiatorKey = Curve25519.KeyAgreement.PrivateKey()
        let responderKey = Curve25519.KeyAgreement.PrivateKey()
        let initiator = GhostNetNoiseSession(peerID: "responder", role: .initiator, localStaticKey: initiatorKey)
        let responder = GhostNetNoiseSession(peerID: "initiator", role: .responder, localStaticKey: responderKey)

        let message1 = try initiator.startHandshake()
        let message2 = try XCTUnwrap(try responder.processHandshakeMessage(message1))
        let message3 = try XCTUnwrap(try initiator.processHandshakeMessage(message2))
        _ = try responder.processHandshakeMessage(message3)

        XCTAssertEqual(initiator.getRemoteStaticPublicKey()?.rawRepresentation, responderKey.publicKey.rawRepresentation)
        XCTAssertEqual(responder.getRemoteStaticPublicKey()?.rawRepresentation, initiatorKey.publicKey.rawRepresentation)
    }
}
