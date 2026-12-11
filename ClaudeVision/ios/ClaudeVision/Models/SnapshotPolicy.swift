import Foundation

/// When to send a camera snapshot with a question.
enum SnapshotMode: String, CaseIterable, Codable, Identifiable {
    /// Every question (the old behaviour).
    case always
    /// Only when the question sounds visual ("what's this", "read the label") or a camera-based
    /// mode (Mechanic, Documents, …) is active. Saves glasses battery and tokens.
    case auto
    /// Never: voice only.
    case never

    var id: String { rawValue }

    var label: String {
        switch self {
        case .always: return "Always"
        case .auto: return "Auto"
        case .never: return "Never"
        }
    }
}

enum SnapshotPolicy {
    /// Modes whose questions are about what's in front of the camera, so Auto always sends a picture.
    static let cameraModeIds: Set<String> = [
        "mechanic", "hvac", "plumber", "electrician", "qr_scanner", "inventory", "safety_inspector", "document_reader",
    ]

    /// Words that mean the camera matters, matched as whole words.
    private static let visualWords: Set<String> = [
        "look", "looks", "looking", "see", "seeing", "seen", "read", "reading", "picture", "photo", "image",
        "camera", "color", "colour", "colors", "identify", "describe", "scan", "label", "sign", "screen",
        "holding", "wearing", "recognize", "recognise", "spot", "view", "watch", "visible", "shown",
        "showing", "pictured", "front", "these", "those", "here",
    ]

    /// Phrases that mean the camera matters (on normalised text).
    private static let visualPhrases: [String] = [
        "what is this", "whats this", "what's this", "what is that", "whats that", "what's that",
        "is this", "is that", "this one", "that one", "what does it say", "what does this say",
        "how many", "which one", "what am i", "where am i", "in front of me", "over there", "right here",
        "what kind of", "what brand", "what model", "how much is", "how old is",
        // "Remember where I put this": the photo is saved with the note.
        "remember where", "remember this", "remember that", "remember i", "i left", "i put", "i parked",
        "i'm leaving", "im leaving", "i am leaving", "i'm putting", "im putting", "i am putting",
    ]

    static func looksVisual(_ question: String) -> Bool {
        let normalized = HostRouting.normalize(question)
        let words = Set(normalized.split(separator: " ").map(String.init))
        if !words.isDisjoint(with: visualWords) { return true }
        let padded = " \(normalized) "
        return visualPhrases.contains { padded.contains(" \($0) ") }
    }

    static func wantsSnapshot(question: String, modeId: String, setting: SnapshotMode) -> Bool {
        switch setting {
        case .always: return true
        case .never: return false
        case .auto: return cameraModeIds.contains(modeId) || looksVisual(question)
        }
    }
}
