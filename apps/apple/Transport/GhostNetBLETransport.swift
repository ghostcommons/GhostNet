import Foundation
import CoreBluetooth

// The real BLE transport for Milestone 2. Not adapted from bitchat's
// BLEService.swift (7,187 lines of orchestration for nicknames, Noise
// sessions, groups, boards, voice, file transfer, multi-hop relay — none of
// which GhostNet wants yet) — per docs/bitchat-lift-plan.md, that file was
// always meant to be studied, not ported. This is GhostNet's own much
// smaller orchestrator, informed by reading BLEService.swift's GATT setup
// (single service UUID + single characteristic, dual central/peripheral
// role so any two devices connect regardless of who discovers whom first)
// but written fresh for GhostNet's one job: discover peers, exchange raw
// object bytes, hand them to ghostnet-core for validation.
//
// Scope (Milestone 2, see CLAUDE.md / docs/bitchat-lift-plan.md):
// - Single-hop only. No relay/fanout/multi-hop routing.
// - No announce/capability handshake. Peer discovery is purely a BLE
//   connect/subscribe event; there is no GhostNet-level identity exchange
//   yet, so `peerID` here is a transport-session handle (the CBPeripheral/
//   CBCentral identifier), not a persistent identity.
// - No scan duty-cycling wired in yet, even though GhostNetScanDutyPolicy
//   exists — continuous scanning is simpler and appropriate for this
//   milestone's 2-device foreground test; duty-cycling is real future work
//   for concept doc §17, not required for the exit bar.
//
// Milestone 2.5 (2026-08-17) added Noise XX encryption on top of the above
// — see GhostNetNoiseProtocol.swift/GhostNetNoiseSession.swift/
// GhostNetNoiseSessionManager.swift and docs/bitchat-lift-plan.md's M2.5
// addendum. Every link now does a handshake immediately after connecting;
// once established, ALL object bytes to that peer are Noise-encrypted —
// Milestone 2's plaintext-at-BLE-layer behavior is gone entirely, not
// optional. Object bytes queued for a peer mid-handshake wait
// (`pendingPlaintextSendsByPeerID`) rather than falling back to plaintext.
// Handshake initiation uses a deterministic rule instead of bitchat's
// collision-recovery machinery: whichever side dialed the connection as
// BLE *central* is the Noise *initiator*; the *peripheral* side is always
// the *responder*. See GhostNetNoiseSessionManager.swift's header for why
// this can't race even given this file's still-open central/peripheral
// identifier question below (short version: peerID keys and their
// central/peripheral role are always evaluated per-local-device, never
// requiring cross-device agreement, so there's nothing to collide over).
//
// A real gap, not silently dropped: Milestone 2.5 does not implement
// automatic rekeying or re-handshake after a session hits its message/age
// limit (GhostNetNoiseSessionLimits) — encrypt/decrypt just start throwing
// past that point. Acceptable for a short demo, not for a long-running
// session. Encryption is also only as strong as this file's peer link
// tracking — the still-open identifier question below means a peer could
// in principle end up with two independent, redundant Noise sessions
// (one per link direction) rather than one; harmless for correctness
// (ghostnet-core dedupes by content-hash regardless of which session
// decrypted the bytes) but worth resolving eventually.
//
// VERIFIED ON HARDWARE 2026-08-17: Milestone 2.5's encryption path
// (handshake initiation, frame routing, encrypt/decrypt of object bytes)
// was run on a real iPhone + iPad, Bluetooth only (cellular/Wi-Fi off).
// Confirmed via temporary debug logging (since removed) that dumped raw
// bytes at the sender's pre-encrypt/post-encrypt boundary and the
// receiver's pre-decrypt/post-decrypt boundary: plaintext showed legible
// CBOR (field names, object_type, author_public_key_hex) while ciphertext
// showed no such structure and no readable substrings; ciphertext was
// exactly 20 bytes larger than plaintext each way, matching
// GhostNetNoiseSessionLimits.transportCiphertextOverhead (4-byte nonce +
// 16-byte Poly1305 tag); every message decrypted cleanly on both sides,
// no decrypt failures. Unit tests (GhostNetNoiseProtocolTests,
// GhostNetNoiseSessionTests, GhostNetNoiseSessionManagerTests) cover the
// cryptographic and session-lifecycle logic in isolation; this test is what
// additionally confirms the CoreBluetooth wiring in this file drives that
// logic correctly end to end, not just that it type-checks against it.
//
// Milestone 2 real-device test (still accurate for everything it covered —
// discovery, connect, GATT write/notify, fragmentation, backpressure —
// since none of that changed in 2.5, only what rides on top of it did):
// confirmed working 2026-08-17 on an iPhone + an iPad, Bluetooth only
// (cellular/Wi-Fi off). Peer discovery took a few seconds to show 1 nearby
// peer on each device, then a post created on either device appeared
// correctly on the other — matching content and order. NOT covered by that
// test, or by the M2.5 encryption test above (same two devices, same
// session): reconnect/re-discovery after a drop, 3+ devices at once, and —
// see below — whether the identifier question this file previously flagged
// as open was actually resolved or just didn't come up.
//
// Known open question, NOT resolved by the 2026-08-17 test: does a peer's
// `CBPeripheral.identifier` (seen when we're central) match its
// `CBCentral.identifier` (seen when we're peripheral) for the same
// physical device? This file's registry design assumes they might not
// (see GhostNetPeerRegistry's hasCentralLink/hasPeripheralLink split) —
// bitchat's own substantial link-reconciliation machinery
// (`BLELinkBindings.swift` and friends, not lifted here) suggests they
// often don't. The test observed "1 nearby peer" on each device, which is
// consistent with EITHER explanation: (a) the identifiers matched and both
// link directions correctly collapsed into one registry entry, or (b) only
// one link direction actually formed between the pair (e.g. device A
// connected to B's peripheral, but B never connected to A's), which would
// also show up as "1 peer" for an entirely different reason. Nothing in
// the test — a single mutual connection, observed only via the app's peer
// count and feed, not logs or a debugger — distinguishes these two cases.
// Resolving this for real needs either instrumented logging of which
// `centralManager`/`peripheralManager` delegate callbacks actually fired
// for the pair, or a 3+ device test where the asymmetric-link explanation
// would produce a visibly different peer count than the matching-IDs
// explanation. Until then, treat this as still open, not verified.
final class GhostNetBLETransport: NSObject, GhostNetTransport {
    weak var delegate: GhostNetTransportDelegate?
    let localPeerID: String = UUID().uuidString

