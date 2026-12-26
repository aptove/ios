import XCTest
@testable import Aptove

final class BiometricLockTests: XCTestCase {

    func testColdStartLocksWhenBiometricEnabled() {
        XCTAssertTrue(
            BiometricLockPolicy.shouldLockOnColdStart(biometricEnabled: true),
            "Should always lock on cold start when biometrics are enabled"
        )
    }

    func testColdStartDoesNotLockWhenBiometricDisabled() {
        XCTAssertFalse(
            BiometricLockPolicy.shouldLockOnColdStart(biometricEnabled: false),
            "Should not lock when biometrics are disabled"
        )
    }
}
