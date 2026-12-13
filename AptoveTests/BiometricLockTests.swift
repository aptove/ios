import XCTest
@testable import Aptove

final class BiometricLockTests: XCTestCase {

    // MARK: - Cold start

    func testColdStartLocksWhenBiometricEnabledNoTimestamp() {
        XCTAssertTrue(
            BiometricLockPolicy.shouldLockOnColdStart(biometricEnabled: true, backgroundedAt: nil),
            "Should lock on cold start with no persisted timestamp (first launch or very old kill)"
        )
    }

    func testColdStartDoesNotLockWhenBiometricDisabled() {
        XCTAssertFalse(BiometricLockPolicy.shouldLockOnColdStart(biometricEnabled: false, backgroundedAt: nil))
    }

    func testColdStartWithinGracePeriodDoesNotLock() {
        let backgroundedAt = Date(timeIntervalSinceNow: -600) // 10 minutes ago
        XCTAssertFalse(
            BiometricLockPolicy.shouldLockOnColdStart(biometricEnabled: true, backgroundedAt: backgroundedAt),
            "Should not lock on cold start when last backgrounded within grace period (iOS killed the process)"
        )
    }

    func testColdStartExceedingGracePeriodLocks() {
        let backgroundedAt = Date(timeIntervalSinceNow: -1801) // 30 min + 1 sec ago
        XCTAssertTrue(
            BiometricLockPolicy.shouldLockOnColdStart(biometricEnabled: true, backgroundedAt: backgroundedAt),
            "Should lock on cold start when last backgrounded longer than grace period"
        )
    }

    // MARK: - Grace period (foreground return)

    func testBackgroundWithinGracePeriodDoesNotLock() {
        let backgroundedAt = Date(timeIntervalSinceNow: -600) // 10 minutes ago
        XCTAssertFalse(
            BiometricLockPolicy.shouldLockOnForeground(
                biometricEnabled: true,
                backgroundedAt: backgroundedAt
            ),
            "Should not lock when backgrounded for less than 30 minutes"
        )
    }

    func testBackgroundExceedingGracePeriodLocks() {
        let backgroundedAt = Date(timeIntervalSinceNow: -1801) // 30 min + 1 sec ago
        XCTAssertTrue(
            BiometricLockPolicy.shouldLockOnForeground(
                biometricEnabled: true,
                backgroundedAt: backgroundedAt
            ),
            "Should lock when backgrounded for more than 30 minutes"
        )
    }

    func testBackgroundExactlyAtGracePeriodLocks() {
        let now = Date()
        let backgroundedAt = now.addingTimeInterval(-BiometricLockPolicy.gracePeriodSeconds)
        XCTAssertTrue(
            BiometricLockPolicy.shouldLockOnForeground(
                biometricEnabled: true,
                backgroundedAt: backgroundedAt,
                now: now
            ),
            "Should lock when backgrounded for exactly 30 minutes"
        )
    }

    func testBackgroundWithBiometricDisabledNeverLocks() {
        let backgroundedAt = Date(timeIntervalSinceNow: -7200) // 2 hours ago
        XCTAssertFalse(
            BiometricLockPolicy.shouldLockOnForeground(
                biometricEnabled: false,
                backgroundedAt: backgroundedAt
            ),
            "Should never lock when biometrics are disabled"
        )
    }

    func testNoBackgroundTimestampDoesNotLock() {
        XCTAssertFalse(
            BiometricLockPolicy.shouldLockOnForeground(
                biometricEnabled: true,
                backgroundedAt: nil
            ),
            "Should not lock when there is no background timestamp (app terminated and relaunched — cold start path handles this)"
        )
    }

    func testGracePeriodIsThirtyMinutes() {
        XCTAssertEqual(BiometricLockPolicy.gracePeriodSeconds, 1800, "Grace period should be 30 minutes")
    }
}
