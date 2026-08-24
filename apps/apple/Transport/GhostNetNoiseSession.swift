import Foundation
import CryptoKit

// Adapted close to as-is from bitchat's NoiseSession.swift + the safety
// limits from SecureNoiseSession.swift (bitchat/Noise/, commit
// 9b84b361225facd8e623f25d76f889d3dc54a879, 2026-08-10 —
// github.com/permissionlesstech/bitchat). See docs/bitchat-lift-plan.md's
// 2026-08-17 Milestone 2.5 addendum.
//
// Changes from bitchat's version:
// - Merged NoiseSession + SecureNoiseSession into one class. bitchat splits
//   them so SecureNoiseSession can be swapped for a plain NoiseSession in
//   tests/other call sites; GhostNet has exactly one use of this type, so
//   the inheritance split was unused complexity.
// - `PeerID` (bitchat's own wrapper type) replaced with plain `String`,
//   matching GhostNetBLETransport's existing peerID model.
// - Dropped the `NoisePayloadType`/private-file message-size branch —
//   GhostNet has no file transfer or typed payloads (see M2.5 addendum).
// - `KeychainManagerProtocol` dependency replaced with the local
//   `secureClearNoiseData` helper (GhostNetNoiseProtocol.swift) — bitchat
//   used it only for in-memory zeroing here, never actual persistence.

enum GhostNetNoiseSessionState: Equatable {
    case uninitialized
    case handshaking
    case established
}

enum GhostNetNoiseSessionError: Error, Equatable {
    case invalidState
    case notEstablished
    case sessionExpired
    case sessionExhausted
    case messageTooLarge
}

enum GhostNetNoiseSessionLimits {
    /// 64KB, per the Noise spec's own message-size ceiling.
    static let maxMessageSize = 65535
    /// 4-byte extracted nonce + 16-byte Poly1305 tag.
    static let transportCiphertextOverhead = 20
    /// Sessions older than this should be re-handshaked. GhostNet does not
    /// yet do this automatically (see M2.5 addendum) — `encrypt`/`decrypt`
    /// simply start throwing past this point.
    static let sessionTimeout: TimeInterval = 86400 // 24 hours
    /// Bounds nonce reuse risk long before the 2^32 wire-nonce limit.
    static let maxMessagesPerSession: UInt64 = 1_000_000_000
}

/// One Noise XX session with a single peer: handshake lifecycle, then
/// transport encrypt/decrypt. Not thread-safe by itself — callers (see
/// GhostNetNoiseSessionManager) are responsible for serializing access
/// per session, same as bitchat's version did via its own session queue.
final class GhostNetNoiseSession {
    let peerID: String
    let role: GhostNetNoiseRole
    private let localStaticKey: Curve25519.KeyAgreement.PrivateKey

    private var state: GhostNetNoiseSessionState = .uninitialized
    private var handshakeState: GhostNetNoiseHandshakeState?
    private var sendCipher: GhostNetNoiseCipherState?
    private var receiveCipher: GhostNetNoiseCipherState?
    private var remoteStaticPublicKey: Curve25519.KeyAgreement.PublicKey?

    private let sessionStartTime = Date()
    private(set) var messageCount: UInt64 = 0

    init(peerID: String, role: GhostNetNoiseRole, localStaticKey: Curve25519.KeyAgreement.PrivateKey) {
        self.peerID = peerID
        self.role = role
        self.localStaticKey = localStaticKey
    }

    // MARK: - Handshake

    /// Only the initiator calls this — it produces the first handshake
    /// message. The responder waits for `processHandshakeMessage` instead.
    func startHandshake() throws -> Data {
        guard case .uninitialized = state else { throw GhostNetNoiseSessionError.invalidState }
        handshakeState = GhostNetNoiseHandshakeState(role: role, localStaticKey: localStaticKey)
        state = .handshaking

        guard role == .initiator, let handshake = handshakeState else {
            return Data()
        }
        return try handshake.writeMessage()
    }

    /// Feeds an incoming handshake message in; returns a response to send
    /// back, or `nil` once the handshake is complete (XX's last message
    /// carries no response).
    func processHandshakeMessage(_ message: Data) throws -> Data? {
        if state == .uninitialized && role == .responder {
            handshakeState = GhostNetNoiseHandshakeState(role: role, localStaticKey: localStaticKey)
            state = .handshaking
        }

        guard case .handshaking = state, let handshake = handshakeState else {
            throw GhostNetNoiseSessionError.invalidState
        }

        _ = try handshake.readMessage(message)

        if handshake.isHandshakeComplete() {
            try establishFromCompletedHandshake(handshake)
            return nil
        }

        let response = try handshake.writeMessage()
        if handshake.isHandshakeComplete() {
            try establishFromCompletedHandshake(handshake)
        }
        return response
    }

    private func establishFromCompletedHandshake(_ handshake: GhostNetNoiseHandshakeState) throws {
        let (send, receive, _) = try handshake.getTransportCiphers(useExtractedNonce: true)
        sendCipher = send
        receiveCipher = receive
        remoteStaticPublicKey = handshake.getRemoteStaticPublicKey()
        state = .established
        handshakeState = nil
    }

    // MARK: - Transport

    func encrypt(_ plaintext: Data) throws -> Data {
        try checkSessionLimits()
        guard case .established = state, let cipher = sendCipher else {
            throw GhostNetNoiseSessionError.notEstablished
        }
        guard plaintext.count <= GhostNetNoiseSessionLimits.maxMessageSize else {
            throw GhostNetNoiseSessionError.messageTooLarge
        }
        let encrypted = try cipher.encrypt(plaintext: plaintext)
        messageCount += 1
        return encrypted
    }

    func decrypt(_ ciphertext: Data) throws -> Data {
        try checkSessionLimits()
        guard case .established = state, let cipher = receiveCipher else {
            throw GhostNetNoiseSessionError.notEstablished
        }
        guard ciphertext.count <= GhostNetNoiseSessionLimits.maxMessageSize + GhostNetNoiseSessionLimits.transportCiphertextOverhead else {
            throw GhostNetNoiseSessionError.messageTooLarge
        }
        return try cipher.decrypt(ciphertext: ciphertext)
    }

    private func checkSessionLimits() throws {
        guard Date().timeIntervalSince(sessionStartTime) <= GhostNetNoiseSessionLimits.sessionTimeout else {
            throw GhostNetNoiseSessionError.sessionExpired
        }
        guard messageCount < GhostNetNoiseSessionLimits.maxMessagesPerSession else {
            throw GhostNetNoiseSessionError.sessionExhausted
        }
    }

    // MARK: - State

    func getState() -> GhostNetNoiseSessionState { state }
    func isEstablished() -> Bool { state == .established }
    func getRemoteStaticPublicKey() -> Curve25519.KeyAgreement.PublicKey? { remoteStaticPublicKey }

    func reset() {
        state = .uninitialized
        handshakeState = nil
        sendCipher?.clearSensitiveData()
        receiveCipher?.clearSensitiveData()
        sendCipher = nil
        receiveCipher = nil
    }
}
