import Foundation

// Adapted close to as-is from bitchat's BLEConnectionScheduler
// (bitchat/Services/BLE/BLEConnectionScheduler.swift, commit
// 9b84b361225facd8e623f25d76f889d3dc54a879, 2026-08-10 —
// github.com/permissionlesstech/bitchat). See docs/bitchat-lift-plan.md:
// this file is generic over `Peripheral` and touches only RSSI/Date/String
// peripheral IDs, no bitchat-specific chat/peer types, so it genuinely is
// a close-to-as-is reuse (unlike most of the other files that doc named).
// Only change: bitchat's `TransportConfig.*` static constants (shared with
// the rest of its BLE stack) are replaced with GhostNet's own default
// values, since GhostNet has no equivalent shared config type yet.

struct GhostNetConnectionCandidate<Peripheral> {
    let peripheral: Peripheral
    let peripheralID: String
    let rssi: Int
    let isConnectable: Bool
    let discoveredAt: Date
}

struct GhostNetExistingConnectionState {
    let isConnecting: Bool
    let isConnected: Bool
    let lastConnectionAttempt: Date?
}

enum GhostNetPeripheralConnectionState {
    case disconnected
    case connecting
    case connected
}

enum GhostNetDiscoveryDecision: Equatable {
    case ignore
    case queued
    case scheduleRetry(after: TimeInterval)
    case cancelStaleConnection
    case connectNow
}

enum GhostNetConnectionQueueDecision<Peripheral> {
    case none
    case retryAfter(TimeInterval)
    case connect(GhostNetConnectionCandidate<Peripheral>)
}

/// Decides which discovered peripherals to connect to and when, so a
/// device sitting in a crowd of many advertisers doesn't try to connect to
/// all of them at once (concept doc §17: battery cost of continuous
/// discovery/sync/caching).
final class GhostNetConnectionScheduler<Peripheral> {
    private let maxCentralLinks: Int
    private let connectRateLimitInterval: TimeInterval
    private let candidateCap: Int
    private let weakLinkCooldownSeconds: TimeInterval
    private let weakLinkRSSICutoff: Int

    private var lastGlobalConnectAttempt: Date = .distantPast
    private var candidates: [GhostNetConnectionCandidate<Peripheral>] = []
    private var failureCounts: [String: Int] = [:]
    private var recentConnectTimeouts: [String: Date] = [:]
    private var recentDisconnects: [String: Date] = [:]
    private var lastIsolatedAt: Date?

    private let initialDynamicRSSIThreshold: Int
    private(set) var dynamicRSSIThreshold: Int

    var candidateCount: Int {
        candidates.count
    }

    init(
        maxCentralLinks: Int = 6,
        connectRateLimitInterval: TimeInterval = 0.5,
        candidateCap: Int = 20,
        weakLinkCooldownSeconds: TimeInterval = 15,
        weakLinkRSSICutoff: Int = -85,
        dynamicRSSIThreshold: Int = -90
    ) {
        self.maxCentralLinks = maxCentralLinks
        self.connectRateLimitInterval = connectRateLimitInterval
        self.candidateCap = candidateCap
        self.weakLinkCooldownSeconds = weakLinkCooldownSeconds
        self.weakLinkRSSICutoff = weakLinkRSSICutoff
        self.initialDynamicRSSIThreshold = dynamicRSSIThreshold
        self.dynamicRSSIThreshold = dynamicRSSIThreshold
    }

    func handleDiscovery(
        _ candidate: GhostNetConnectionCandidate<Peripheral>,
        connectedOrConnectingCount: Int,
        existingState: GhostNetExistingConnectionState?,
        peripheralState: GhostNetPeripheralConnectionState,
        now: Date
    ) -> GhostNetDiscoveryDecision {
        guard candidate.isConnectable else { return .ignore }

        if candidate.rssi <= dynamicRSSIThreshold {
            enqueue(candidate)
            return .queued
        }

        if connectedOrConnectingCount >= maxCentralLinks {
            enqueue(candidate)
            return .queued
        }

        if let retryDelay = rateLimitRetryDelay(now: now) {
            enqueue(candidate)
            return .scheduleRetry(after: retryDelay)
        }

        if let existingState {
            if existingState.isConnected || existingState.isConnecting {
                return .ignore
            }

            if let lastAttempt = existingState.lastConnectionAttempt,
               now.timeIntervalSince(lastAttempt) < 2.0 {
                return .ignore
            }
        }

        if let lastTimeout = recentConnectTimeouts[candidate.peripheralID],
           now.timeIntervalSince(lastTimeout) < 30 {
            return .ignore
        }

        if let lastDisconnect = recentDisconnects[candidate.peripheralID],
           now.timeIntervalSince(lastDisconnect) < 3 {
            return .ignore
        }

        switch peripheralState {
        case .disconnected:
            return .connectNow
        case .connecting, .connected:
            return .cancelStaleConnection
        }
    }

    func enqueue(_ candidate: GhostNetConnectionCandidate<Peripheral>) {
        if let existingIndex = candidates.firstIndex(where: { $0.peripheralID == candidate.peripheralID }) {
            candidates[existingIndex] = candidate
        } else {
            candidates.append(candidate)
        }

        candidates.sort {
            if $0.rssi != $1.rssi { return $0.rssi > $1.rssi }
            return $0.discoveredAt < $1.discoveredAt
        }
        if candidates.count > candidateCap {
            candidates.removeLast(candidates.count - candidateCap)
        }
    }

