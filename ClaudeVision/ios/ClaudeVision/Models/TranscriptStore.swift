import Foundation

/// Keeps the last messages of the transcript between launches, so an answer isn't lost when
/// iOS closes the app in the background. A JSON file in Application Support, phone only.
enum TranscriptStore {
    /// Messages kept (thumbnails are small, ~5–10 KB each).
    static let limit = 100

    private struct Record: Codable {
        var role: String
        var text: String
        var timestamp: Date
        var hostName: String?
        var thumbnail: Data?
        var imageURL: URL?
    }

    static func encode(_ messages: [TranscriptMessage]) -> Data? {
        let records = messages.suffix(limit).map { message in
            Record(role: roleName(message.role), text: message.text, timestamp: message.timestamp,
                   hostName: message.hostName, thumbnail: message.thumbnail, imageURL: message.imageURL)
        }
        return try? JSONEncoder().encode(records)
    }

    static func decode(_ data: Data) -> [TranscriptMessage] {
        guard let records = try? JSONDecoder().decode([Record].self, from: data) else { return [] }
        return records.suffix(limit).compactMap { record in
            guard let role = role(named: record.role) else { return nil }
            return TranscriptMessage(role: role, text: record.text, hostName: record.hostName,
                                     thumbnail: record.thumbnail, imageURL: record.imageURL,
                                     timestamp: record.timestamp)
        }
    }

    private static func roleName(_ role: TranscriptMessage.Role) -> String {
        switch role {
        case .user: return "user"
        case .assistant: return "assistant"
        case .system: return "system"
        }
    }

    private static func role(named name: String) -> TranscriptMessage.Role? {
        switch name {
        case "user": return .user
        case "assistant": return .assistant
        case "system": return .system
        default: return nil
        }
    }

    // MARK: - File

    private static var fileURL: URL? {
        guard let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("transcript.json")
    }

    static func load() -> [TranscriptMessage] {
        guard let url = fileURL, let data = try? Data(contentsOf: url) else { return [] }
        return decode(data)
    }

    static func save(_ messages: [TranscriptMessage]) {
        guard let url = fileURL else { return }
        if messages.isEmpty {
            try? FileManager.default.removeItem(at: url)
        } else if let data = encode(messages) {
            try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }
}
