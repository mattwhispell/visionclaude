import Foundation

/// One computer running the VisionClaude channel (a Claude Code session), e.g. "PC" or "Laptop".
struct HostConfig: Codable, Identifiable, Equatable, Hashable {
    var id: UUID = UUID()
    var name: String
    var host: String
    var port: Int = 18790
    var token: String = ""

    static let defaultPort = 18790

    private func url(scheme: String, path: String, withToken: Bool = false) -> URL {
        var comps = URLComponents()
        comps.scheme = scheme
        comps.host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        comps.port = port
        comps.path = path
        if withToken, !token.isEmpty {
            comps.queryItems = [URLQueryItem(name: "token", value: token)]
        }
        return comps.url ?? URL(string: "http://invalid.local")!
    }

    var baseURL: URL { url(scheme: "http", path: "") }
    var wsURL: URL { url(scheme: "ws", path: "/ws", withToken: true) }
    var healthURL: URL { url(scheme: "http", path: "/health") }
    var uploadURL: URL { url(scheme: "http", path: "/upload") }
    var contextURL: URL { url(scheme: "http", path: "/context") }
    var chatURL: URL { url(scheme: "http", path: "/chat") }

    /// Full URL for a server-relative path such as "/files/tts-1.mp3".
    func fileURL(_ path: String) -> URL? {
        URL(string: path, relativeTo: baseURL)?.absoluteURL
    }

    /// A request with the channel token attached, for the token-protected endpoints.
    func authorizedRequest(_ url: URL, timeout: TimeInterval = 10) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        if !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    /// "Laptop" → "the laptop" in speech; short or capitalised names (PC, Mac, Beast) stay as they are.
    var spokenName: String { name.isEmpty ? host : name }
}

/// What a host's Claude Code sessions have been working on lately (served at GET /context,
/// written by the activity hook in `ClaudeVision/channel/hooks/`).
struct HostContext: Codable, Equatable {
    struct Project: Codable, Equatable {
        var path: String
        var lastActive: String?
    }
    struct Prompt: Codable, Equatable {
        var text: String
        var cwd: String?
        var at: String?
    }
    struct EditedFile: Codable, Equatable {
        var path: String
        var at: String?
    }

    var projects: [Project]?
    var files: [EditedFile]?
    var prompts: [Prompt]?
    var updated: String?

    static let empty = HostContext()
}
