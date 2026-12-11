import XCTest
@testable import ClaudeVision

final class BatteryWarningTests: XCTestCase {
    func testWarnsOnceAtEachThreshold() {
        var warning = BatteryWarning()
        XCTAssertNil(warning.update(level: 80))
        XCTAssertNil(warning.update(level: 21))
        XCTAssertEqual(warning.update(level: 20), "Glasses battery is at 20 percent.")
        XCTAssertNil(warning.update(level: 19))
        XCTAssertNil(warning.update(level: 15))
        XCTAssertEqual(warning.update(level: 9), "Glasses battery is at 9 percent. Charge them soon.")
        XCTAssertNil(warning.update(level: 5))
    }

    func testRearmsAfterCharging() {
        var warning = BatteryWarning()
        XCTAssertNotNil(warning.update(level: 18))
        XCTAssertNil(warning.update(level: 25)) // charging a little doesn't re-arm
        XCTAssertNil(warning.update(level: 18))
        XCTAssertNil(warning.update(level: 60))
        XCTAssertNotNil(warning.update(level: 20))
    }

    func testFirstReadingAlreadyLow() {
        var warning = BatteryWarning()
        XCTAssertEqual(warning.update(level: 7), "Glasses battery is at 7 percent. Charge them soon.")
        XCTAssertNil(warning.update(level: 6))
        XCTAssertNil(warning.update(level: nil))
    }
}
