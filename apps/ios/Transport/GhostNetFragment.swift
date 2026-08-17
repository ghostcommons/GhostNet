import Foundation

// GhostNet's own fragmentation format, informed by (but not adapted from)
// bitchat's BLEFragmentAssemblyBuffer/BLEFragmentHandler/
// BLEOutboundFragmentPlanner (bitchat/Services/BLE/, see
// docs/bitchat-lift-plan.md's 2026-08-17 addendum). Those files turned out
// to be tightly coupled to bitchat's own `BitchatPacket` wire format and
// multi-hop relay/resync bookkeeping — porting them would have meant also
// porting BitchatPacket, BinaryProtocol, MessageType, and RequestSyncPacket
// for a single-hop, single-message-kind (raw SignedObjectRecord CBOR bytes)
// use case. This file keeps the same *shape* of solution (fixed header,
// index/total framing, a reassembly buffer keyed by fragment ID) without
// carrying any of that along.
//
// Wire format per fragment: 8-byte fragment ID (random per outbound
// message) + 2-byte index (big-endian) + 2-byte total (big-endian) +
// chunk bytes. Every outbound message is wrapped this way, even a
// single-fragment one — the 12-byte header overhead is negligible at
// BLE-object-payload scale and it keeps the assembly code path uniform.

struct GhostNetFragmentHeader: Equatable {
    let fragmentID: UInt64
    let index: Int
    let total: Int
    let chunkData: Data

    static let headerLength = 12

    init(fragmentID: UInt64, index: Int, total: Int, chunkData: Data) {
        self.fragmentID = fragmentID
        self.index = index
        self.total = total
        self.chunkData = chunkData
    }

    /// Parses a single fragment off the wire. `nil` for anything
    /// malformed — callers must silently drop, not crash, on garbage from
    /// a peer.
    init?(wireBytes: Data) {
        guard wireBytes.count >= Self.headerLength else { return nil }
        let bytes = [UInt8](wireBytes)

        var fragmentID: UInt64 = 0
        for byte in bytes[0..<8] {
            fragmentID = (fragmentID << 8) | UInt64(byte)
        }
        let index = Int(bytes[8]) << 8 | Int(bytes[9])
        let total = Int(bytes[10]) << 8 | Int(bytes[11])

        guard total > 0, total <= 10_000, index >= 0, index < total else { return nil }

        self.fragmentID = fragmentID
        self.index = index
        self.total = total
        self.chunkData = wireBytes.subdata(in: Self.headerLength..<wireBytes.count)
    }

    var wireBytes: Data {
        var out = Data(capacity: Self.headerLength + chunkData.count)
        out.append(contentsOf: withUnsafeBytes(of: fragmentID.bigEndian) { Array($0) })
        out.append(contentsOf: withUnsafeBytes(of: UInt16(index).bigEndian) { Array($0) })
        out.append(contentsOf: withUnsafeBytes(of: UInt16(total).bigEndian) { Array($0) })
        out.append(chunkData)
        return out
    }
}

/// Splits an outbound `Data` payload into wire-ready fragments no larger
/// than `maxChunkSize` bytes each (the caller supplies the per-link
/// negotiated write size — see `maximumWriteValueLength`/
/// `maximumUpdateValueLength` in CoreBluetooth).
enum GhostNetOutboundFragmentPlanner {
    static func plan(_ payload: Data, maxChunkSize: Int, fragmentID: UInt64 = .random(in: .min ... .max)) -> [Data] {
        guard maxChunkSize > 0 else { return [] }
        guard !payload.isEmpty else {
            return [GhostNetFragmentHeader(fragmentID: fragmentID, index: 0, total: 1, chunkData: Data()).wireBytes]
        }

        let chunks = stride(from: 0, to: payload.count, by: maxChunkSize).map { offset -> Data in
            let end = min(offset + maxChunkSize, payload.count)
            return payload.subdata(in: offset..<end)
        }

        return chunks.enumerated().map { index, chunk in
            GhostNetFragmentHeader(fragmentID: fragmentID, index: index, total: chunks.count, chunkData: chunk).wireBytes
        }
    }
}

/// Reassembles fragments received out of order (BLE notify delivery is
/// FIFO per-link but interleaving across concurrent messages is still
/// possible) into the original `Data` payload once all pieces of a given
/// fragment ID have arrived.
struct GhostNetFragmentAssemblyBuffer {
    enum AppendResult: Equatable {
        case incomplete
        case complete(Data)
    }

    private struct InFlight {
        var chunksByIndex: [Int: Data] = [:]
        let total: Int
        var startedAt: Date
    }

    private var inFlightByFragmentID: [UInt64: InFlight] = [:]

    /// Caps how many distinct in-progress reassemblies are tracked at
    /// once, so a peer can't exhaust memory by starting many fragment
    /// streams and never finishing them. The oldest incomplete stream is
    /// evicted to make room.
    private let maxInFlight: Int

    init(maxInFlight: Int = 8) {
        self.maxInFlight = maxInFlight
    }

    mutating func append(_ header: GhostNetFragmentHeader, now: Date = Date()) -> AppendResult {
        if inFlightByFragmentID[header.fragmentID] == nil {
            if inFlightByFragmentID.count >= maxInFlight,
               let oldest = inFlightByFragmentID.min(by: { $0.value.startedAt < $1.value.startedAt })?.key {
                inFlightByFragmentID.removeValue(forKey: oldest)
            }
            inFlightByFragmentID[header.fragmentID] = InFlight(total: header.total, startedAt: now)
        }

        inFlightByFragmentID[header.fragmentID]?.chunksByIndex[header.index] = header.chunkData

        guard let inFlight = inFlightByFragmentID[header.fragmentID],
              inFlight.chunksByIndex.count == inFlight.total else {
            return .incomplete
        }

        inFlightByFragmentID.removeValue(forKey: header.fragmentID)
        let reassembled = (0..<inFlight.total).reduce(into: Data()) { data, index in
            if let chunk = inFlight.chunksByIndex[index] {
                data.append(chunk)
            }
        }
        return .complete(reassembled)
    }

    mutating func removeExpired(startedBefore cutoff: Date) {
        inFlightByFragmentID = inFlightByFragmentID.filter { $0.value.startedAt >= cutoff }
    }
}
