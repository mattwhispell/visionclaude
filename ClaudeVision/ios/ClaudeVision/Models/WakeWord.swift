import Foundation

/// "Hey Claude", plus spellings speech recognition often produces for "Claude".
enum WakeWord {
    private static let regex = try! NSRegularExpression(
        pattern: #"\b(hey|hi|ok|okay)[\s,]+(claude|cloud|clod|claud|clawed)\b[\s,.!?]*"#,
        options: .caseInsensitive
    )

    static func matches(_ text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// What follows the wake word: nil if there's no wake word, "" for a bare "Hey Claude".
    static func command(in text: String) -> String? {
        guard let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let end = Range(match.range, in: text)?.upperBound else { return nil }
        return text[end...].trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
