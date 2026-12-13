import Foundation

/// Pure-function policy for biometric lock decisions.
/// Extracted from AptoveApp so the logic is unit-testable without SwiftUI scene phases.
enum BiometricLockPolicy {

    /// Grace period before the app re-locks after being backgrounded (30 minutes).
    static let gracePeriodSeconds: TimeInterval = 1800

    /// Whether the app should lock when returning from background.
    /// Returns `true` only when biometrics are enabled AND the app has been
    /// backgrounded longer than the grace period.
    static func shouldLockOnForeground(
        biometricEnabled: Bool,
        backgroundedAt: Date?,
        now: Date = Date()
    ) -> Bool {
        guard biometricEnabled, let backgroundedAt else { return false }
        return now.timeIntervalSince(backgroundedAt) >= gracePeriodSeconds
    }

    /// Whether the app should lock on cold start (splash screen).
    /// Respects the grace period when a persisted background timestamp is available,
    /// so that an iOS-killed-and-relaunched app behaves the same as a warm return.
    static func shouldLockOnColdStart(
        biometricEnabled: Bool,
        backgroundedAt: Date?,
        now: Date = Date()
    ) -> Bool {
        guard biometricEnabled else { return false }
        guard let backgroundedAt else { return true }
        return now.timeIntervalSince(backgroundedAt) >= gracePeriodSeconds
    }
}
