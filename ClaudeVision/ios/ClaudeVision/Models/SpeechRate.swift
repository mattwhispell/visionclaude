import Foundation

/// "Talk faster" / "slow down": the phone voice's speed, as a multiple of the normal rate.
enum SpeechRate {
    static let normal = 1.0
    static let step = 0.15
    static let range = 0.7...1.6

    enum Change: Equatable { case faster, slower, normal }

    private static let faster: Set<String> = [
        "faster", "talk faster", "speak faster", "speed up", "go faster", "a bit faster", "a little faster",
        "read faster", "say it faster", "hurry up",
    ]
    private static let slower: Set<String> = [
        "slower", "talk slower", "speak slower", "slow down", "go slower", "a bit slower", "a little slower",
        "read slower", "talk more slowly", "speak more slowly", "more slowly",
    ]
    private static let reset: Set<String> = [
        "normal speed", "talk normally", "speak normally", "normal pace", "reset the speed", "default speed",
    ]

    /// The change a whole utterance asks for, or nil.
    static func parse(_ text: String) -> Change? {
        var words = HostRouting.normalize(text).split(separator: " ").map(String.init)
        while let first = words.first, ["please", "can", "could", "you", "ok", "okay", "hey", "claude"].contains(first) {
            words.removeFirst()
        }
        while let last = words.last, ["please", "thanks", "a", "bit", "little"].contains(last), words.count > 1 {
            words.removeLast()
        }
        let phrase = words.joined(separator: " ")
        if faster.contains(phrase) { return .faster }
        if slower.contains(phrase) { return .slower }
        if reset.contains(phrase) { return .normal }
        return nil
    }

    /// The new multiplier after a change, kept in `range`.
    static func apply(_ change: Change, to current: Double) -> Double {
        let next: Double
        switch change {
        case .faster: next = current + step
        case .slower: next = current - step
        case .normal: next = normal
        }
        return min(range.upperBound, max(range.lowerBound, (next * 100).rounded() / 100))
    }
}
