import Foundation
import CryptoKit

// Adapted close to as-is from bitchat's Noise Protocol Framework engine
// (bitchat/Noise/NoiseProtocol.swift, commit
// 9b84b361225facd8e623f25d76f889d3dc54a879, 2026-08-10 —
// github.com/permissionlesstech/bitchat). See docs/bitchat-lift-plan.md's
// 2026-08-17 Milestone 2.5 addendum for why this one, unlike most of
// Milestone 2's file list, really is a close-to-as-is reuse: it's a
// faithful, spec-correct Noise Protocol Framework implementation
// (noiseprotocol.org) built entirely on CryptoKit's audited primitives —
// Curve25519 X25519 for key agreement, ChaCha20-Poly1305 for AEAD,
// HMAC-SHA256 for HKDF — with no hand-rolled cryptographic math anywhere.
// CLAUDE.md's invariant is "do not invent cryptography, use... the Noise
// Protocol via a proven implementation" — this is that proven
// implementation, not a case to second-guess.
//
// Changes from bitchat's version:
// - Trimmed to the XX handshake pattern only (bitchat also supports
//   IK/NK/X for use cases GhostNet doesn't have yet — dead code, not
//   carried along per CLAUDE.md item 6). XX provides mutual
//   authentication with identity hiding and forward secrecy:
//     -> e
//     <- e, ee, s, es
//     -> s, se
// - Removed the `KeychainManagerProtocol` dependency (bitchat used it only
//   for its `secureClear` in-memory-zeroing method here, never actual
//   Keychain persistence) in favor of a local `secureClearNoiseData`
//   helper below.
// - Removed bitchat's `SecureLogger`/`BitLogger` diagnostic logging calls
//   (a dependency GhostNet doesn't have) and the `predeterminedEphemeralKey`
//   test hook (bitchat used it to match official Noise test vectors;
//   GhostNet's tests use round-trip/tamper-detection instead — see
//   GhostNetNoiseProtocolTests.swift). All security-relevant logic
//   (replay window, constant-time comparison, low-order point rejection)
//   is unchanged.

/// Zeroes a `Data` buffer in place before it goes out of scope. Swift's
/// ARC doesn't guarantee freed memory is zeroed, so key material and
/// shared secrets are wiped explicitly once no longer needed.
func secureClearNoiseData(_ data: inout Data) {
    let count = data.count
    data.withUnsafeMutableBytes { (ptr: UnsafeMutableRawBufferPointer) in
        guard let base = ptr.baseAddress else { return }
        memset(base, 0, count)
    }
    data = Data()
}

enum GhostNetNoiseRole {
    case initiator
    case responder
}

private enum GhostNetNoiseMessagePattern {
    case e, s, ee, es, se
}

/// XX pattern message sequence — see file header. Fixed since XX is the
/// only pattern GhostNet uses.
private let ghostNetNoiseXXMessagePatterns: [[GhostNetNoiseMessagePattern]] = [
    [.e],
    [.e, .ee, .s, .es],
    [.s, .se],
]

// MARK: - Cipher State

/// Manages symmetric encryption state for a Noise session. Handles
/// ChaCha20-Poly1305 AEAD encryption with automatic nonce management and
/// replay protection using a sliding window.
/// - Warning: Nonce reuse would be catastrophic for security.
final class GhostNetNoiseCipherState {
    private static let nonceSizeBytes = 4
    private static let replayWindowSize = 1024
    private static let replayWindowBytes = replayWindowSize / 8

    private var key: SymmetricKey?
    private var nonce: UInt64 = 0
    private let useExtractedNonce: Bool

    private var highestReceivedNonce: UInt64 = 0
    private var replayWindow: [UInt8] = Array(repeating: 0, count: replayWindowBytes)

    init() {
        self.useExtractedNonce = false
    }

    init(key: SymmetricKey, useExtractedNonce: Bool = false) {
        self.key = key
        self.useExtractedNonce = useExtractedNonce
    }

    deinit {
        clearSensitiveData()
    }

    func initializeKey(_ key: SymmetricKey) {
        self.key = key
        self.nonce = 0
    }

    func hasKey() -> Bool {
        key != nil
    }

    private func isValidNonce(_ receivedNonce: UInt64) -> Bool {
        let windowSize = UInt64(Self.replayWindowSize)
        if highestReceivedNonce >= windowSize && receivedNonce <= highestReceivedNonce - windowSize {
            return false
        }
        if receivedNonce > highestReceivedNonce {
            return true
        }
        let offset = Int(highestReceivedNonce - receivedNonce)
        let byteIndex = offset / 8
        let bitIndex = offset % 8
        return (replayWindow[byteIndex] & (1 << bitIndex)) == 0
    }

