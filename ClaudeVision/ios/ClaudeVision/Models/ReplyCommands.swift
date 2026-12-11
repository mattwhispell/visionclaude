import Foundation

/// Spoken requests about the last reply, handled on the phone: "repeat that" replays it with no
/// round trip; "shorter" / "more detail" ask the same computer to answer again.
/// Only whole utterances count ("say that again"), never words inside a longer question.
enum ReplyCommand: Equatable {
    case repeatLast
    case shorter
    case moreDetail

    /// The instruction sent to Claude for `.shorter` / `.moreDetail`.
    var instruction: String? {
        switch self {
        case .repeatLast: return nil
        case .shorter: return "Answer that again, much shorter: one or two sentences."
        case .moreDetail: return "Answer that again in more detail."
        }
    }

    private static let lead = #"(?:(?:ok|okay|um|uh|oh|sorry|wait|hold on|hey|claude|please|so|just|no|yeah|can you|could you|would you|will you|can i get|could i get|give me|i need)\s+)*"#
    private static let tail = #"(?:\s+(?:please|again|for me|thanks|thank you|one more time|claude))*"#

    private static let repeatCore = #"repeat|repeat (?:that|it|yourself|the answer|the last (?:answer|part|one))|say (?:that|it) again|say again|come again|what did you (?:just )?say|what was that|pardon|pardon me|excuse me|sorry what|what|i didn'?t (?:catch|get|hear) (?:that|it|you)|i missed (?:that|it)|one more time|once more"#
    private static let shorterCore = #"shorter|make it shorter|(?:a )?shorter (?:version|answer)|(?:the )?short version|too long|that'?s too long|tl ?dr|briefly|(?:in )?short|summari[sz]e(?: that| it)?|keep it short|less detail|(?:give me )?the gist"#
    private static let moreCore = #"more detail|more details|in more detail|(?:with )?more details?|tell me more|explain more|explain (?:that|it) (?:more|better)|go deeper|elaborate|elaborate on (?:that|it)|expand on (?:that|it)|longer|(?:a )?longer (?:version|answer)|(?:the )?long version"#

    private static func regex(_ core: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: "^" + lead + "(?:" + core + ")" + tail + "$", options: .caseInsensitive)
    }
    private static let repeatRegex = regex(repeatCore)
    private static let shorterRegex = regex(shorterCore)
    private static let moreRegex = regex(moreCore)

    /// The command an utterance is, or nil for ordinary questions.
    static func parse(_ text: String) -> ReplyCommand? {
        let normalized = HostRouting.normalize(text.replacingOccurrences(of: "\u{2019}", with: "'"))
        guard !normalized.isEmpty else { return nil }
        let range = NSRange(normalized.startIndex..., in: normalized)
        if repeatRegex.firstMatch(in: normalized, range: range) != nil { return .repeatLast }
        if shorterRegex.firstMatch(in: normalized, range: range) != nil { return .shorter }
        if moreRegex.firstMatch(in: normalized, range: range) != nil { return .moreDetail }
        return nil
    }
}
