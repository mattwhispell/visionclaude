import Foundation

/// Barge-in: what the glasses hear while a reply is playing. Only clear interruptions
/// (a stop phrase or "Hey Claude") cut the reply off; other talk, like chatting with a
/// friend, is ignored.
enum BargeIn {
    private static let stopPhrases =
        #"stop|wait|hold on|hold up|hang on|pause|enough|that.?s enough|never ?mind|cancel|quiet|be quiet|shut up|shush|one sec(ond)?"#

    private static let stopRegex = try! NSRegularExpression(
        pattern: #"\b("# + stopPhrases + #")\b"#, options: .caseInsensitive)

    /// Nothing but a stop phrase, e.g. "Okay, stop." or "wait please".
    private static let onlyStopRegex = try! NSRegularExpression(
        pattern: #"^\W*((ok|okay|oh|no|hey|claude|please)\W+)*("# + stopPhrases
            + #")(\W+(it|that|please|claude|a sec(ond)?|a minute|talking))*\W*$"#,
        options: .caseInsensitive)

    /// True if `heard` should cut off the reply being spoken. The glasses' mic also hears the
    /// reply itself, so a phrase that's in the reply doesn't count.
    static func shouldInterrupt(heard: String, speaking: String) -> Bool {
        if WakeWord.matches(heard) { return !WakeWord.matches(speaking) }
        guard let match = stopRegex.firstMatch(in: heard, range: NSRange(heard.startIndex..., in: heard)),
              let range = Range(match.range, in: heard) else { return false }
        let phrase = NSRegularExpression.escapedPattern(for: String(heard[range]))
        return speaking.range(of: #"\b"# + phrase + #"\b"#, options: [.regularExpression, .caseInsensitive]) == nil
    }

    /// The utterance only said "stop" (or similar): it isn't a question to send to Claude.
    static func isOnlyStop(_ text: String) -> Bool {
        onlyStopRegex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }
}