    private func markNonceAsSeen(_ receivedNonce: UInt64) {
        if receivedNonce > highestReceivedNonce {
            let shift = Int(receivedNonce - highestReceivedNonce)
            if shift >= Self.replayWindowSize {
                replayWindow = Array(repeating: 0, count: Self.replayWindowBytes)
            } else {
                for i in stride(from: Self.replayWindowBytes - 1, through: 0, by: -1) {
                    let sourceByteIndex = i - shift / 8
                    var newByte: UInt8 = 0
                    if sourceByteIndex >= 0 {
                        newByte = replayWindow[sourceByteIndex] >> (shift % 8)
                        if sourceByteIndex > 0 && shift % 8 != 0 {
                            newByte |= replayWindow[sourceByteIndex - 1] << (8 - shift % 8)
                        }
                    }
                    replayWindow[i] = newByte
                }
            }
            highestReceivedNonce = receivedNonce
            replayWindow[0] |= 1
        } else {
            let offset = Int(highestReceivedNonce - receivedNonce)
            let byteIndex = offset / 8
            let bitIndex = offset % 8
            replayWindow[byteIndex] |= (1 << bitIndex)
        }
    }

    private func extractNonceFromCiphertextPayload(_ combinedPayload: Data) -> (nonce: UInt64, ciphertext: Data)? {
        guard combinedPayload.count >= Self.nonceSizeBytes else { return nil }
        let nonceData = combinedPayload.prefix(Self.nonceSizeBytes)
        let extractedNonce = nonceData.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        let ciphertext = combinedPayload.dropFirst(Self.nonceSizeBytes)
        return (nonce: extractedNonce, ciphertext: Data(ciphertext))
    }

    private func nonceToBytes(_ nonce: UInt64) -> Data {
        var bytes = Data(count: Self.nonceSizeBytes)
        withUnsafeBytes(of: nonce.bigEndian) { ptr in
            let sourceBytes = ptr.bindMemory(to: UInt8.self)
            bytes.replaceSubrange(0..<Self.nonceSizeBytes, with: sourceBytes.suffix(Self.nonceSizeBytes))
        }
        return bytes
    }

    func encrypt(plaintext: Data, associatedData: Data = Data()) throws -> Data {
        guard let key else { throw GhostNetNoiseError.uninitializedCipher }
        let currentNonce = nonce
        guard nonce <= UInt64(UInt32.max) - 1 else { throw GhostNetNoiseError.nonceExceeded }

        var nonceData = Data(count: 12)
        withUnsafeBytes(of: currentNonce.littleEndian) { bytes in
            nonceData.replaceSubrange(4..<12, with: bytes)
        }

        let sealedBox = try ChaChaPoly.seal(plaintext, using: key, nonce: ChaChaPoly.Nonce(data: nonceData), authenticating: associatedData)
        nonce += 1

        if useExtractedNonce {
            return nonceToBytes(currentNonce) + sealedBox.ciphertext + sealedBox.tag
        }
        return sealedBox.ciphertext + sealedBox.tag
    }

    func decrypt(ciphertext: Data, associatedData: Data = Data()) throws -> Data {
        guard let key else { throw GhostNetNoiseError.uninitializedCipher }
        guard ciphertext.count >= 16 else { throw GhostNetNoiseError.invalidCiphertext }

        let encryptedData: Data
        let tag: Data
        let decryptionNonce: UInt64

        if useExtractedNonce {
            guard let (extractedNonce, actualCiphertext) = extractNonceFromCiphertextPayload(ciphertext) else {
                throw GhostNetNoiseError.invalidCiphertext
            }
            guard isValidNonce(extractedNonce) else { throw GhostNetNoiseError.replayDetected }
            guard actualCiphertext.count >= 16 else { throw GhostNetNoiseError.invalidCiphertext }
            encryptedData = actualCiphertext.prefix(actualCiphertext.count - 16)
            tag = actualCiphertext.suffix(16)
            decryptionNonce = extractedNonce
        } else {
            encryptedData = ciphertext.prefix(ciphertext.count - 16)
            tag = ciphertext.suffix(16)
            decryptionNonce = nonce
        }

        var nonceData = Data(count: 12)
        withUnsafeBytes(of: decryptionNonce.littleEndian) { bytes in
            nonceData.replaceSubrange(4..<12, with: bytes)
        }

        let sealedBox = try ChaChaPoly.SealedBox(nonce: ChaChaPoly.Nonce(data: nonceData), ciphertext: encryptedData, tag: tag)
        let plaintext = try ChaChaPoly.open(sealedBox, using: key, authenticating: associatedData)

        // Replay-window update and nonce increment only happen after a
        // successful decrypt, so a failed decrypt leaves state unchanged
        // (atomic — no partial state advance on the failure path).
        if useExtractedNonce {
            markNonceAsSeen(decryptionNonce)
        }
        nonce += 1

        return plaintext
    }

