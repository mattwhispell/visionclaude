import Foundation
import AVFoundation

/// Bridges the iOS app to one host (a computer running the VisionClaude channel):
/// - Channel mode (WebSocket → Claude Code session, uses ALL your MCP tools + skills)
/// - Gateway mode (REST → standalone gateway server, uses Claude API)
///
/// Channel mode is the default and preferred mode. `HostManager` keeps one bridge per host.
class ClaudeBridge: NSObject, ObservableObject, URLSessionWebSocketDelegate {
    @Published var isConnected: Bool = false
    @Published var mode: ConnectionMode = .channel

    enum ConnectionMode: String {
        case channel  // WebSocket → Claude Code session
        case gateway  // REST → gateway server (fallback)
    }

    // Callbacks
    var onReply: ((ChannelReply) -> Void)?
    /// A tool approval relayed from Claude Code (only if the host has voice approvals on).
    var onPermission: ((PermissionRequest) -> Void)?
    var onStatus: ((String) -> Void)?
    var onThinking: ((String) -> Void)?
    var onDisconnect: (() -> Void)?
    /// A question couldn't be delivered, even after reconnecting once.
    var onSendFailed: (() -> Void)?
    /// Claude corrected an earlier reply (shown, not read out again).
    var onEdit: ((String) -> Void)?

    private var webSocket: URLSessionWebSocketTask?
    private var urlSession: URLSession?
    private(set) var host: HostConfig
    private var conversationId: String?
    private var reconnectAttempts = 0
    private let maxReconnectAttempts = 5
    private var isManualDisconnect = true
    private var reconnectPending = false
    private var pingTimer: Timer?
    /// A message whose send failed, resent once the socket reconnects (if that's quick).
    private var pendingResend: (payload: String, failedAt: Date)?
    private let resendWindow: TimeInterval = 12

    init(host: HostConfig) {
        self.host = host
        super.init()
    }

    /// Takes new settings for this host. Returns true if the address or token changed,
    /// in which case an open socket should be reopened.
    @discardableResult
    func updateHost(_ host: HostConfig) -> Bool {
        let changed = host.host != self.host.host || host.port != self.host.port || host.token != self.host.token
        self.host = host
        return changed
    }

    /// True between `connectWebSocket()` and `disconnect()`.
    var wantsConnection: Bool { !isManualDisconnect }

    /// Reconnects a socket that gave up (or never got through), e.g. after the network changed.
    func reconnectIfNeeded(force: Bool = false) {
        guard !isManualDisconnect else { return }
        if force || !isConnected {
            reconnectAttempts = 0
            openSocket()
        }
    }

    // MARK: - Channel Mode (WebSocket)

    func connectWebSocket() {
        isManualDisconnect = false
        reconnectAttempts = 0
        openSocket()
    }

    /// Opens a fresh socket, closing the previous one first. Every live socket gets its own
    /// copy of each reply from the server, so a leftover socket means duplicate replies.
    private func openSocket() {
        reconnectPending = false
        closeSocket()

        print("[Bridge] Connecting WebSocket to \(host.name) at \(host.host):\(host.port)")

        let session = URLSession(configuration: .default, delegate: self, delegateQueue: .main)
        self.urlSession = session
        let task = session.webSocketTask(with: host.authorizedRequest(host.wsURL))
        self.webSocket = task
        task.resume()
        receiveMessage(on: task)
    }

    private func closeSocket() {
        webSocket?.cancel(with: .goingAway, reason: nil)
        webSocket = nil
        urlSession?.finishTasksAndInvalidate()
        urlSession = nil
    }

    func disconnect() {
        isManualDisconnect = true
        reconnectPending = false
        pendingResend = nil
        pingTimer?.invalidate()
        pingTimer = nil
        closeSocket()
        isConnected = false
        onDisconnect?()
    }

