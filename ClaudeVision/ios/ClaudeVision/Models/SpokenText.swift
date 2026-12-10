import Foundation

/// Turns a written reply into something pleasant to hear: no markdown symbols, code or URLs.
enum SpokenText {
    static func clean(_ text: String) -> String {
        var s = text
        // Code blocks are for the screen.
        s = s.replacingOccurrences(of: "```[\\s\\S]*?```", with: " (code on screen) ", options: .regularExpression)
        // Links: keep the label of [label](url), drop bare URLs.
        s = s.replacingOccurrences(of: "\\[([^\\]]+)\\]\\([^)]+\\)", with: "$1", options: .regularExpression)
        s = s.replacingOccurrences(of: "https?://\\S+", with: "a link", options: .regularExpression)
        // Inline code, bold/italic, headings, list markers, quotes, tables.
        s = s.replacingOccurrences(of: "`([^`]*)`", with: "$1", options: .regularExpression)
        s = s.replacingOccurrences(of: "(\\*\\*|__|\\*|~~)", with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: "(?m)^\\s{0,3}#{1,6}\\s*", with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: "(?m)^\\s*([-*+]|\\d+[.)])\\s+", with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: "(?m)^\\s*>\\s?", with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: "(?m)^\\s*\\|?[-:| ]{3,}\\|?\\s*$", with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: "|", with: ", ")
        // Lines become sentences; collapse whitespace.
        s = s.replacingOccurrences(of: "([^.!?:;,\\s])\\s*\\n+", with: "$1. ", options: .regularExpression)
        s = s.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: " ([.,!?])", with: "$1", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
