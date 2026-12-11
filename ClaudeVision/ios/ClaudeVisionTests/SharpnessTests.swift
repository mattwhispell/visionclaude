import XCTest
import UIKit
@testable import ClaudeVision

final class SharpnessTests: XCTestCase {
    func testFlatImageHasNoSharpness() {
        let flat = [UInt8](repeating: 128, count: 16 * 16)
        XCTAssertEqual(Sharpness.laplacianVariance(flat, width: 16, height: 16), 0, accuracy: 0.0001)
    }

    func testEdgesScoreHigherThanBlur() {
        let size = 32
        // Hard checkerboard (sharp) vs. a smooth horizontal ramp (blurred).
        let sharp = (0..<(size * size)).map { i -> UInt8 in ((i % size) / 4 + (i / size) / 4) % 2 == 0 ? 0 : 255 }
        let ramp = (0..<(size * size)).map { i -> UInt8 in UInt8((i % size) * 255 / (size - 1)) }
        let sharpScore = Sharpness.laplacianVariance(sharp, width: size, height: size)
        let rampScore = Sharpness.laplacianVariance(ramp, width: size, height: size)
        XCTAssertGreaterThan(sharpScore, Sharpness.sharpEnough)
        XCTAssertLessThan(rampScore, sharpScore / 10)
    }

    func testTinyImages() {
        XCTAssertEqual(Sharpness.laplacianVariance([1, 2, 3, 4], width: 2, height: 2), 0)
    }

    func testScoresARealImage() {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64))
        let image = renderer.image { context in
            UIColor.white.setFill(); context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
            UIColor.black.setFill(); context.fill(CGRect(x: 16, y: 16, width: 32, height: 32))
        }
        XCTAssertNotNil(Sharpness.score(image))
        XCTAssertGreaterThan(Sharpness.score(image) ?? 0, 0)
    }
}
