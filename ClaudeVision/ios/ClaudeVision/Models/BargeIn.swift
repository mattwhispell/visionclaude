import Foundation

/// Voice control words: cutting off a reply (barge-in) and ending the conversation.
/// Only clear phrases count; other talk, like chatting with a friend, is ignored.
enum BargeIn {
    enum Intent: Equatable {
        case pause // "wait", "hold on": stop talking, keep listening
        case end   // "okay, that's good", "stop", "thanks": stop talking and listening
    }

    private static let pausePhrases = #"wait|hold on|hold up|hang on|pause|(just )?(a|one) sec(ond)?|one moment"#
    private static let endPhrases = #"stop|stop talking|enough|that.?s enough|never ?mind|cancel|quiet|be quiet|shut up|shush|that.?s (good|all|it|fine|great|perfect)|all good|(i.?m|we.?re) (good|done|all set)|got it|thanks|thank you|goodbye|bye"#
    /// Words that can surround those phrases without making them a question.
    private static let fillers = #"ok|okay|oh|no|yeah|yep|yes|alright|all right|cool|great|perfect|hey|claude|please|so|well|now|it|that|talking|for now|so much|then|very much|a minute"#

    /// Phrases that cut off a reply anywhere in what's heard, even mid-sentence.
    private static let interruptRegex = try! NSRegularExpression(
        pattern: #"\b(stop|wait|hold on|hold up|hang on|pause|enough|never ?mind|cancel|be quiet|shut up|shush|one sec(ond)?)\b"#,
        options: .caseInsensitive)

    /// The whole utterance is control words, nothing else.
    private static let onlyControlRegex = try! NSRegularExpression(
        pattern: #"^\W*(?:(?:"# + endPhrases + "|" + pausePhrases + "|" + fillers + #")\b\W*)+$"#,
        options: .caseInsensitive)
    private static let endRegex = try! NSRegularExpression(
        pattern: #"\b("# + endPhrases + #")\b"#, options: .caseInsensitive)
    private static let pauseRegex = try! NSRegularExpression(
        pattern: #"\b("# + pausePhrases + #")\b"#, options: .caseInsensitive)

    private static func found(_ regex: NSRegularExpression, in text: String) -> Range<String.Index>? {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)).flatMap { Range($0.range, in: text) }
    }

    /// What an utterance means if it's only control words; nil if it's a question or talk.
    static func intent(_ text: String) -> Intent? {
        guard found(onlyControlRegex, in: text) != nil else { return nil }
        if found(endRegex, in: text) != nil { return .end }
        if found(pauseRegex, in: text) != nil { return .pause }
        return nil // only fillers, like "okay"
    }

    /// True if `heard` (so far) should cut off the reply being spoken. The glasses' mic also hears
    /// the reply itself, so a phrase that's in the reply doesn't count. Use `isFinal` for whole
    /// utterances: "that's good" only counts once nothing follows it.
    static func shouldInterrupt(heard: String, speaking: String, isFinal: Bool) -> Bool {
        if WakeWord.matches(heard) { return !WakeWord.matches(speaking) }
        if let range = found(interruptRegex, in: heard) {
            let phrase = NSRegularExpression.escapedPattern(for: String(heard[range]))
            if speaking.range(of: #"\b"# + phrase + #"\b"#, options: [.regularExpression, .caseInsensitive]) == nil {
                return true
            }
        }
        return isFinal && intent(heard) != nil && speaking.range(of: heard, options: .caseInsensitive) == nil
    }
}