    private static let serviceUUID = CBUUID(string: "6E7D8A10-6E6D-4B6E-9E6F-0A1B2C3D4E5F")
    private static let characteristicUUID = CBUUID(string: "6E7D8A11-6E6D-4B6E-9E6F-0A1B2C3D4E5F")

    private var centralManager: CBCentralManager!
    private var peripheralManager: CBPeripheralManager!
    private var mutableCharacteristic: CBMutableCharacteristic?

    // Central role: peripherals we've connected out to, keyed by peer ID
    // (peripheral.identifier.uuidString).
    private var connectedPeripheralsByPeerID: [String: CBPeripheral] = [:]
    private var writeCharacteristicByPeerID: [String: CBCharacteristic] = [:]
    private var outboundWriteQueueByPeerID: [String: [Data]] = [:]

    // Peripheral role: centrals subscribed to us, keyed by peer ID
    // (central.identifier.uuidString).
    private var subscribedCentralsByPeerID: [String: CBCentral] = [:]
    private var outboundNotifyQueue: [(fragment: Data, targetPeerID: String?)] = []

    private var registry = GhostNetPeerRegistry()
    private var inboundAssemblyByPeerID: [String: GhostNetFragmentAssemblyBuffer] = [:]
    private let connectionScheduler = GhostNetConnectionScheduler<CBPeripheral>()
    private var connectingPeerIDs: Set<String> = []
    private var lastConnectionAttemptByPeerID: [String: Date] = [:]

    private var noiseSessionManager = GhostNetNoiseSessionManager()
    /// Object bytes queued for a peer whose Noise session isn't established
    /// yet — flushed (encrypted and sent) once the handshake completes.
    private var pendingPlaintextSendsByPeerID: [String: [Data]] = [:]

    private var started = false

    override init() {
        super.init()
    }

    func start() {
        guard !started else { return }
        started = true
        centralManager = CBCentralManager(delegate: self, queue: nil)
        peripheralManager = CBPeripheralManager(delegate: self, queue: nil)
    }

