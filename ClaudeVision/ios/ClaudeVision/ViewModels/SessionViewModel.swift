import Foundation
import Combine
import UIKit
import AudioToolbox

enum SessionState: String {
    case disconnected = "Disconnected"
    case idle = "Ready"
    case listening = "Listening"
    case thinking = "Thinking"
    case speaking = "Speaking"
}

@MainActor
class SessionViewModel: ObservableObject {
    @Published var state: SessionState = .disconnected
    @Published var transcript: [TranscriptMessage] = []
    @Published var currentTranscription: String = ""
    @Published var isConnected: Bool = false
    @Published var errorMessage: String?
    @Published var isProcessing: Bool = false
    @Published var connectionMode: ClaudeBridge.ConnectionMode = .channel

    @Published var config: ClaudeConfig {
        didSet {
            bridge.updateConfig(config)
            speechManager.configureElevenLabs(
                apiKey: config.elevenLabsAPIKey,
                voiceId: config.elevenLabsVoiceId
            )
            speechManager.setVoice(config.elevenLabsVoiceId)
            speechManager.setPauseThreshold(config.speechPauseThreshold)
            rayBanManager.wantsGlassesSpeech = config.glassesSpeechEnabled
            if !config.wakeWordEnabled { handsFree = false }
            config.save()
        }
    }

    // Frame sources
    @Published var activeFrameSource: FrameSourceType = .iPhone {
        didSet { switchFrameSource() }
    }
    @Published var frameSourceStatus: FrameSourceStatus = .disconnected
    @Published var rayBanFrame: UIImage?

    // Mode system
    @Published var modeManager = ModeManager()

    // QR/Barcode toast
    @Published var codeToastMessage: String?
    @Published var codeToastDetectedCode: DetectedCode?

    let bridge: ClaudeBridge
    let speechManager = SpeechManager()
    let cameraManager = CameraManager()
    let rayBanManager = RayBanManager()
    private var cancellables = Set<AnyCancellable>()

    init(config: ClaudeConfig = ClaudeConfig.load()) {
        self.config = config
        self.bridge = ClaudeBridge(config: config)
        setupBindings()
        setupBridgeCallbacks()
        setupCodeDetection()
        setupGlassesTriggers()
        rayBanManager.wantsGlassesSpeech = config.glassesSpeechEnabled
        rayBanManager.startMonitoringRegistration()
        startListenerWatchdog()
        speechManager.configureElevenLabs(
            apiKey: config.elevenLabsAPIKey,
            voiceId: config.elevenLabsVoiceId
        )

        // Forward Ray-Ban frames for SwiftUI reactivity
        rayBanManager.$latestImage
            .receive(on: RunLoop.main)
            .assign(to: &$rayBanFrame)

        // Forward Ray-Ban connection status
        rayBanManager.$connectionStatus
            .receive(on: RunLoop.main)
            .sink { [weak self] status in
                guard let self, self.activeFrameSource == .rayBan else { return }
                self.frameSourceStatus = status
            }
            .store(in: &cancellables)

        // Forward bridge connection state
        bridge.$isConnected
            .receive(on: RunLoop.main)
            .assign(to: &$isConnected)

        bridge.$mode
            .receive(on: RunLoop.main)
            .assign(to: &$connectionMode)
    }

    // MARK: - Bridge Callbacks

    private func setupBridgeCallbacks() {
        // When Claude replies via the channel
        bridge.onReply = { [weak self] text, audioUrl in
            Task { @MainActor [weak self] in
                guard let self else { return }

                self.transcript.append(TranscriptMessage(role: .assistant, text: text))
                self.isProcessing = false

                if let audioUrl, let url = URL(string: audioUrl) {
                    // Play TTS audio from channel server
                    self.state = .speaking
                    self.speechManager.playRemoteAudio(url: url) { [weak self] in
                        Task { @MainActor in self?.replyFinished() }
                    }
                } else {
                    // Fallback to local TTS
                    self.state = .speaking
                    // With glasses speech recognition the phone mic isn't needed, so play
                    // through high-quality Bluetooth audio instead of the headset (HFP) link.
                    self.speechManager.preferHighQualityOutput = self.usesGlassesSpeech
                    self.speechManager.speak(text)
                    self.observeSpeechCompletion()
                }
            }
        }

        bridge.onStatus = { [weak self] status in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if status == "connected" {
                    self.state = .idle
                    self.errorMessage = nil
                    // Phone speech recognition configures the mic itself when it starts;
                    // opening the glasses' headset mic link early only costs battery.
                    self.startActiveFrameSource()
                }
            }
        }

