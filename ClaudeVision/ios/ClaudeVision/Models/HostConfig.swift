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

    /// Full URL for a server-relative path such as "/files/tts-1.mp3", with the token
    /// (the server only serves files to the phone).
    func fileURL(_ path: String) -> URL? {
        guard let absolute = URL(string: path, relativeTo: baseURL)?.absoluteURL,
              var comps = URLComponents(url: absolute, resolvingAgainstBaseURL: false) else { return nil }
        if !token.isEmpty {
            comps.queryItems = (comps.queryItems ?? []) + [URLQueryItem(name: "token", value: token)]
        }
        return comps.url
    }

    /// A request with the channel token attached, for the token-protected endpoints.
    func authorizedRequest(_ url: URL, timeout: TimeInterval = 10) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        if !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    /// The name as spoken in notices ("Laptop is offline").
    var spokenName: String { name.isEmpty ? host : name }

    /// Reads a `claudevision://add-host?name=…&host=…&port=…&token=…` link (shown by
    /// setup-host.ps1). Nil if it isn't one or has no address.
    static func fromAddHostLink(_ url: URL) -> HostConfig? {
        guard url.scheme?.lowercased() == "claudevision", url.host?.lowercased() == "add-host",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        func value(_ key: String) -> String? {
            items.first { $0.name == key }?.value?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let address = value("host"), !address.isEmpty else { return nil }
        let port = value("port").flatMap(Int.init) ?? defaultPort
        guard (1...65535).contains(port) else { return nil }
        let name = value("name").flatMap { $0.isEmpty ? nil : $0 } ?? address
        return HostConfig(name: name, host: address, port: port, token: value("token") ?? "")
    }
}

extension Notification.Name {
    /// Posted with the add-host `URL` as object when the app opens such a link.
    static let addHostLink = Notification.Name("VisionClaude.addHostLink")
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

    /// How long activity counts for routing: older work shouldn't pull questions to a host.
    static let recentWindow: TimeInterval = 48 * 60 * 60

    /// The note without entries older than `window` (entries without a time are kept).
    func recent(now: Date = Date(), window: TimeInterval = HostContext.recentWindow) -> HostContext {
        func fresh(_ stamp: String?) -> Bool {
            guard let stamp, let date = Self.parseDate(stamp) else { return true }
            return now.timeIntervalSince(date) <= window
        }
        return HostContext(
            projects: projects?.filter { fresh($0.lastActive) },
            files: files?.filter { fresh($0.at) },
            prompts: prompts?.filter { fresh($0.at) },
            updated: updated)
    }

    /// ISO 8601 as JavaScript writes it ("2026-12-11T05:49:22.156Z"), with or without fractions.
    static func parseDate(_ text: String) -> Date? {
        let withFractions = ISO8601DateFormatter()
        withFractions.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return withFractions.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }
}