    private func receiveMessage(on task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self else { return }
            // Ignore anything from a socket that has since been replaced.
            guard task === self.webSocket else { return }
            switch result {
            case .success(let message):
                switch message {
                case .string(let text):
                    self.handleWebSocketMessage(text)
                case .data(let data):
                    if let text = String(data: data, encoding: .utf8) {
                        self.handleWebSocketMessage(text)
                    }
                @unknown default:
                    break
                }
                self.receiveMessage(on: task) // Keep listening on this socket
            case .failure(let error):
                print("[Bridge] \(self.host.name) receive error: \(error.localizedDescription)")
                DispatchQueue.main.async {
                    self.setDisconnected()
                    self.attemptReconnect()
                }
            }
        }
    }

    private func setDisconnected() {
        guard isConnected else { return }
        isConnected = false
        onDisconnect?()
    }

    private func handleWebSocketMessage(_ text: String) {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else { return }

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            switch type {
            case "status":
                let status = json["status"] as? String ?? ""
                print("[Bridge] \(self.host.name) status: \(status)")
                if status == "connected" {
                    self.isConnected = true
                    self.reconnectAttempts = 0
                    self.startPingTimer()
                    if let pending = self.pendingResend {
                        self.pendingResend = nil
                        if Date().timeIntervalSince(pending.failedAt) < self.resendWindow {
                            print("[Bridge] \(self.host.name): resending the message that failed")
                            self.deliver(pending.payload, retry: false)
                        }
                    }
                }
                self.onStatus?(status)

            case "reply":
                let replyText = json["text"] as? String ?? ""
                let speak = (json["speak"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                let fullAudioUrl = (json["audio_url"] as? String).flatMap { self.host.fileURL($0) }
                let imageUrl = (json["image_url"] as? String).flatMap { self.host.fileURL($0) }
                let late = (json["late_seconds"] as? NSNumber)?.intValue
                print("[Bridge] \(self.host.name) reply\(late.map { " (\($0)s late)" } ?? ""): \(replyText.prefix(80))...")
                self.onReply?(ChannelReply(text: replyText, speak: speak, audioURL: fullAudioUrl, imageURL: imageUrl,
                                           lateSeconds: late))

            case "edit":
                let editText = json["text"] as? String ?? ""
                if !editText.isEmpty { self.onEdit?(editText) }

            case "thinking":
                let thinkText = json["text"] as? String ?? ""
                self.onThinking?(thinkText)

            case "permission":
                if let request = PermissionRequest(json: json) {
                    print("[Bridge] \(self.host.name) approval needed: \(request.toolName) (\(request.requestId))")
                    self.onPermission?(request)
                }

            default:
                break
            }
        }
    }

    // MARK: - Send Messages

    /// Send text + optional image via WebSocket (channel mode)
    func sendMessage(text: String, image: Data? = nil, source: String = "iphone") {
        guard mode == .channel else {
            // Fallback to REST
            Task { try? await chatREST(text: text, images: image.map { [$0] } ?? []) }
            return
        }

        var payload: [String: Any] = [
            "id": "ios-\(Date().timeIntervalSince1970)",
            "text": text,
            "source": source,
        ]

        if let imageData = image {
            payload["image"] = imageData.base64EncodedString()
        }

        guard let jsonData = try? JSONSerialization.data(withJSONObject: payload),
              let jsonString = String(data: jsonData, encoding: .utf8) else { return }

        deliver(jsonString, retry: true)
        print("[Bridge] Sent to \(host.name): \"\(text.prefix(60))\" source=\(source) image=\(image != nil)")
    }

    /// Sends one message. If the socket turns out to be dead, reconnects and sends it again
    /// (once); if that doesn't work within `resendWindow`, reports `onSendFailed` instead of
    /// leaving the question lost while the phone waits for an answer.
    private func deliver(_ payload: String, retry: Bool) {
        guard let socket = webSocket else {
            DispatchQueue.main.async { [weak self] in self?.sendFailed(payload, retry: retry) }
            return
        }
        socket.send(.string(payload)) { [weak self] error in
            guard let error else { return }
            print("[Bridge] WebSocket send error: \(error.localizedDescription)")
            DispatchQueue.main.async { self?.sendFailed(payload, retry: retry) }
        }
    }

    private func sendFailed(_ payload: String, retry: Bool) {
        guard retry, !isManualDisconnect else {
            onSendFailed?()
            return
        }
        let failedAt = Date()
        pendingResend = (payload, failedAt)
        setDisconnected()
        reconnectIfNeeded(force: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + resendWindow) { [weak self] in
            guard let self, let pending = self.pendingResend, pending.failedAt == failedAt else { return }
            self.pendingResend = nil
            print("[Bridge] \(self.host.name): message not delivered")
            self.onSendFailed?()
        }
    }

    /// One debug log line; the server appends it to phone.log.
    func sendLog(_ line: String) {
        guard let data = try? JSONSerialization.data(withJSONObject: ["type": "log", "text": line]),
              let json = String(data: data, encoding: .utf8) else { return }
        webSocket?.send(.string(json)) { _ in }
    }

    /// Answers a relayed tool approval.
    func sendPermissionVerdict(requestId: String, allow: Bool) {
        let payload: [String: Any] = [
            "type": "permission_verdict",
            "request_id": requestId,
            "behavior": allow ? "allow" : "deny",
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else { return }
        deliver(json, retry: true)
        print("[Bridge] \(host.name): \(allow ? "allowed" : "denied") \(requestId)")
    }

    /// Upload image via HTTP multipart (for large images, avoids base64 bloat over WS)
    func uploadImage(text: String, image: Data, source: String = "iphone") async throws {
        var request = host.authorizedRequest(host.uploadURL, timeout: 30)
        request.httpMethod = "POST"

        let boundary = "VisionClaude-\(UUID().uuidString)"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        var body = Data()
        let fields: [(String, String)] = [
            ("id", "ios-\(Date().timeIntervalSince1970)"),
            ("text", text),
            ("source", source),
        ]
        for (key, value) in fields {
            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"\(key)\"\r\n\r\n".data(using: .utf8)!)
            body.append("\(value)\r\n".data(using: .utf8)!)
        }
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"image\"; filename=\"frame.jpg\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: image/jpeg\r\n\r\n".data(using: .utf8)!)
        body.append(image)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

        request.httpBody = body

        let (_, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 204 else {
            throw ClaudeBridgeError.serverError(statusCode: (response as? HTTPURLResponse)?.statusCode ?? 0, message: "Upload failed")
        }
        print("[Bridge] Uploaded \(source) image to \(host.name) (\(image.count / 1024)KB)")
    }

    // MARK: - Gateway Mode (REST fallback)

    func chatREST(text: String, images: [Data] = []) async throws -> ChatResponse {
        let base64Images = images.map { $0.base64EncodedString() }
        let request = ChatRequest(text: text, images: base64Images, conversation_id: conversationId)

        var urlRequest = URLRequest(url: host.chatURL)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.timeoutInterval = 60
        urlRequest.httpBody = try JSONEncoder().encode(request)

        let (data, response) = try await URLSession.shared.data(for: urlRequest)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let body = String(data: data, encoding: .utf8) ?? "Unknown error"
            throw ClaudeBridgeError.serverError(statusCode: (response as? HTTPURLResponse)?.statusCode ?? 0, message: body)
        }

        let chatResponse = try JSONDecoder().decode(ChatResponse.self, from: data)
        conversationId = chatResponse.conversation_id
        return chatResponse
    }

    func checkHealth() async throws -> HealthResponse {
        try await Self.checkHealth(of: host)
    }

    /// GET /health with a short timeout (no token needed).
    static func checkHealth(of host: HostConfig, timeout: TimeInterval = 4) async throws -> HealthResponse {
        let request = URLRequest(url: host.healthURL, timeoutInterval: timeout)
        let (data, _) = try await URLSession.shared.data(for: request)
        return try JSONDecoder().decode(HealthResponse.self, from: data)
    }

    /// GET /context: what this host's Claude sessions have been working on (nil if unavailable).
    func fetchContext() async -> HostContext? {
        let request = host.authorizedRequest(host.contextURL, timeout: 4)
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(HostContext.self, from: data)
    }

    // MARK: - Reconnection

    private func attemptReconnect() {
        // A dropped socket reports both a receive failure and a close; reconnect only once.
        guard !reconnectPending else { return }
        guard !isManualDisconnect, reconnectAttempts < maxReconnectAttempts else {
            print("[Bridge] \(host.name): giving up reconnection after \(reconnectAttempts) attempts")
            return
        }
        reconnectPending = true
        reconnectAttempts += 1
        let delay = min(Double(reconnectAttempts) * 2.0, 10.0)
        print("[Bridge] \(host.name): reconnecting in \(delay)s (attempt \(reconnectAttempts))")
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.reconnectPending, !self.isManualDisconnect else { return }
            self.openSocket()
        }
    }

    private func startPingTimer() {
        pingTimer?.invalidate()
        pingTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            // Only ping open sockets: reconnecting a dropped one is attemptReconnect's job
            // (with backoff) and HostManager's retry timer's.
            guard let self, self.isConnected else { return }
            self.checkAlive()
        }
    }

    /// Pings the host; a failed ping reconnects. A socket that's not connected is reopened.
    /// Called every 30 s, and when the app comes back to the foreground.
    func checkAlive() {
        guard !isManualDisconnect else { return }
        guard isConnected, let task = webSocket else {
            reconnectIfNeeded()
            return
        }
        task.sendPing { [weak self] error in
            guard let error else { return }
            print("[Bridge] Ping failed: \(error.localizedDescription)")
            // A dead socket can look open for minutes: reconnect now instead of waiting
            // for a question to vanish into it.
            DispatchQueue.main.async {
                guard let self, task === self.webSocket, !self.isManualDisconnect else { return }
                self.setDisconnected()
                self.reconnectIfNeeded(force: true)
            }
        }
    }

    // MARK: - URLSessionWebSocketDelegate

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol proto: String?) {
        print("[Bridge] \(host.name) WebSocket opened")
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        print("[Bridge] \(host.name) WebSocket closed: \(closeCode)")
        DispatchQueue.main.async { [weak self] in
            guard let self, webSocketTask === self.webSocket else { return }
            self.setDisconnected()
            self.attemptReconnect()
        }
    }

    func resetConversation() {
        conversationId = nil
    }
}

/// One reply from Claude through the channel.
struct ChannelReply {
    /// Full answer, shown in the transcript.
    var text: String
    /// Short spoken version, when Claude gave one (read aloud instead of `text`).
    var speak: String?
    /// Server-made TTS audio (ElevenLabs on the host), already of the spoken version.
    var audioURL: URL?
    /// A picture Claude attached (e.g. the photo of where something was put).
    var imageURL: URL?
    /// Set when the server held the reply because the phone wasn't connected.
    var lateSeconds: Int?

    var spokenText: String { speak ?? text }
}

enum ClaudeBridgeError: LocalizedError {
    case invalidResponse
    case serverError(statusCode: Int, message: String)

    var errorDescription: String? {
        switch self {
        case .invalidResponse:
            return "Invalid response from server"
        case .serverError(let code, let message):
            return "Server error (\(code)): \(message)"
        }
    }
}
