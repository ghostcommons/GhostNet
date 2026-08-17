import XCTest
import CryptoKit
@testable import GhostNet

final class GhostNetNoiseProtocolTests: XCTestCase {

    private func runXXHandshake() throws -> (initiator: GhostNetNoiseHandshakeState, responder: GhostNetNoiseHandshakeState) {
        let initiatorKey = Curve25519.KeyAgreement.PrivateKey()
        let responderKey = Curve25519.KeyAgreement.PrivateKey()
        let initiator = GhostNetNoiseHandshakeState(role: .initiator, localStaticKey: initiatorKey)
        let responder = GhostNetNoiseHandshakeState(role: .responder, localStaticKey: responderKey)

        let message1 = try initiator.writeMessage()
        _ = try responder.readMessage(message1)

        let message2 = try responder.writeMessage()
        _ = try initiator.readMessage(message2)

        let message3 = try initiator.writeMessage()
        _ = try responder.readMessage(message3)

        return (initiator, responder)
    }

    func testHandshakeCompletesAndDerivesMatchingTransportCiphers() throws {
        let (initiator, responder) = try runXXHandshake()

        XCTAssertTrue(initiator.isHandshakeComplete())
        XCTAssertTrue(responder.isHandshakeComplete())

        let initiatorCiphers = try initiator.getTransportCiphers(useExtractedNonce: true)
        let responderCiphers = try responder.getTransportCiphers(useExtractedNonce: true)

        let plaintext = Data("across the mesh".utf8)
        let ciphertext = try initiatorCiphers.send.encrypt(plaintext: plaintext)
        let decrypted = try responderCiphers.receive.decrypt(ciphertext: ciphertext)
        XCTAssertEqual(decrypted, plaintext)
    }

    func testHandshakeExchangesCorrectStaticKeys() throws {
        let initiatorKey = Curve25519.KeyAgreement.PrivateKey()
        let responderKey = Curve25519.KeyAgreement.PrivateKey()
        let initiator = GhostNetNoiseHandshakeState(role: .initiator, localStaticKey: initiatorKey)
        let responder = GhostNetNoiseHandshakeState(role: .responder, localStaticKey: responderKey)

        let message1 = try initiator.writeMessage()
        _ = try responder.readMessage(message1)
        let message2 = try responder.writeMessage()
        _ = try initiator.readMessage(message2)
        let message3 = try initiator.writeMessage()
        _ = try responder.readMessage(message3)

        XCTAssertEqual(responder.getRemoteStaticPublicKey()?.rawRepresentation, initiatorKey.publicKey.rawRepresentation)
        XCTAssertEqual(initiator.getRemoteStaticPublicKey()?.rawRepresentation, responderKey.publicKey.rawRepresentation)
    }

    func testTamperedHandshakeMessageFailsAuthentication() throws {
        let initiatorKey = Curve25519.KeyAgreement.PrivateKey()
        let responderKey = Curve25519.KeyAgreement.PrivateKey()
        let initiator = GhostNetNoiseHandshakeState(role: .initiator, localStaticKey: initiatorKey)
        let responder = GhostNetNoiseHandshakeState(role: .responder, localStaticKey: responderKey)

        let message1 = try initiator.writeMessage()
        _ = try responder.readMessage(message1)
        let message2 = try responder.writeMessage()

        // Corrupt a byte in the middle of message 2 (which carries the
        // responder's encrypted static key) and confirm the initiator
        // rejects it rather than silently accepting a tampered peer.
        var corrupted = message2
        let flipIndex = corrupted.count / 2
        corrupted[corrupted.startIndex + flipIndex] ^= 0xFF

        XCTAssertThrowsError(try initiator.readMessage(corrupted))
    }

    func testDecryptFailsWithWrongKey() throws {
        let (initiator, _) = try runXXHandshake()
        let (otherInitiator, _) = try runXXHandshake()

        let ciphers = try initiator.getTransportCiphers(useExtractedNonce: true)
        let otherCiphers = try otherInitiator.getTransportCiphers(useExtractedNonce: true)

        let ciphertext = try ciphers.send.encrypt(plaintext: Data("secret".utf8))
        XCTAssertThrowsError(try otherCiphers.receive.decrypt(ciphertext: ciphertext))
    }

    func testReplayedCiphertextIsRejected() throws {
        let (initiator, responder) = try runXXHandshake()
        let initiatorCiphers = try initiator.getTransportCiphers(useExtractedNonce: true)
        let responderCiphers = try responder.getTransportCiphers(useExtractedNonce: true)

        let ciphertext = try initiatorCiphers.send.encrypt(plaintext: Data("only once".utf8))
        _ = try responderCiphers.receive.decrypt(ciphertext: ciphertext)

        XCTAssertThrowsError(try responderCiphers.receive.decrypt(ciphertext: ciphertext)) { error in
            XCTAssertEqual(error as? GhostNetNoiseError, .replayDetected)
        }
    }

    func testOutOfOrderMessagesWithinWindowStillDecrypt() throws {
        let (initiator, responder) = try runXXHandshake()
        let initiatorCiphers = try initiator.getTransportCiphers(useExtractedNonce: true)
        let responderCiphers = try responder.getTransportCiphers(useExtractedNonce: true)

        let ciphertext1 = try initiatorCiphers.send.encrypt(plaintext: Data("first".utf8))
        let ciphertext2 = try initiatorCiphers.send.encrypt(plaintext: Data("second".utf8))

        // Deliver out of order — sliding window replay protection should
        // still accept both exactly once.
        XCTAssertEqual(try responderCiphers.receive.decrypt(ciphertext: ciphertext2), Data("second".utf8))
        XCTAssertEqual(try responderCiphers.receive.decrypt(ciphertext: ciphertext1), Data("first".utf8))
    }

    func testValidatePublicKeyRejectsAllZeroKey() {
        XCTAssertThrowsError(try GhostNetNoiseHandshakeState.validatePublicKey(Data(repeating: 0, count: 32))) { error in
            XCTAssertEqual(error as? GhostNetNoiseError, .invalidPublicKey)
        }
    }

    func testValidatePublicKeyRejectsWrongLength() {
        XCTAssertThrowsError(try GhostNetNoiseHandshakeState.validatePublicKey(Data(repeating: 1, count: 16))) { error in
            XCTAssertEqual(error as? GhostNetNoiseError, .invalidPublicKey)
        }
    }

    func testValidatePublicKeyAcceptsRealKey() throws {
        let key = Curve25519.KeyAgreement.PrivateKey().publicKey
        let validated = try GhostNetNoiseHandshakeState.validatePublicKey(key.rawRepresentation)
        XCTAssertEqual(validated.rawRepresentation, key.rawRepresentation)
    }

    func testWriteMessageAfterHandshakeCompleteThrows() throws {
        let (initiator, _) = try runXXHandshake()
        XCTAssertThrowsError(try initiator.writeMessage()) { error in
            XCTAssertEqual(error as? GhostNetNoiseError, .handshakeComplete)
        }
    }

    func testGetTransportCiphersBeforeCompleteThrows() {
        let key = Curve25519.KeyAgreement.PrivateKey()
        let initiator = GhostNetNoiseHandshakeState(role: .initiator, localStaticKey: key)
        XCTAssertThrowsError(try initiator.getTransportCiphers(useExtractedNonce: true)) { error in
            XCTAssertEqual(error as? GhostNetNoiseError, .handshakeNotComplete)
        }
    }
}
