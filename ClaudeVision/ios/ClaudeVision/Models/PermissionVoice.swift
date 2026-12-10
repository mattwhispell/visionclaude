import Foundation

/// A tool approval Claude Code relayed through a host's channel (voice approvals).
struct PermissionRequest: Identifiable, Equatable {
    let requestId: String
    let toolName: String
    /// Claude Code's short summary of the call (never the command itself).
    let description: String
    /// The tool's arguments as display text. Untrusted: shown on screen, never read aloud in full.
    let inputPreview: String
    let receivedAt: Date

    var id: String { requestId }

    init(requestId: String, toolName: String, description: String, inputPreview: String, receivedAt: Date = Date()) {
        self.requestId = requestId
        self.toolName = toolName
        self.description = description
        self.inputPreview = inputPreview
        self.receivedAt = receivedAt
    }

    /// From the channel's `{"type":"permission", ...}` message.
    init?(json: [String: Any]) {
        guard let id = json["request_id"] as? String, !id.isEmpty else { return nil }
        self.init(
            requestId: id,
            toolName: json["tool_name"] as? String ?? "a tool",
            description: json["description"] as? String ?? "",
            inputPreview: json["input_preview"] as? String ?? ""
        )
    }
}

/// An approval waiting for an answer, and the host that asked.
struct PendingApproval: Identifiable {
    let host: HostConfig
    let request: PermissionRequest
    var id: String { "\(host.id.uuidString)-\(request.requestId)" }
}

enum PermissionVoice {
    enum Verdict: Equatable { case allow, deny }

    private static let allowWords: Set<String> = [
        "yes", "yeah", "yep", "yup", "sure", "allow", "allowed", "approve", "approved", "ok", "okay",
        "go", "proceed", "do", "confirm", "confirmed", "accept", "fine", "affirmative",
    ]
    private static let denyWords: Set<String> = [
        "no", "nope", "nah", "deny", "denied", "reject", "decline", "stop", "cancel", "dont", "don't",
        "never", "negative", "abort", "wait", "hold",
    ]

    /// The spoken answer to an approval prompt, or nil if it isn't clearly one or the other.
    /// Anything with a "no"-type word is a deny ("no, don't allow that"), so a mixed answer
    /// can never approve.
    static func verdict(for text: String) -> Verdict? {
        let words = HostRouting.normalize(text).split(separator: " ").map(String.init)
        guard !words.isEmpty, words.count <= 8 else { return nil }
        if words.contains(where: denyWords.contains) { return .deny }
        if words.contains(where: allowWords.contains) { return .allow }
        return nil
    }

    /// What to say aloud: the host, the tool and Claude's summary, then the question.
    static func spokenPrompt(_ request: PermissionRequest, hostName: String?) -> String {
        let who = hostName.map { "\($0) wants" } ?? "Claude wants"
        let tool = toolPhrase(request.toolName)
        let summary = SpokenText.clean(request.description).trimmingCharacters(in: .whitespacesAndNewlines)
        let what = summary.isEmpty ? tool : "\(tool): \(String(summary.prefix(160)))"
        return "\(who) to \(what). Allow or deny?"
    }

    static func toolPhrase(_ toolName: String) -> String {
        switch toolName {
        case "Bash", "PowerShell": return "run a command"
        case "Write": return "create a file"
        case "Edit", "MultiEdit", "NotebookEdit": return "edit a file"
        case "WebFetch": return "open a web page"
        case "WebSearch": return "search the web"
        default:
            if toolName.hasPrefix("mcp__") {
                let parts = toolName.split(separator: "_").filter { !$0.isEmpty }
                return "use \(parts.last.map(String.init) ?? "a tool")"
            }
            return "use \(toolName)"
        }
    }
}