    func clearSensitiveData() {
        key = nil
        nonce = 0
        highestReceivedNonce = 0
        for i in 0..<replayWindow.count { replayWindow[i] = 0 }
    }
}

// MARK: - Symmetric State

/// Key derivation and handshake-hash bookkeeping during a Noise handshake.
/// Implements the `SymmetricState` object from the Noise spec.
final class GhostNetNoiseSymmetricState {
    private var cipherState: GhostNetNoiseCipherState
    private var chainingKey: Data
    private var hash: Data

    init(protocolName: String) {
        self.cipherState = GhostNetNoiseCipherState()
        let nameData = protocolName.data(using: .utf8)!
        if nameData.count <= 32 {
            self.hash = nameData + Data(repeating: 0, count: 32 - nameData.count)
        } else {
            self.hash = Data(SHA256.hash(data: nameData))
        }
        self.chainingKey = self.hash
    }

    deinit {
        clearSensitiveData()
    }

    func mixKey(_ inputKeyMaterial: Data) {
        let output = hkdf(chainingKey: chainingKey, inputKeyMaterial: inputKeyMaterial, numOutputs: 2)
        chainingKey = output[0]
        cipherState.initializeKey(SymmetricKey(data: output[1]))
    }

    func mixHash(_ data: Data) {
        hash = Data(SHA256.hash(data: hash + data))
    }

    func getHandshakeHash() -> Data { hash }
    func hasCipherKey() -> Bool { cipherState.hasKey() }

    func encryptAndHash(_ plaintext: Data) throws -> Data {
        if cipherState.hasKey() {
            let ciphertext = try cipherState.encrypt(plaintext: plaintext, associatedData: hash)
            mixHash(ciphertext)
            return ciphertext
        }
        mixHash(plaintext)
        return plaintext
    }

    func decryptAndHash(_ ciphertext: Data) throws -> Data {
        if cipherState.hasKey() {
            let plaintext = try cipherState.decrypt(ciphertext: ciphertext, associatedData: hash)
            mixHash(ciphertext)
            return plaintext
        }
        mixHash(ciphertext)
        return ciphertext
    }

    func split(useExtractedNonce: Bool) -> (GhostNetNoiseCipherState, GhostNetNoiseCipherState) {
        let output = hkdf(chainingKey: chainingKey, inputKeyMaterial: Data(), numOutputs: 2)
        let c1 = GhostNetNoiseCipherState(key: SymmetricKey(data: output[0]), useExtractedNonce: useExtractedNonce)
        let c2 = GhostNetNoiseCipherState(key: SymmetricKey(data: output[1]), useExtractedNonce: useExtractedNonce)
        clearSensitiveData()
        return (c1, c2)
    }

    /// Per the Noise spec, chaining key and hash are not retained once the
    /// handshake completes and transport ciphers are derived.
    func clearSensitiveData() {
        secureClearNoiseData(&chainingKey)
        secureClearNoiseData(&hash)
        cipherState.clearSensitiveData()
    }

    private func hkdf(chainingKey: Data, inputKeyMaterial: Data, numOutputs: Int) -> [Data] {
        let tempKey = Data(HMAC<SHA256>.authenticationCode(for: inputKeyMaterial, using: SymmetricKey(data: chainingKey)))
        var outputs: [Data] = []
        var currentOutput = Data()
        for i in 1...numOutputs {
            currentOutput = Data(HMAC<SHA256>.authenticationCode(
                for: currentOutput + Data([UInt8(i)]),
                using: SymmetricKey(data: tempKey)
            ))
            outputs.append(currentOutput)
        }
        return outputs
    }
}

// MARK: - Handshake State

/// Orchestrates a complete Noise XX handshake between two peers. Each
/// instance is single-use — create a fresh one per handshake attempt.
final class GhostNetNoiseHandshakeState {
    private let role: GhostNetNoiseRole
    private var symmetricState: GhostNetNoiseSymmetricState

