import XCTest
@testable import ClaudeVision

final class SpeechRateTests: XCTestCase {
    func testParse() {
        XCTAssertEqual(SpeechRate.parse("Talk faster"), .faster)
        XCTAssertEqual(SpeechRate.parse("can you speak faster please"), .faster)
        XCTAssertEqual(SpeechRate.parse("slow down a little"), .slower)
        XCTAssertEqual(SpeechRate.parse("Slower."), .slower)
        XCTAssertEqual(SpeechRate.parse("normal speed"), .normal)
        XCTAssertNil(SpeechRate.parse("how do I make the car go faster"))
        XCTAssertNil(SpeechRate.parse("slow down the video"))
    }

    func testApplyClamps() {
        XCTAssertEqual(SpeechRate.apply(.faster, to: 1.0), 1.15, accuracy: 0.001)
        XCTAssertEqual(SpeechRate.apply(.slower, to: 1.0), 0.85, accuracy: 0.001)
        XCTAssertEqual(SpeechRate.apply(.faster, to: 1.6), 1.6, accuracy: 0.001)
        XCTAssertEqual(SpeechRate.apply(.slower, to: 0.7), 0.7, accuracy: 0.001)
        XCTAssertEqual(SpeechRate.apply(.normal, to: 1.45), 1.0, accuracy: 0.001)
    }
}
