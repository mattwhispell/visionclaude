import Foundation

struct ClaudeConfig: Codable {
    var gatewayHost: String = "MR-DULA-SOLUTIONS.local"
    var gatewayPort: Int = 18790
    var videoFrameInterval: TimeInterval = 1.0
    var videoJPEGQuality: Double = 0.85
    var speechPauseThreshold: TimeInterval = 1.5
    var elevenLabsAPIKey: String = ""
    var elevenLabsVoiceId: String = "21m00Tcm4TlvDq8ikWAM" // Rachel (default)
    var channelToken: String = ""
    // Optional so configs saved before this setting existed still decode (a missing key
    // would otherwise reset every setting to its default).
    var wakeWordSetting: Bool?
    /// Apple voice for spoken replies (identifier); nil = best downloaded English voice.
    var appleVoiceId: String?
    var glassesSpeechSetting: Bool?
    var hostList: [HostConfig]?
    var defaultHostIdSetting: UUID?
    var snapshotModeSetting: SnapshotMode?
    var followUpWindowSetting: Double?
    var soundCuesSetting: Bool?
    var keepScreenOnWithGlassesSetting: Bool?
    var speechRateSetting: Double?

    /// When to attach a camera snapshot. Auto by default: only for questions that sound visual.
    var snapshotMode: SnapshotMode {
        get { snapshotModeSetting ?? .auto }
        set { snapshotModeSetting = newValue }
    }

    /// Seconds after a reply (or a double-tap) during which you can talk without "Hey Claude".
    var followUpWindow: Double {
        get { followUpWindowSetting ?? 10 }
        set { followUpWindowSetting = newValue }
    }

    /// Keep the screen from locking while the glasses are the source (the old behaviour, on by
    /// default). Off saves phone battery if everything keeps working with the phone locked.
    /// The screen always stays on for the iPhone camera.
    var keepScreenOnWithGlasses: Bool {
        get { keepScreenOnWithGlassesSetting ?? true }
        set { keepScreenOnWithGlassesSetting = newValue }
    }

    /// Speed of the phone voice (Apple TTS), as a multiple of normal. "Talk faster" / "slow down".
    var speechRate: Double {
        get { speechRateSetting ?? SpeechRate.normal }
        set { speechRateSetting = newValue }
    }

    /// Short sounds for listening, sent, reply and error.
    var soundCuesEnabled: Bool {
        get { soundCuesSetting ?? true }
        set { soundCuesSetting = newValue }
    }

    // MARK: - Hosts

    /// Stable id for the host made from the pre-hosts settings, so it keeps its identity
    /// (default star, transcript labels) across launches before the list is first saved.
    static let legacyHostId = UUID(uuidString: "00000000-0000-0000-0000-00000000C1A0")!

    /// Every computer running the channel. Configs from before hosts existed get one host,
    /// "PC", built from the old host/port/token fields.
    var hosts: [HostConfig] {
        get {
            hostList ?? [HostConfig(id: Self.legacyHostId, name: "PC", host: gatewayHost,
                                    port: gatewayPort, token: channelToken)]
        }
        set {
            hostList = newValue
            if !newValue.contains(where: { $0.id == defaultHostIdSetting }) {
                defaultHostIdSetting = newValue.first?.id
            }
            mirrorDefaultHost()
        }
    }

    /// The host to use when nothing else decides. Always one of `hosts` (or nil if there are none).
    var defaultHostId: UUID? {
        get {
            let list = hosts
            if let id = defaultHostIdSetting, list.contains(where: { $0.id == id }) { return id }
            return list.first?.id
        }
        set {
            defaultHostIdSetting = newValue
            mirrorDefaultHost()
        }
    }

    var defaultHost: HostConfig? {
        let id = defaultHostId
        return hosts.first { $0.id == id }
    }

    func host(id: UUID?) -> HostConfig? {
        guard let id else { return nil }
        return hosts.first { $0.id == id }
    }

    /// Keeps the old single-host fields equal to the default host, so an older build
    /// installed over this one still finds a working server.
    private mutating func mirrorDefaultHost() {
        guard let host = defaultHost else { return }
        gatewayHost = host.host
        gatewayPort = host.port
        channelToken = host.token
    }

    /// Hands-free "Hey Claude" mode: the mic button keeps listening for the wake word.
    /// Off by default: a double-tap on the glasses (push-to-talk) uses far less battery.
    var wakeWordEnabled: Bool {
        get { wakeWordSetting ?? false }
        set { wakeWordSetting = newValue }
    }

    /// Recognize speech on the glasses (beta) instead of streaming their mic to the phone.
    var glassesSpeechEnabled: Bool {
        get { glassesSpeechSetting ?? true }
        set { glassesSpeechSetting = newValue }
    }

    // MARK: - Persistence

    private static let storageKey = "ClaudeConfig"

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }

    static func load() -> ClaudeConfig {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let config = try? JSONDecoder().decode(ClaudeConfig.self, from: data) else {
            return ClaudeConfig()
        }
        return config
    }
}
