import Foundation
import CryptoKit

// GhostNet-native session lifecycle manager — not adapted from bitchat's
// NoiseSessionManager.swift/NoiseEncryptionService.swift. Those two files
// total 2,479 lines, most of it bitchat-product concerns (courier/prekey
// store-and-forward messaging, BitchatPacket signing, an announce-signature
// format, automatic background rekey timers) plus ~520 lines just for
// handshake-collision/recovery/rate-limit handling for the case where both
// peers try to initiate simultaneously. See docs/bitchat-lift-plan.md's
// 2026-08-17 Milestone 2.5 addendum.
//
// GhostNet's dual-role BLE design (GhostNetBLETransport, central and
// peripheral simultaneously) has the same simultaneous-initiation
// possibility bitchat's collision code solves for, but this resolves it
// with a much smaller deterministic rule instead: whichever side dialed
// the connection as BLE *central* is always the Noise *initiator* on that
// link; the *peripheral* side is always the *responder*. Every link has an
// unambiguous initiator by construction — no negotiation needed. See
// `createInitiatorSession`/`handleIncomingHandshakeMessage` below, and
// GhostNetBLETransport's connection-established handlers for how each role
// picks which one to call.
//
// The local Noise static identity key is ephemeral — generated fresh per
// app launch, never persisted. Milestone 2.5's scope doesn't include the
// "Remember each other" persistent-identity feature (concept doc §8), so
// there's no consumer for a stable Noise identity yet; persisting one now
// would be scope creep ahead of that feature (explicit decision, not an
// oversight).
final class GhostNetNoiseSessionManager {
    enum ManagerError: Error, Equatable {
        case sessionAlreadyExists
        case sessionNotFound
    }

    private let localStaticKey = Curve25519.KeyAgreement.PrivateKey()
    private var sessionsByPeerID: [String: GhostNetNoiseSession] = [:]
    private let queue = DispatchQueue(label: "net.ghostnet.noise.sessionManager")

    /// Starts a new session as initiator and returns the first handshake
    /// message to send. Called by GhostNetBLETransport when it establishes
    /// a link as BLE *central*.
    func createInitiatorSession(for peerID: String) throws -> Data {
        try queue.sync {
            guard sessionsByPeerID[peerID] == nil else { throw ManagerError.sessionAlreadyExists }
            let session = GhostNetNoiseSession(peerID: peerID, role: .initiator, localStaticKey: localStaticKey)
            sessionsByPeerID[peerID] = session
            return try session.startHandshake()
        }
    }

    /// Feeds an incoming handshake message in, creating a new responder
    /// session on first contact for that peer if one doesn't exist yet.
    /// Called by GhostNetBLETransport for any handshake-tagged frame from
    /// a peer we didn't already have a session with as initiator.
    /// Returns a response to send back, or `nil` once the handshake
    /// completes on this side (XX's final message carries no response).
    func handleIncomingHandshakeMessage(from peerID: String, message: Data) throws -> Data? {
        try queue.sync {
            let session = sessionsByPeerID[peerID] ?? {
                let newSession = GhostNetNoiseSession(peerID: peerID, role: .responder, localStaticKey: localStaticKey)
                sessionsByPeerID[peerID] = newSession
                return newSession
            }()
            return try session.processHandshakeMessage(message)
        }
    }

    func encrypt(_ plaintext: Data, for peerID: String) throws -> Data {
        try queue.sync {
            guard let session = sessionsByPeerID[peerID] else { throw ManagerError.sessionNotFound }
            return try session.encrypt(plaintext)
        }
    }

    func decrypt(_ ciphertext: Data, from peerID: String) throws -> Data {
        try queue.sync {
            guard let session = sessionsByPeerID[peerID] else { throw ManagerError.sessionNotFound }
            return try session.decrypt(ciphertext)
        }
    }

    func isEstablished(for peerID: String) -> Bool {
        queue.sync { sessionsByPeerID[peerID]?.isEstablished() ?? false }
    }

    func removeSession(for peerID: String) {
        queue.sync {
            sessionsByPeerID[peerID]?.reset()
            sessionsByPeerID.removeValue(forKey: peerID)
        }
    }
}
