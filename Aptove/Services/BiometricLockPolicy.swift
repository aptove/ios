import Foundation

/// Pure-function policy for biometric lock decisions.
/// Extracted from AptoveApp so the logic is unit-testable without SwiftUI scene phases.
enum BiometricLockPolicy {

    /// Whether the app should lock on cold start (splash screen).
    /// Always locks when biometrics are enabled.
    static func shouldLockOnColdStart(biometricEnabled: Bool) -> Bool {
        biometricEnabled
    }
}