    func stop() {
        started = false
        centralManager?.stopScan()
        for peripheral in connectedPeripheralsByPeerID.values {
            centralManager?.cancelPeripheralConnection(peripheral)
        }
        connectedPeripheralsByPeerID.removeAll()
        writeCharacteristicByPeerID.removeAll()
        outboundWriteQueueByPeerID.removeAll()

        peripheralManager?.stopAdvertising()
        subscribedCentralsByPeerID.removeAll()
        outboundNotifyQueue.removeAll()

        registry = GhostNetPeerRegistry()
        inboundAssemblyByPeerID.removeAll()

        noiseSessionManager = GhostNetNoiseSessionManager()
        pendingPlaintextSendsByPeerID.removeAll()
    }

    func currentPeers() -> [GhostNetPeerSnapshot] {
        registry.snapshots()
    }

    /// Public entry point: `objectBytes` here is always plaintext — this
    /// class is the only place that knows about Noise framing/encryption.
    func send(objectBytes: Data, to peerID: String?) {
        let targets: [String]
        if let peerID {
            targets = [peerID]
        } else {
            targets = Array(Set(connectedPeripheralsByPeerID.keys).union(subscribedCentralsByPeerID.keys))
        }
        for target in targets {
            sendObjectBytes(objectBytes, to: target)
        }
    }

    /// Encrypts and sends if the peer's session is established; otherwise
    /// queues the plaintext to flush once the handshake completes. Never
    /// falls back to sending plaintext over the wire.
    private func sendObjectBytes(_ payload: Data, to peerID: String) {
        guard noiseSessionManager.isEstablished(for: peerID) else {
            pendingPlaintextSendsByPeerID[peerID, default: []].append(payload)
            return
        }
        guard let encrypted = try? noiseSessionManager.encrypt(payload, for: peerID) else { return }
        sendFramedBytes(GhostNetNoiseFrame.pack(.encryptedPayload, encrypted), to: peerID)
    }

    private func flushPendingPlaintextSends(to peerID: String) {
        guard let pending = pendingPlaintextSendsByPeerID[peerID], !pending.isEmpty else { return }
        pendingPlaintextSendsByPeerID[peerID] = []
        for payload in pending {
            sendObjectBytes(payload, to: peerID)
        }
    }

    private func initiateHandshakeIfNeeded(with peerID: String) {
        guard let firstMessage = try? noiseSessionManager.createInitiatorSession(for: peerID) else { return }
        sendFramedBytes(GhostNetNoiseFrame.pack(.handshake, firstMessage), to: peerID)
    }

    /// Fragments already-framed bytes (handshake or encrypted-payload) and
    /// routes them to whichever link direction is live for this peer.
    /// Always directed — unlike Milestone 2, there is no single-call
    /// broadcast-to-all-subscribers path anymore, because each peer has
    /// its own Noise session and therefore its own distinct ciphertext for
    /// the same logical message.
    private func sendFramedBytes(_ framedBytes: Data, to peerID: String) {
        if let peripheral = connectedPeripheralsByPeerID[peerID],
           let characteristic = writeCharacteristicByPeerID[peerID] {
            let chunkSize = max(20, peripheral.maximumWriteValueLength(for: .withoutResponse) - GhostNetFragmentHeader.headerLength)
            let fragments = GhostNetOutboundFragmentPlanner.plan(framedBytes, maxChunkSize: chunkSize)
            outboundWriteQueueByPeerID[peerID, default: []].append(contentsOf: fragments)
            flushWriteQueue(for: peerID, peripheral: peripheral, characteristic: characteristic)
        } else if subscribedCentralsByPeerID[peerID] != nil {
            sendViaNotify(framedBytes, to: peerID)
        }
    }

    private func flushWriteQueue(for peerID: String, peripheral: CBPeripheral, characteristic: CBCharacteristic) {
        while let next = outboundWriteQueueByPeerID[peerID]?.first {
            guard peripheral.canSendWriteWithoutResponse else { return }
            peripheral.writeValue(next, for: characteristic, type: .withoutResponse)
            outboundWriteQueueByPeerID[peerID]?.removeFirst()
        }
    }

    private func sendViaNotify(_ framedBytes: Data, to peerID: String) {
        guard let central = subscribedCentralsByPeerID[peerID] else { return }
        let chunkSize = max(20, central.maximumUpdateValueLength - GhostNetFragmentHeader.headerLength)
        let fragments = GhostNetOutboundFragmentPlanner.plan(framedBytes, maxChunkSize: chunkSize)
        outboundNotifyQueue.append(contentsOf: fragments.map { ($0, peerID) })
        flushNotifyQueue()
    }