    private var localStaticPrivate: Curve25519.KeyAgreement.PrivateKey?
    private var localStaticPublic: Curve25519.KeyAgreement.PublicKey?
    private var localEphemeralPrivate: Curve25519.KeyAgreement.PrivateKey?
    private var localEphemeralPublic: Curve25519.KeyAgreement.PublicKey?
    private var remoteStaticPublic: Curve25519.KeyAgreement.PublicKey?
    private var remoteEphemeralPublic: Curve25519.KeyAgreement.PublicKey?

    private var currentPattern = 0

    init(role: GhostNetNoiseRole, localStaticKey: Curve25519.KeyAgreement.PrivateKey) {
        self.role = role
        self.localStaticPrivate = localStaticKey
        self.localStaticPublic = localStaticKey.publicKey
        self.symmetricState = GhostNetNoiseSymmetricState(protocolName: "Noise_XX_25519_ChaChaPoly_SHA256")
        // XX has no pre-message keys, so mixPreMessageKeys is a no-op —
        // unlike bitchat's version, which also handled IK/NK here.
    }

    func writeMessage(payload: Data = Data()) throws -> Data {
        guard currentPattern < ghostNetNoiseXXMessagePatterns.count else {
            throw GhostNetNoiseError.handshakeComplete
        }

        var messageBuffer = Data()
        for pattern in ghostNetNoiseXXMessagePatterns[currentPattern] {
            switch pattern {
            case .e:
                let ephemeral = Curve25519.KeyAgreement.PrivateKey()
                localEphemeralPrivate = ephemeral
                localEphemeralPublic = ephemeral.publicKey
                messageBuffer.append(ephemeral.publicKey.rawRepresentation)
                symmetricState.mixHash(ephemeral.publicKey.rawRepresentation)

            case .s:
                guard let staticPublic = localStaticPublic else { throw GhostNetNoiseError.missingLocalStaticKey }
                messageBuffer.append(try symmetricState.encryptAndHash(staticPublic.rawRepresentation))

            case .ee:
                try mixDH(localEphemeralPrivate, remoteEphemeralPublic)
            case .es:
                try mixDH(role == .initiator ? localEphemeralPrivate : localStaticPrivate,
                          role == .initiator ? remoteStaticPublic : remoteEphemeralPublic)
            case .se:
                try mixDH(role == .initiator ? localStaticPrivate : localEphemeralPrivate,
                          role == .initiator ? remoteEphemeralPublic : remoteStaticPublic)
            }
        }

        messageBuffer.append(try symmetricState.encryptAndHash(payload))
        currentPattern += 1
        return messageBuffer
    }

    func readMessage(_ message: Data) throws -> Data {
        guard currentPattern < ghostNetNoiseXXMessagePatterns.count else {
            throw GhostNetNoiseError.handshakeComplete
        }

        var buffer = message
        for pattern in ghostNetNoiseXXMessagePatterns[currentPattern] {
            switch pattern {
            case .e:
                guard buffer.count >= 32 else { throw GhostNetNoiseError.invalidMessage }
                let ephemeralData = buffer.prefix(32)
                buffer = buffer.dropFirst(32)
                remoteEphemeralPublic = try Self.validatePublicKey(ephemeralData)
                symmetricState.mixHash(ephemeralData)

            case .s:
                let keyLength = symmetricState.hasCipherKey() ? 48 : 32
                guard buffer.count >= keyLength else { throw GhostNetNoiseError.invalidMessage }
                let staticData = buffer.prefix(keyLength)
                buffer = buffer.dropFirst(keyLength)
                do {
                    let decrypted = try symmetricState.decryptAndHash(staticData)
                    remoteStaticPublic = try Self.validatePublicKey(decrypted)
                } catch {
                    throw GhostNetNoiseError.authenticationFailure
                }

            case .ee:
                try mixDH(localEphemeralPrivate, remoteEphemeralPublic)
            case .es:
                try mixDH(role == .initiator ? localEphemeralPrivate : localStaticPrivate,
                          role == .initiator ? remoteStaticPublic : remoteEphemeralPublic)
            case .se:
                try mixDH(role == .initiator ? localStaticPrivate : localEphemeralPrivate,
                          role == .initiator ? remoteEphemeralPublic : remoteStaticPublic)
            }
        }

        let payload = try symmetricState.decryptAndHash(buffer)
        currentPattern += 1
        return payload
    }

