import Foundation

// Adapted close to as-is from bitchat's BLEScanDutyPolicy
// (bitchat/Services/BLE/BLEScanDutyPolicy.swift, commit
// 9b84b361225facd8e623f25d76f889d3dc54a879, 2026-08-10 —
// github.com/permissionlesstech/bitchat). Pure duty-cycle math with zero
// peer/chat-type coupling — see docs/bitchat-lift-plan.md. Only change:
// bitchat's `TransportConfig.*` constants replaced with GhostNet's own
// default values (both `highDegreeThreshold` and the on/off durations were
// parameters already, not hardcoded, so this needed no structural change).

enum GhostNetScanDutyPlan: Equatable {
    case continuous
    case dutyCycle(onDuration: TimeInterval, offDuration: TimeInterval)
}

/// Decides whether to scan continuously or duty-cycle the BLE scan to save
/// battery, per concept doc §17. Never duty-cycles while isolated (0-2
/// connections) or right after traffic, so a lone device in a crowd stays
/// maximally discoverable/discovering.
enum GhostNetScanDutyPolicy {
    static func plan(
        dutyEnabled: Bool,
        appIsActive: Bool,
        connectedCount: Int,
        hasRecentTraffic: Bool,
        highDegreeThreshold: Int = 4,
        denseOnDuration: TimeInterval = 1.5,
        denseOffDuration: TimeInterval = 3.0,
        sparseOnDuration: TimeInterval = 3.0,
        sparseOffDuration: TimeInterval = 2.0
    ) -> GhostNetScanDutyPlan {
        let forceContinuousScan = connectedCount <= 2 || hasRecentTraffic
        let shouldDutyCycle = dutyEnabled && appIsActive && connectedCount > 0 && !forceContinuousScan

        guard shouldDutyCycle else {
            return .continuous
        }

        if connectedCount >= highDegreeThreshold {
            return .dutyCycle(onDuration: denseOnDuration, offDuration: denseOffDuration)
        }

        return .dutyCycle(onDuration: sparseOnDuration, offDuration: sparseOffDuration)
    }
}