    private func flushNotifyQueue() {
        guard let characteristic = mutableCharacteristic else { return }
        while let next = outboundNotifyQueue.first {
            guard let target = next.targetPeerID, let central = subscribedCentralsByPeerID[target] else {
                outboundNotifyQueue.removeFirst()
                continue
            }
            let didSend = peripheralManager.updateValue(next.fragment, for: characteristic, onSubscribedCentrals: [central])
            guard didSend else { return }
            outboundNotifyQueue.removeFirst()
        }
    }

    private func handleReassembled(_ wireBytes: Data, from peerID: String) {
        guard let (type, payload) = GhostNetNoiseFrame.unpack(wireBytes) else { return }
        switch type {
        case .handshake:
            handleHandshakeFrame(payload, from: peerID)
        case .encryptedPayload:
            handleEncryptedPayloadFrame(payload, from: peerID)
        }
    }

    private func handleHandshakeFrame(_ message: Data, from peerID: String) {
        let response: Data?
        do {
            response = try noiseSessionManager.handleIncomingHandshakeMessage(from: peerID, message: message)
        } catch {
            // Malformed or out-of-sequence handshake message from a peer —
            // drop it. A well-behaved peer's retry (or a fresh connection
            // attempt) recovers; there's no collision-recovery machinery
            // to invoke here (see this file's header).
            return
        }
        if let response {
            sendFramedBytes(GhostNetNoiseFrame.pack(.handshake, response), to: peerID)
        }
        if noiseSessionManager.isEstablished(for: peerID) {
            flushPendingPlaintextSends(to: peerID)
        }
    }

    private func handleEncryptedPayloadFrame(_ ciphertext: Data, from peerID: String) {
        guard let plaintext = try? noiseSessionManager.decrypt(ciphertext, from: peerID) else { return }
        delegate?.didReceive(.objectBytesReceived(peerID: peerID, bytes: plaintext))
    }

    private func handleInboundFragment(_ wireBytes: Data, from peerID: String) {
        guard let header = GhostNetFragmentHeader(wireBytes: wireBytes) else { return }
        var buffer = inboundAssemblyByPeerID[peerID] ?? GhostNetFragmentAssemblyBuffer()
        let result = buffer.append(header)
        inboundAssemblyByPeerID[peerID] = buffer
        if case let .complete(data) = result {
            handleReassembled(data, from: peerID)
        }
    }
}

// MARK: - CBCentralManagerDelegate (scanning + outbound connections)

