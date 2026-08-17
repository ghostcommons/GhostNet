import Foundation

// Milestone 2 sent only one kind of message over the wire (raw object
// bytes), so GhostNetFragment's reassembled payload always went straight
// to decodeObject/ingestObject. Milestone 2.5 adds a second kind
// (plaintext Noise handshake messages) that must travel over the same GATT
// characteristic before a session is established — so every reassembled
// message now needs a 1-byte type tag telling the receiver which one it
// is. This sits *inside* fragmentation, not instead of it: the tagged
// bytes are what gets fragmented, and GhostNetFragment doesn't change.

enum GhostNetNoiseFrameType: UInt8 {
    case handshake = 1
    /// Ciphertext of a raw object-bytes payload, produced by
    /// GhostNetNoiseSession.encrypt. Once a peer's session is established,
    /// this is the only frame type sent to them — Milestone 2's
    /// plaintext-at-BLE-layer behavior is gone entirely for that link, not
    /// just optional.
    case encryptedPayload = 2
}

enum GhostNetNoiseFrame {
    static func pack(_ type: GhostNetNoiseFrameType, _ payload: Data) -> Data {
        var out = Data(capacity: payload.count + 1)
        out.append(type.rawValue)
        out.append(payload)
        return out
    }

    /// `nil` for anything malformed — callers must silently drop, not
    /// crash, on garbage from a peer.
    static func unpack(_ wireBytes: Data) -> (type: GhostNetNoiseFrameType, payload: Data)? {
        guard let tagByte = wireBytes.first, let type = GhostNetNoiseFrameType(rawValue: tagByte) else {
            return nil
        }
        return (type, wireBytes.dropFirst(1))
    }
}