    private func mixDH(_ privateKey: Curve25519.KeyAgreement.PrivateKey?, _ publicKey: Curve25519.KeyAgreement.PublicKey?) throws {
        guard let privateKey, let publicKey else { throw GhostNetNoiseError.missingKeys }
        let shared = try privateKey.sharedSecretFromKeyAgreement(with: publicKey)
        var sharedData = shared.withUnsafeBytes { Data($0) }
        symmetricState.mixKey(sharedData)
        secureClearNoiseData(&sharedData)
    }

    func isHandshakeComplete() -> Bool {
        currentPattern >= ghostNetNoiseXXMessagePatterns.count
    }

    func getTransportCiphers(useExtractedNonce: Bool) throws -> (send: GhostNetNoiseCipherState, receive: GhostNetNoiseCipherState, handshakeHash: Data) {
        guard isHandshakeComplete() else { throw GhostNetNoiseError.handshakeNotComplete }
        let finalHandshakeHash = symmetricState.getHandshakeHash()
        let (c1, c2) = symmetricState.split(useExtractedNonce: useExtractedNonce)
        let ciphers = role == .initiator ? (c1, c2) : (c2, c1)
        return (send: ciphers.0, receive: ciphers.1, handshakeHash: finalHandshakeHash)
    }

    func getRemoteStaticPublicKey() -> Curve25519.KeyAgreement.PublicKey? { remoteStaticPublic }

    // MARK: - Key validation

    /// Rejects malformed keys, the all-zero point, and known Curve25519
    /// low-order points (small-subgroup attack vectors), using
    /// constant-time comparison to avoid timing side channels.
    static func validatePublicKey(_ keyData: Data) throws -> Curve25519.KeyAgreement.PublicKey {
        guard keyData.count == 32 else { throw GhostNetNoiseError.invalidPublicKey }
        if constantTimeIsZero(keyData) { throw GhostNetNoiseError.invalidPublicKey }

        let lowOrderPoints: [Data] = [
            Data(repeating: 0x00, count: 32),
            Data([0x01] + Data(repeating: 0x00, count: 31)),
            Data([0x00] + Data(repeating: 0x00, count: 30) + [0x01]),
            Data([0xe0, 0xeb, 0x7a, 0x7c, 0x3b, 0x41, 0xb8, 0xae, 0x16, 0x56, 0xe3,
                  0xfa, 0xf1, 0x9f, 0xc4, 0x6a, 0xda, 0x09, 0x8d, 0xeb, 0x9c, 0x32,
                  0xb1, 0xfd, 0x86, 0x62, 0x05, 0x16, 0x5f, 0x49, 0xb8, 0x00]),
            Data([0x5f, 0x9c, 0x95, 0xbc, 0xa3, 0x50, 0x8c, 0x24, 0xb1, 0xd0, 0xb1,
                  0x55, 0x9c, 0x83, 0xef, 0x5b, 0x04, 0x44, 0x5c, 0xc4, 0x58, 0x1c,
                  0x8e, 0x86, 0xd8, 0x22, 0x4e, 0xdd, 0xd0, 0x9f, 0x11, 0x57]),
            Data(repeating: 0xFF, count: 32),
            Data([0xda, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
                  0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
                  0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff]),
            Data([0xdb, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
                  0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
                  0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff]),
        ]

        var foundBadPoint = false
        for badPoint in lowOrderPoints where constantTimeCompare(keyData, badPoint) {
            foundBadPoint = true
        }
        if foundBadPoint { throw GhostNetNoiseError.invalidPublicKey }

        do {
            return try Curve25519.KeyAgreement.PublicKey(rawRepresentation: keyData)
        } catch {
            throw GhostNetNoiseError.invalidPublicKey
        }
    }
}

enum GhostNetNoiseError: Error, Equatable {
    case uninitializedCipher
    case invalidCiphertext
    case handshakeComplete
    case handshakeNotComplete
    case missingLocalStaticKey
    case missingKeys
    case invalidMessage
    case authenticationFailure
    case invalidPublicKey
    case replayDetected
    case nonceExceeded
}

/// Constant-time comparison to prevent timing side-channel attacks.
private func constantTimeCompare(_ a: Data, _ b: Data) -> Bool {
    guard a.count == b.count else { return false }
    var result: UInt8 = 0
    for i in 0..<a.count {
        result |= a[a.startIndex.advanced(by: i)] ^ b[b.startIndex.advanced(by: i)]
    }
    return result == 0
}

private func constantTimeIsZero(_ data: Data) -> Bool {
    var result: UInt8 = 0
    for byte in data { result |= byte }
    return result == 0
}