extension GhostNetBLETransport: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central.state == .poweredOn else { return }
        central.scanForPeripherals(withServices: [Self.serviceUUID], options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let peerID = peripheral.identifier.uuidString
        let isConnectable = (advertisementData[CBAdvertisementDataIsConnectable] as? NSNumber)?.boolValue ?? true
        let candidate = GhostNetConnectionCandidate(
            peripheral: peripheral, peripheralID: peerID, rssi: RSSI.intValue,
            isConnectable: isConnectable, discoveredAt: Date()
        )

        let isConnected = connectedPeripheralsByPeerID[peerID] != nil
        let isConnecting = connectingPeerIDs.contains(peerID)
        let existingState = (isConnected || isConnecting)
            ? GhostNetExistingConnectionState(
                isConnecting: isConnecting, isConnected: isConnected,
                lastConnectionAttempt: lastConnectionAttemptByPeerID[peerID]
              )
            : nil
        let peripheralState: GhostNetPeripheralConnectionState = isConnected ? .connected : (isConnecting ? .connecting : .disconnected)
        let decision = connectionScheduler.handleDiscovery(
            candidate,
            connectedOrConnectingCount: connectedPeripheralsByPeerID.count + connectingPeerIDs.count,
            existingState: existingState,
            peripheralState: peripheralState,
            now: Date()
        )

        registry.updateLastSeen(peerID, at: Date())

        if decision == .connectNow {
            connectionScheduler.recordConnectionAttempt(at: Date())
            lastConnectionAttemptByPeerID[peerID] = Date()
            connectingPeerIDs.insert(peerID)
            central.connect(peripheral, options: nil)
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        let peerID = peripheral.identifier.uuidString
        connectingPeerIDs.remove(peerID)
        connectionScheduler.recordConnectionSuccess(peripheralID: peerID)
        connectedPeripheralsByPeerID[peerID] = peripheral
        peripheral.delegate = self
        peripheral.discoverServices([Self.serviceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        let peerID = peripheral.identifier.uuidString
        connectingPeerIDs.remove(peerID)
        connectionScheduler.recordConnectionTimeout(peripheralID: peerID, at: Date())
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        let peerID = peripheral.identifier.uuidString
        connectingPeerIDs.remove(peerID)
        connectionScheduler.recordDisconnectError(peripheralID: peerID, at: Date())
        connectedPeripheralsByPeerID.removeValue(forKey: peerID)
        writeCharacteristicByPeerID.removeValue(forKey: peerID)
        outboundWriteQueueByPeerID.removeValue(forKey: peerID)
        registry.markCentralLinkDown(peerID)
        // The Noise session (if any) belongs to this specific link — reset
        // it on disconnect. Without this, a stale established/handshaking
        // session would make `createInitiatorSession` throw
        // `.sessionAlreadyExists` on reconnect, silently breaking the peer
        // until app relaunch (see GhostNetNoiseSessionManager.swift).
        noiseSessionManager.removeSession(for: peerID)
        pendingPlaintextSendsByPeerID.removeValue(forKey: peerID)
        if !registry.isConnected(peerID) {
            delegate?.didReceive(.peerLost(peerID: peerID))
        }
    }
}

// MARK: - CBPeripheralDelegate (the peripherals we connected out to as a central)

extension GhostNetBLETransport: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let service = peripheral.services?.first(where: { $0.uuid == Self.serviceUUID }) else { return }
        peripheral.discoverCharacteristics([Self.characteristicUUID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let characteristic = service.characteristics?.first(where: { $0.uuid == Self.characteristicUUID }) else { return }
        let peerID = peripheral.identifier.uuidString
        writeCharacteristicByPeerID[peerID] = characteristic
        peripheral.setNotifyValue(true, for: characteristic)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, characteristic.isNotifying else { return }
        let peerID = peripheral.identifier.uuidString
        registry.markCentralLinkUp(peerID)
        delegate?.didReceive(.peerDiscovered(GhostNetPeerSnapshot(peerID: peerID, isConnected: true, lastSeen: Date())))
        // We dialed this connection (we're BLE central on this link), so
        // we're the Noise initiator — see this file's header for why this
        // rule needs no collision handling.
        initiateHandshakeIfNeeded(with: peerID)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, let data = characteristic.value else { return }
        let peerID = peripheral.identifier.uuidString
        registry.updateLastSeen(peerID, at: Date())
        handleInboundFragment(data, from: peerID)
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        // .withoutResponse writes don't call this; present for completeness
        // if a future revision switches to .withResponse for reliability.
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        let peerID = peripheral.identifier.uuidString
        guard let characteristic = writeCharacteristicByPeerID[peerID] else { return }
        flushWriteQueue(for: peerID, peripheral: peripheral, characteristic: characteristic)
    }
}

// MARK: - CBPeripheralManagerDelegate (advertising + inbound writes from centrals)

extension GhostNetBLETransport: CBPeripheralManagerDelegate {
    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        guard peripheral.state == .poweredOn else { return }

        let characteristic = CBMutableCharacteristic(
            type: Self.characteristicUUID,
            properties: [.write, .writeWithoutResponse, .notify],
            value: nil,
            permissions: [.writeable]
        )
        mutableCharacteristic = characteristic

        let service = CBMutableService(type: Self.serviceUUID, primary: true)
        service.characteristics = [characteristic]
        peripheral.add(service)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        guard error == nil else { return }
        peripheral.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [Self.serviceUUID]])
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didSubscribeTo characteristic: CBCharacteristic) {
        let peerID = central.identifier.uuidString
        subscribedCentralsByPeerID[peerID] = central
        registry.markPeripheralLinkUp(peerID)
        delegate?.didReceive(.peerDiscovered(GhostNetPeerSnapshot(peerID: peerID, isConnected: true, lastSeen: Date())))
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didUnsubscribeFrom characteristic: CBCharacteristic) {
        let peerID = central.identifier.uuidString
        subscribedCentralsByPeerID.removeValue(forKey: peerID)
        registry.markPeripheralLinkDown(peerID)
        noiseSessionManager.removeSession(for: peerID)
        pendingPlaintextSendsByPeerID.removeValue(forKey: peerID)
        if !registry.isConnected(peerID) {
            delegate?.didReceive(.peerLost(peerID: peerID))
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        for request in requests {
            guard request.characteristic.uuid == Self.characteristicUUID, let data = request.value else { continue }
            let peerID = request.central.identifier.uuidString
            registry.updateLastSeen(peerID, at: Date())
            handleInboundFragment(data, from: peerID)
            peripheral.respond(to: request, withResult: .success)
        }
    }

    func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        flushNotifyQueue()
    }
}