        bridge.onDisconnect = { [weak self] in
            Task { @MainActor in
                self?.state = .disconnected
            }
        }
    }

    // MARK: - QR/Barcode Detection

    private func setupCodeDetection() {
        cameraManager.$lastDetectedCode
            .compactMap { $0 }
            .receive(on: RunLoop.main)
            .sink { [weak self] code in
                guard let self else { return }
                self.handleDetectedCode(code)
            }
            .store(in: &cancellables)
    }

    private func handleDetectedCode(_ code: DetectedCode) {
        if modeManager.activeMode.id == "qr_scanner" {
            // In QR Scanner mode: automatically send to Claude
            let message = "I scanned a \(code.type) code: \(code.value). What is this?"
            Task { await self.sendText(message) }
        } else {
            // In other modes: show a toast notification
            codeToastDetectedCode = code
            codeToastMessage = "\(code.type): \(code.value)"
            // Auto-dismiss toast after 5 seconds
            DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
                if self?.codeToastDetectedCode?.timestamp == code.timestamp {
                    self?.codeToastMessage = nil
                    self?.codeToastDetectedCode = nil
                }
            }
        }
    }

    func sendCodeToChat(_ code: DetectedCode) {
        codeToastMessage = nil
        codeToastDetectedCode = nil
        let message = "I scanned a \(code.type) code: \(code.value). What is this?"
        Task { await self.sendText(message) }
    }

    func copyCodeToClipboard(_ code: DetectedCode) {
        UIPasteboard.general.string = code.value
        codeToastMessage = "Copied!"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.codeToastMessage = nil
            self?.codeToastDetectedCode = nil
        }
    }

    // MARK: - Connection

    func connect() async {
        errorMessage = nil

        // Try channel mode first (WebSocket -> Claude Code session)
        bridge.mode = .channel
        bridge.connectWebSocket()

        // Also check health endpoint for status
        do {
            let health = try await bridge.checkHealth()
            if health.status == "ok" {
                print("[Session] Channel server health OK")
            }
        } catch {
            print("[Session] Health check failed (channel may still connect via WS): \(error.localizedDescription)")
        }
    }

    func disconnect() {
        handsFree = false
        followUpUntil = .distantPast
        stopListening()
        speechManager.stopSpeaking()
        cameraManager.stop()
        rayBanManager.stop()
        bridge.disconnect()
        frameSourceStatus = .disconnected
        state = .disconnected
    }

    func connectGlasses() async {
        await rayBanManager.register()
    }

    // MARK: - Frame Source

    private func switchFrameSource() {
        cameraManager.stop()
        rayBanManager.stop()

        if activeFrameSource == .rayBan && !config.glassesSpeechEnabled {
            // Phone speech recognition: route the mic to the glasses. Retry after the
            // toolkit has had time to set up, since it may reset the audio route.
            try? AudioSessionManager.shared.configureForVoiceChat()
            for delay in [0.5, 1.5, 3.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    AudioSessionManager.shared.routeToBluetoothMicIfAvailable()
                }
            }
        }
        startActiveFrameSource()
    }

    private func startActiveFrameSource() {
        do {
            switch activeFrameSource {
            case .iPhone:
                cameraManager.configure(frameInterval: config.videoFrameInterval, jpegQuality: config.videoJPEGQuality)
                try cameraManager.start()
                frameSourceStatus = .connected
            case .rayBan:
                rayBanManager.configure(frameInterval: config.videoFrameInterval, jpegQuality: config.videoJPEGQuality)
                try rayBanManager.start()
            }
            errorMessage = nil
        } catch {
            frameSourceStatus = .error(error.localizedDescription)
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Interrupt

    func interruptSpeaking() {
        speechManager.stopSpeaking()
        openFollowUpWindow()
        print("[Session] Speaking interrupted by user — resuming listening")
        // Brief delay for audio session to settle after stopping playback
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.startListening()
        }
    }

    // MARK: - Voice
    //
    // Battery: nothing listens unless it has to. Listening is wanted only while
    //  - hands-free mode is on ("Hey Claude" enabled and the mic button turned on), or
    //  - a window is open: after a touchpad double-tap, "Hey Meta, start <app>", the mic
    //    button in push-to-talk mode, a bare "Hey Claude", or right after a reply, or
    //  - an utterance is in progress.
    // A watchdog starts listening when it's wanted and not working, and stops it when it isn't.
    // Speech recognition runs on the glasses when possible (no phone mic, no HFP link),
    // otherwise on the phone.

    private enum ListeningEngine { case phone, glasses }
    private var listeningVia: ListeningEngine?
    private var glassesUtteranceStartedAt: Date?

    @Published private(set) var handsFree = false
    private var listenerWatchdog: Timer?
    private var audioInterrupted = false

    /// Speech recognition on the glasses (beta), when enabled and the glasses accepted it.
    var usesGlassesSpeech: Bool {
        activeFrameSource == .rayBan && config.glassesSpeechEnabled && rayBanManager.canTranscribe
    }

    private var isListeningNow: Bool { listeningVia != nil }

    private var utteranceStartedAt: Date? {
        switch listeningVia {
        case .glasses: return glassesUtteranceStartedAt
        case .phone: return speechManager.utteranceStartedAt
        case nil: return nil
        }
    }

    private var listeningWanted: Bool {
        guard isConnected, !audioInterrupted else { return false }
        if activeFrameSource == .rayBan && !rayBanManager.isWorn { return false }
        return (handsFree && config.wakeWordEnabled)
            || Date() < followUpUntil
            || (isListeningNow && utteranceStartedAt != nil)
    }

    /// The mic button. With "Hey Claude" enabled it turns hands-free mode on and off;
    /// otherwise it's push-to-talk, like a double-tap on the glasses.
    func toggleListening() {
        if config.wakeWordEnabled {
            if handsFree || isListeningNow {
                handsFree = false
                endListening()
            } else {
                audioInterrupted = false // an interruption that ended without .shouldResume never clears it
                handsFree = true
                startListening()
            }
        } else if isListeningNow {
            endListening()
        } else {
            audioInterrupted = false
            pushToTalk()
        }
    }

    /// A question is coming: touchpad double-tap, "Hey Meta, start <app>", or the mic button.
    /// No wake word needed; the camera starts now so the snapshot is ready when they finish.
    func pushToTalk() {
        guard isConnected, state != .thinking else { return }
        if speechManager.isSpeaking { speechManager.stopSpeaking() }
        openFollowUpWindow()
        if activeFrameSource == .rayBan { rayBanManager.warmUpCamera() }
        AudioServicesPlaySystemSound(1113) // "begin listening" tick, played on the glasses
        startListening()
    }

    private func endListening() {
        followUpUntil = .distantPast
        stopListening()
        rayBanManager.coolDownCamera()
        state = isConnected ? .idle : .disconnected
    }

    private func setupGlassesTriggers() {
        rayBanManager.onDoubleTap = { [weak self] in self?.pushToTalk() }
        rayBanManager.onVoiceInvocation = { [weak self] in self?.pushToTalk() }
        rayBanManager.onTranscription = { [weak self] text, isFinal in
            self?.handleGlassesTranscription(text, isFinal: isFinal)
        }
    }

    private func startListenerWatchdog() {
        listenerWatchdog?.invalidate()
        listenerWatchdog = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkListener() }
        }
    }

    /// Starts listening when it's wanted but not working; stops it when it's no longer wanted.
    private func checkListener() {
        rayBanManager.checkTranscriptionHealth()
        guard !isProcessing, state != .speaking, state != .thinking, !speechManager.isSpeaking else { return }

        guard listeningWanted else {
            if isListeningNow && utteranceStartedAt == nil {
                print("[Session] Nothing to listen for — mic off")
                endListening()
            }
            return
        }

        // Switch engines if glasses speech became available or unavailable.
        let engine: ListeningEngine = usesGlassesSpeech ? .glasses : .phone
        if isListeningNow && listeningVia != engine {
            startListening()
            return
        }

        switch engine {
        case .phone:
            if !speechManager.isHearingAudio {
                print("[Session] Phone mic not hearing audio — restarting")
                startListening()
            }
        case .glasses:
            let since = rayBanManager.transcribingSince
            // Known issue: glasses recognition silently stops reporting after ~1 minute.
            let stale = since.map { Date().timeIntervalSince($0) > 50 } ?? false
            if !isListeningNow || (stale && glassesUtteranceStartedAt == nil) {
                startListening()
            }
        }
    }

    func startListening(isRetry: Bool = false) {
        if speechManager.isSpeaking {
            speechManager.stopSpeaking()
        }
        stopListening()
        currentTranscription = ""

        if usesGlassesSpeech {
            glassesUtteranceStartedAt = nil
            rayBanManager.startTranscribing()
            listeningVia = .glasses
            state = .listening
            errorMessage = nil
            return
        }

        do {
            try speechManager.startListening()
            listeningVia = .phone
            state = .listening
            errorMessage = nil
        } catch {
            // The audio engine can fail while the Bluetooth route (glasses) is still switching
            // after playback; one retry shortly after usually succeeds.
            guard isRetry else {
                print("[Session] Mic start failed, retrying: \(error)")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    self?.startListening(isRetry: true)
                }
                return
            }
            errorMessage = "Mic: \(error.localizedDescription)"
        }
    }

    private func stopListening() {
        speechManager.stopListening()
        rayBanManager.stopTranscribing()
        listeningVia = nil
    }

    private func handleGlassesTranscription(_ text: String, isFinal: Bool) {
        guard listeningVia == .glasses else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if glassesUtteranceStartedAt == nil { glassesUtteranceStartedAt = Date() }
        currentTranscription = trimmed
        warmCameraIfAddressed(trimmed)
        if isFinal { utteranceEnded(trimmed) }
    }

    /// Start the camera as soon as speech looks like it's for Claude.
    private func warmCameraIfAddressed(_ partial: String) {
        guard activeFrameSource == .rayBan, !partial.isEmpty else { return }
        let started = utteranceStartedAt ?? Date()
        if !config.wakeWordEnabled || started < followUpUntil || matchesWakeWord(partial) {
            rayBanManager.warmUpCamera()
        }
    }

    private func utteranceEnded(_ text: String) {
        let startedAt = utteranceStartedAt ?? Date()
        stopListening()
        guard let command = commandAfterWakeWord(text, startedAt: startedAt) else {
            print("[Session] No wake word, ignoring: \"\(text.prefix(60))\"")
            if Date() >= followUpUntil { rayBanManager.coolDownCamera() }
            if listeningWanted { startListening() } else { endListening() }
            return
        }
        Task { await handleUserSpeech(command) }
    }

    private func setupBindings() {
        speechManager.$transcribedText
            .receive(on: RunLoop.main)
            .sink { [weak self] text in
                guard let self, self.listeningVia == .phone else { return }
                self.currentTranscription = text
                self.warmCameraIfAddressed(text)
            }
            .store(in: &cancellables)

        speechManager.onSpeechPause = { [weak self] text in
            Task { @MainActor in self?.utteranceEnded(text) }
        }

        speechManager.setPauseThreshold(config.speechPauseThreshold)

        NotificationCenter.default.publisher(for: .audioInterruptionBegan)
            .sink { [weak self] _ in
                self?.audioInterrupted = true
                self?.stopListening()
                self?.speechManager.stopSpeaking()
                self?.state = .idle
            }
            .store(in: &cancellables)

        // The watchdog resumes listening once the interruption (e.g. a phone call) is over.
        NotificationCenter.default.publisher(for: .audioInterruptionEnded)
            .sink { [weak self] _ in self?.audioInterrupted = false }
            .store(in: &cancellables)
    }

    // MARK: - Wake Word

    /// "Hey Claude", plus spellings speech recognition often produces for "Claude".
    private let wakeWord = try! NSRegularExpression(
        pattern: #"\b(hey|hi|ok|okay)[\s,]+(claude|cloud|clod|claud|clawed)\b[\s,.!?]*"#,
        options: .caseInsensitive
    )
    /// Speech that *starts* before this time is sent without the wake word: after a
    /// double-tap, right after Claude finishes answering, or after a bare "Hey Claude".
    private var followUpUntil: Date = .distantPast
    private let followUpWindow: TimeInterval = 10

    private func openFollowUpWindow() {
        followUpUntil = Date().addingTimeInterval(followUpWindow)
    }

    private func matchesWakeWord(_ text: String) -> Bool {
        wakeWord.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// What to send to Claude, or nil if the speech wasn't addressed to it.
    private func commandAfterWakeWord(_ text: String, startedAt: Date) -> String? {
        if let match = wakeWord.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let end = Range(match.range, in: text)?.upperBound {
            let command = text[end...].trimmingCharacters(in: .whitespacesAndNewlines)
            if command.isEmpty {
                openFollowUpWindow() // bare "Hey Claude": the next sentence is the question
                return nil
            }
            return command
        }

        // No wake word: accept it only if they started talking inside an open window.
        // (With "Hey Claude" disabled, listening only ever happens inside a window.)
        if !config.wakeWordEnabled { return text }
        return startedAt < followUpUntil ? text : nil
    }

    // MARK: - Send Message

    func sendText(_ text: String) async {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        await handleUserSpeech(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func handleUserSpeech(_ text: String) async {
        guard !isProcessing else { return }
        isProcessing = true
        stopListening() // typed messages can arrive while the mic is on

        transcript.append(TranscriptMessage(role: .user, text: text))
        currentTranscription = ""
        state = .thinking
        errorMessage = nil

        // Prepend mode system prompt as context
        let modeContext = modeManager.activeMode.systemPrompt
        let fullText = "[Mode: \(modeManager.activeMode.name)] \(modeContext)\n\nUser: \(text)"

        // Grab latest frame
        var image: Data?
        let source: String
        switch activeFrameSource {
        case .iPhone:
            image = cameraManager.consumeFrame()
            source = "iphone"
        case .rayBan:
            // The camera is off between questions; this grabs one fresh frame.
            image = await rayBanManager.takeSnapshot()
            source = "rayban"
        }

        if bridge.mode == .channel {
            // Channel mode: send via WebSocket or HTTP upload
            if let imageData = image, imageData.count > 100_000 {
                // Large images: use HTTP multipart (avoids base64 bloat)
                do {
                    try await bridge.uploadImage(text: fullText, image: imageData, source: source)
                } catch {
                    print("[Session] Upload error, falling back to WS: \(error)")
                    bridge.sendMessage(text: fullText, image: imageData, source: source)
                }
            } else {
                // Small images or text-only: send via WebSocket
                bridge.sendMessage(text: fullText, image: image, source: source)
            }
            print("[Session] Sent to channel: \"\(text)\" with \(image != nil ? "image" : "no image") [mode: \(modeManager.activeMode.name)]")
            // Reply comes back via onReply callback — don't set isProcessing = false here

        } else {
            // Gateway mode: REST fallback
            do {
                let response = try await bridge.chatREST(text: fullText, images: image.map { [$0] } ?? [])
                transcript.append(TranscriptMessage(
                    role: .assistant,
                    text: response.text,
                    toolCalls: response.tool_calls
                ))
                state = .speaking
                speechManager.speak(response.text)
                observeSpeechCompletion()
            } catch {
                errorMessage = error.localizedDescription
                state = .idle
            }
            isProcessing = false
        }
    }

    private func observeSpeechCompletion() {
        speechManager.$isSpeaking
            .dropFirst()
            .filter { !$0 }
            .first()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.replyFinished() }
            .store(in: &cancellables)
    }

    /// Claude finished speaking: open the follow-up window and, in hands-free mode, listen again.
    private func replyFinished() {
        guard state == .speaking else { return }
        openFollowUpWindow()
        if listeningWanted {
            startListening()
        } else {
            state = isConnected ? .idle : .disconnected
        }
    }

    func resetConversation() async {
        transcript.removeAll()
        bridge.resetConversation()
        errorMessage = nil
    }
}
