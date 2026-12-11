import XCTest
@testable import ClaudeVision

final class ModeCommandTests: XCTestCase {
    let modes = VisionMode.builtInModes

    func testSwitchByName() {
        XCTAssertEqual(ModeCommand.parse("Switch to mechanic mode", modes: modes)?.id, "mechanic")
        XCTAssertEqual(ModeCommand.parse("plumber mode", modes: modes)?.id, "plumber")
        XCTAssertEqual(ModeCommand.parse("use the HVAC mode please", modes: modes), nil) // "please" after "mode"
        XCTAssertEqual(ModeCommand.parse("use HVAC mode", modes: modes)?.id, "hvac")
        XCTAssertEqual(ModeCommand.parse("go to normal mode.", modes: modes)?.id, "general")
        XCTAssertEqual(ModeCommand.parse("QR code mode", modes: modes)?.id, "qr_scanner")
        XCTAssertEqual(ModeCommand.parse("document mode", modes: modes)?.id, "document_reader")
    }

    func testNotCommands() {
        XCTAssertNil(ModeCommand.parse("how do I fix this plumbing", modes: modes))
        XCTAssertNil(ModeCommand.parse("what mode", modes: modes))
        XCTAssertNil(ModeCommand.parse("switch to airplane mode", modes: modes))
        XCTAssertNil(ModeCommand.parse("mode", modes: modes))
    }
}
