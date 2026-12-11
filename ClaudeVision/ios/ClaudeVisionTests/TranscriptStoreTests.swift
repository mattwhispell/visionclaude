import XCTest
@testable import ClaudeVision

final class TranscriptStoreTests: XCTestCase {
    func testRoundTrip() throws {
        let when = Date(timeIntervalSince1970: 1_800_000_000)
        let messages = [
            TranscriptMessage(role: .user, text: "what's this?", hostName: "PC", thumbnail: Data([1, 2, 3]), timestamp: when),
            TranscriptMessage(role: .assistant, text: "A multimeter.", hostName: "PC",
                              imageURL: URL(string: "http://pc:18790/files/a.jpg"), timestamp: when),
            TranscriptMessage(role: .system, text: "Switched to Laptop.", timestamp: when),
        ]
        let data = try XCTUnwrap(TranscriptStore.encode(messages))
        let back = TranscriptStore.decode(data)
        XCTAssertEqual(back.map(\.text), messages.map(\.text))
        XCTAssertEqual(back.map(\.hostName), messages.map(\.hostName))
        XCTAssertEqual(back[0].thumbnail, Data([1, 2, 3]))
        XCTAssertEqual(back[1].imageURL, messages[1].imageURL)
        XCTAssertEqual(back[2].timestamp, when)
        XCTAssertEqual(back[1].role, .assistant)
    }

    func testKeepsOnlyTheLastMessages() throws {
        let many = (0..<(TranscriptStore.limit + 20)).map { TranscriptMessage(role: .user, text: "\($0)") }
        let back = TranscriptStore.decode(try XCTUnwrap(TranscriptStore.encode(many)))
        XCTAssertEqual(back.count, TranscriptStore.limit)
        XCTAssertEqual(back.last?.text, "\(TranscriptStore.limit + 19)")
    }

    func testGarbageDecodesToNothing() {
        XCTAssertTrue(TranscriptStore.decode(Data("not json".utf8)).isEmpty)
    }
}