    func nextCandidate(
        connectedOrConnectingCount: Int,
        isAlreadyConnectingOrConnected: (String) -> Bool,
        now: Date
    ) -> GhostNetConnectionQueueDecision<Peripheral> {
        guard connectedOrConnectingCount < maxCentralLinks else { return .none }

        if let retryDelay = rateLimitRetryDelay(now: now) {
            return .retryAfter(retryDelay)
        }

        while !candidates.isEmpty {
            candidates.sort { score($0, now: now) > score($1, now: now) }
            let candidate = candidates.removeFirst()
            guard candidate.isConnectable else { continue }

            if let delay = weakLinkRetryDelay(for: candidate, now: now) {
                enqueue(candidate)
                return .retryAfter(delay)
            }

            if let delay = disconnectSettleDelay(for: candidate, now: now) {
                enqueue(candidate)
                return .retryAfter(delay)
            }

            if isAlreadyConnectingOrConnected(candidate.peripheralID) {
                continue
            }

            return .connect(candidate)
        }

        return .none
    }

    func recordConnectionAttempt(at now: Date) {
        lastGlobalConnectAttempt = now
    }

    func recordConnectionSuccess(peripheralID: String) {
        failureCounts[peripheralID] = 0
        recentConnectTimeouts.removeValue(forKey: peripheralID)
        recentDisconnects.removeValue(forKey: peripheralID)
    }

    func recordConnectionFailure(peripheralID: String) {
        failureCounts[peripheralID, default: 0] += 1
    }

    func recordDisconnectError(peripheralID: String, at now: Date) {
        recentDisconnects[peripheralID] = now
    }

    func recordConnectionTimeout(peripheralID: String, at now: Date) {
        recentConnectTimeouts[peripheralID] = now
        recordConnectionFailure(peripheralID: peripheralID)
    }

    func pruneConnectionTimeouts(before cutoff: Date) {
        recentConnectTimeouts = recentConnectTimeouts.filter { $0.value >= cutoff }
        recentDisconnects = recentDisconnects.filter { $0.value >= cutoff }
    }

    func reset() {
        lastGlobalConnectAttempt = .distantPast
        candidates.removeAll()
        failureCounts.removeAll()
        recentConnectTimeouts.removeAll()
        recentDisconnects.removeAll()
        lastIsolatedAt = nil
        dynamicRSSIThreshold = initialDynamicRSSIThreshold
    }

    @discardableResult
    func updateRSSIThreshold(
        connectedCount: Int,
        connectedOrConnectingLinkCount: Int,
        now: Date
    ) -> Int {
        if connectedCount == 0 {
            if lastIsolatedAt == nil { lastIsolatedAt = now }
            let isolatedAt = lastIsolatedAt ?? now
            let elapsed = now.timeIntervalSince(isolatedAt)
            dynamicRSSIThreshold = elapsed > 20 ? -95 : -90
            return dynamicRSSIThreshold
        }

        lastIsolatedAt = nil
        var threshold = -90
        if connectedOrConnectingLinkCount >= maxCentralLinks || candidates.count >= candidateCap {
            threshold = -80
        }

        dynamicRSSIThreshold = threshold
        return threshold
    }

    private func rateLimitRetryDelay(now: Date) -> TimeInterval? {
        let elapsed = now.timeIntervalSince(lastGlobalConnectAttempt)
        guard elapsed < connectRateLimitInterval else { return nil }
        return connectRateLimitInterval - elapsed + 0.05
    }

    private func weakLinkRetryDelay(
        for candidate: GhostNetConnectionCandidate<Peripheral>,
        now: Date
    ) -> TimeInterval? {
        guard let lastTimeout = recentConnectTimeouts[candidate.peripheralID] else { return nil }
        let elapsed = now.timeIntervalSince(lastTimeout)
        guard elapsed < weakLinkCooldownSeconds && candidate.rssi <= weakLinkRSSICutoff else { return nil }
        let remaining = weakLinkCooldownSeconds - elapsed
        return min(max(2.0, remaining), 15.0)
    }

    private func disconnectSettleDelay(
        for candidate: GhostNetConnectionCandidate<Peripheral>,
        now: Date
    ) -> TimeInterval? {
        guard let lastDisconnect = recentDisconnects[candidate.peripheralID] else { return nil }
        let remaining = 3 - now.timeIntervalSince(lastDisconnect)
        guard remaining > 0 else { return nil }
        return remaining + 0.05
    }

    private func score(_ candidate: GhostNetConnectionCandidate<Peripheral>, now: Date) -> Int {
        let failures = failureCounts[candidate.peripheralID] ?? 0
        let penalty = min(20, 1 << min(4, failures))
        let timeoutBias = recentConnectTimeouts[candidate.peripheralID].map {
            now.timeIntervalSince($0) < 60 ? 10 : 0
        } ?? 0
        let base = (candidate.isConnectable ? 1000 : 0) + (candidate.rssi + 100) * 2
        let recency = -Int(now.timeIntervalSince(candidate.discoveredAt) * 10)
        return base + recency - penalty - timeoutBias
    }
}
