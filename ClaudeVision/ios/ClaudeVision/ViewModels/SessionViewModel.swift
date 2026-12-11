import Foundation
import Combine
import UIKit
import AudioToolbox
import Photos

/// Log lines in this file also go to the current host's phone.log (see PhoneLog).
fileprivate func print(_ line: String) {
    Swift.print(line)
    PhoneLog.forward(line)
}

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
            if config.hosts != oldValue.hosts || config.defaultHostId != oldValue.defaultHostId {
                hostManager.setHosts(config.hosts, defaultId: config.defaultHostId)
            }
            speechManager.configureElevenLabs(
                apiKey: config.elevenLabsAPIKey,
                voiceId: config.elevenLabsVoiceId
            )
            speechManager.setVoice(config.elevenLabsVoiceId)
            speechManager.appleVoiceId = config.appleVoiceId
            speechManager.rateMultiplier = config.speechRate
            speechManager.setPauseThreshold(config.speechPauseThreshold)
            rayBanManager.wantsGlassesSpeech = config.glassesSpeechEnabled
            Earcons.shared.isEnabled = config.soundCuesEnabled
            if !config.wakeWordEnabled { handsFree = false }
            config.save()
        }
    }

    // Frame sources
    /// Starts on the glasses; the iPhone camera is a manual switch.
    @Published var activeFrameSource: FrameSourceType = .rayBan {
        didSet { switchFrameSource() }
    }
    @Published var frameSourceStatus: FrameSourceStatus = .disconnected
    @Published var rayBanFrame: UIImage?
    @Published private(set) var glassesBattery: Int?

    // Mode system
    @Published var modeManager = ModeManager()

    // QR/Barcode toast
    @Published var codeToastMessage: String?
    @Published var codeToastDetectedCode: DetectedCode?

    // Hosts (computers running the channel)
    @Published private(set) var connectedHostIds: Set<UUID> = []
    @Published private(set) var currentHostId: UUID?
    /// A tool approval relayed from a host (voice approvals), waiting for "allow" or "deny".
    @Published private(set) var pendingApproval: PendingApproval?
    private var approvalExpiryTask: Task<Void, Never>?

    let hostManager = HostManager()
    let speechManager = SpeechManager()
    let cameraManager = CameraManager()
    let rayBanManager = RayBanManager()
    private var cancellables = Set<AnyCancellable>()

    /// The last question sent, for "no, the PC" (send it again to another host).
    private var lastQuestion: (text: String, image: Data?, source: String)?
    /// Which host got the last question, and when (follow-ups go to the same host).
    private var lastQuestionHostId: UUID?
    private var lastQuestionAt: Date?
    /// The user picked the current host themselves ("switch to …", the host chip), so routing
    /// by recent activity mustn't override it.
    private var currentHostChosen = false
    /// The host that answered last: a reply from a different one is announced by name.
    private var lastAnsweringHostId: UUID?
    /// The host we're waiting on for an answer.
    private var pendingHostId: UUID?
    private var waitTimeoutTask: Task<Void, Never>?
    /// The mode whose full instructions each host's session has already been sent.
    private var modePromptSentTo: [UUID: String] = [:]

    var hasMultipleHosts: Bool { config.hosts.count > 1 }
    private var batteryWarning = BatteryWarning()

    init(config: ClaudeConfig = ClaudeConfig.load()) {
        self.config = config
        transcript = TranscriptStore.load()
        hostManager.setHosts(config.hosts, defaultId: config.defaultHostId)
        setupBindings()
        setupHostCallbacks()
        setupCodeDetection()
        setupGlassesTriggers()
        rayBanManager.wantsGlassesSpeech = config.glassesSpeechEnabled
        Earcons.shared.isEnabled = config.soundCuesEnabled
        PhoneLog.sink = { [weak self] line in
            guard let self, let id = self.hostManager.currentHostId else { return }
            self.hostManager.bridge(for: id)?.sendLog(line)
        }
        rayBanManager.startMonitoringRegistration()
        startListenerWatchdog()
        speechManager.appleVoiceId = config.appleVoiceId
        speechManager.rateMultiplier = config.speechRate
        speechManager.configureElevenLabs(
            apiKey: config.elevenLabsAPIKey,
            voiceId: config.elevenLabsVoiceId
        )

        // Forward Ray-Ban frames for SwiftUI reactivity
        rayBanManager.$latestImage
            .receive(on: RunLoop.main)
            .assign(to: &$rayBanFrame)

        rayBanManager.$batteryLevel
            .receive(on: RunLoop.main)
            .assign(to: &$glassesBattery)

        // Say when the glasses battery gets low (20 %, 10 %), only while they're the source.
        rayBanManager.$batteryLevel
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] level in
                // Only when nothing else is going on: never over the user or a reply. A later
                // reading (the level keeps dropping) tries again.
                guard let self, self.activeFrameSource == .rayBan, self.state == .idle else { return }
                var warning = self.batteryWarning
                guard let sentence = warning.update(level: level) else {
                    self.batteryWarning = warning // keeps the re-arm after charging
                    return
                }
                self.batteryWarning = warning
                self.speakNotice(sentence)
            }
            .store(in: &cancellables)

        // Glasses taken off / put back on (only matters when they're the source).
        rayBanManager.$isWorn
            .removeDuplicates()
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] worn in
                guard let self, self.activeFrameSource == .rayBan else { return }
                worn ? self.glassesPutOn() : self.glassesTakenOff()
            }
            .store(in: &cancellables)

        // Forward Ray-Ban connection status
        rayBanManager.$connectionStatus
            .receive(on: RunLoop.main)
            .sink { [weak self] status in
                guard let self, self.activeFrameSource == .rayBan else { return }
                self.frameSourceStatus = status
            }
            .store(in: &cancellables)

        // Forward host connection state
        hostManager.$connectedIds
            .receive(on: RunLoop.main)
            .sink { [weak self] ids in
                guard let self else { return }
                self.connectedHostIds = ids
                self.isConnected = !ids.isEmpty
                // A host that dropped may come back as a fresh session: send it the mode again.
                self.modePromptSentTo = self.modePromptSentTo.filter { ids.contains($0.key) }
            }
            .store(in: &cancellables)

        hostManager.$currentHostId
            .receive(on: RunLoop.main)
            .assign(to: &$currentHostId)

        // Keep the transcript between launches (written a second after it stops changing).
        $transcript
            .dropFirst()
            .debounce(for: .seconds(1), scheduler: RunLoop.main)
            .sink { TranscriptStore.save($0) }
            .store(in: &cancellables)
    }

    // MARK: - Host Callbacks

    private func setupHostCallbacks() {
        hostManager.onReply = { [weak self] host, reply in
            Task { @MainActor [weak self] in self?.handleReply(from: host, reply: reply) }
        }

        hostManager.onPermission = { [weak self] host, request in
            Task { @MainActor [weak self] in self?.handlePermission(from: host, request: request) }
        }

        hostManager.onEdit = { [weak self] host, text in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.transcript.append(TranscriptMessage(role: .assistant, text: "(corrected) \(text)",
                                                         hostName: self.hasMultipleHosts ? host.name : nil))
            }
        }

        hostManager.onOutdatedServer = { [weak self] host, _ in
            Task { @MainActor [weak self] in
                self?.transcript.append(TranscriptMessage(
                    role: .system,
                    text: "\(host.name)'s VisionClaude channel is an older version. Restart it there (close and reopen its window) to get the latest fixes."))
            }
        }

        hostManager.onSendFailed = { [weak self] host in
            Task { @MainActor [weak self] in self?.questionNotDelivered(to: host) }
        }

        hostManager.onFirstConnection = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.state == .disconnected { self.state = .idle }
                self.errorMessage = nil
                // Phone speech recognition configures the mic itself when it starts;
                // opening the glasses' headset mic link early only costs battery.
                self.startActiveFrameSource()
            }
        }

        hostManager.onAllDisconnected = { [weak self] in
            Task { @MainActor in
                self?.state = .disconnected
            }
        }
    }

    /// The host picked for unlabelled questions (tap the host chip, or say "switch to …").
    /// The user's pick beats follow-up and activity routing until they pick another.
    func selectHost(_ id: UUID) {
        hostManager.currentHostId = id
        currentHostChosen = true
        lastQuestionHostId = nil // the next question shouldn't follow the old host
        lastAnsweringHostId = id
    }

    var currentHost: HostConfig? { config.host(id: currentHostId) ?? config.defaultHost }

    /// From an add-host link: updates the host with the same address, or adds a new one.
    func addOrUpdateHost(_ host: HostConfig) {
        var hosts = config.hosts
        if let index = hosts.firstIndex(where: {
            $0.host.caseInsensitiveCompare(host.host) == .orderedSame && $0.port == host.port
        }) {
            hosts[index].name = host.name
            hosts[index].token = host.token
        } else if hosts.count == 1, hosts[0].host.isEmpty || hosts[0].host == "MR-DULA-SOLUTIONS.local" {
            // Fresh install: replace the placeholder host instead of adding next to it.
            var replacement = host
            replacement.id = hosts[0].id
            hosts[0] = replacement
        } else {
            hosts.append(host)
        }
        config.hosts = hosts // didSet hands it to HostManager, which connects it if we're connected
        speakNotice("Added \(host.spokenName).")
    }

    // MARK: - Glasses off / on

    /// Replies that came in while the glasses were off: the latest is read out when they go back on.
    private var missedWhileOff: (host: HostConfig, reply: ChannelReply)?

    private var glassesOff: Bool { activeFrameSource == .rayBan && !rayBanManager.isWorn }

    private func glassesTakenOff() {
        print("[Session] Glasses off — pausing")
        if speechManager.isSpeaking { speechManager.stopSpeaking() }
        stopListening()
        followUpUntil = .distantPast
        rayBanManager.coolDownCamera()
        if state == .listening || state == .speaking { state = isConnected ? .idle : .disconnected }
    }

    private func glassesPutOn() {
        guard let missed = missedWhileOff else { return }
        missedWhileOff = nil
        print("[Session] Glasses on — reading the reply that came in meanwhile")
        let spoken = SpokenText.clean(missed.reply.spokenText)
        let from = hasMultipleHosts ? "\(missed.host.spokenName) replied" : "Claude replied"
        lastSpoken = (text: spoken, hostId: missed.host.id as UUID?)
        if isListeningNow { stopListening() }
        state = .speaking
        speechManager.preferHighQualityOutput = usesGlassesSpeech
        speechManager.speak("While your glasses were off, \(from): \(spoken)")
        observeSpeechCompletion()
        listenForBargeIn(over: spoken)
    }

    private func handleReply(from host: HostConfig, reply: ChannelReply) {
        let multi = hasMultipleHosts
        transcript.append(TranscriptMessage(role: .assistant, text: reply.text, hostName: multi ? host.name : nil,
                                            imageURL: reply.imageURL))
        // Claude can't reply while it waits for an approval, so it was answered on the computer.
        if pendingApproval?.host.id == host.id { clearApproval() }
        // A reply from another host (a long job finishing) doesn't answer the pending question.
        if pendingHostId == nil || pendingHostId == host.id {
            isProcessing = false
            pendingHostId = nil
            waitTimeoutTask?.cancel()
        }
        // Say which computer is talking when it isn't the one you'd expect.
        let expected = lastAnsweringHostId ?? hostManager.currentHostId
        // A reply the server held while the phone was disconnected: say so, and name the host.
        let late = (reply.lateSeconds ?? 0) >= 20
        let announce = (multi && expected != host.id) || late
        lastAnsweringHostId = host.id
        replyAskedQuestion = reply.spokenText.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("?")
        Task { await hostManager.refreshContext(host.id) }

        // Nobody's wearing the glasses: keep it for when they're back on (it's in the transcript).
        if glassesOff {
            missedWhileOff = (host, reply)
            state = isConnected ? .idle : .disconnected
            return
        }

        // The user is in the middle of saying something (e.g. a long job finished while they
        // ask the next question): don't cut them off. Hold the reply until they're done.
        if isListeningNow, utteranceStartedAt != nil {
            print("[Session] Reply arrived while you were talking: holding it")
            Task { @MainActor [weak self] in
                let until = Date().addingTimeInterval(15)
                while Date() < until, let session = self, session.isListeningNow, session.utteranceStartedAt != nil {
                    try? await Task.sleep(nanoseconds: 300_000_000)
                }
                self?.speakReply(from: host, reply: reply, announce: announce, late: late)
            }
            return
        }
        speakReply(from: host, reply: reply, announce: announce, late: late)
    }

    private func speakReply(from host: HostConfig, reply: ChannelReply, announce: Bool, late: Bool) {
        let multi = hasMultipleHosts
        if isListeningNow { stopListening() }
        state = .speaking
        if !announce { Earcons.shared.play(.reply) }
        if let url = reply.audioURL {
            // Server-made (ElevenLabs) audio: a per-host tone stands in for the spoken name.
            if announce { playHostTone(for: host) }
            let fallback = SpokenText.clean(reply.spokenText)
            lastSpoken = (text: fallback, hostId: host.id as UUID?)
            speechManager.playRemoteAudio(url: url, fallbackText: announce ? "\(host.spokenName): \(fallback)" : fallback) { [weak self] in
                Task { @MainActor in self?.replyFinished() }
            }
            observeSpeechCompletion() // also covers the fallback voice, which doesn't call back
        } else {
            // With glasses speech recognition the phone mic isn't needed, so play
            // through high-quality Bluetooth audio instead of the headset (HFP) link.
            speechManager.preferHighQualityOutput = usesGlassesSpeech
            let spoken = SpokenText.clean(reply.spokenText)
            lastSpoken = (text: spoken, hostId: host.id as UUID?)
            let from = multi ? host.spokenName : "Claude"
            if late {
                speechManager.speak("While you were disconnected, \(from) said: \(spoken)")
            } else {
                speechManager.speak(announce ? "\(host.spokenName): \(spoken)" : spoken)
            }
            observeSpeechCompletion()
        }
        listenForBargeIn(over: reply.spokenText)
    }

    // MARK: - Voice approvals

    /// A host's Claude Code wants to use a tool: say what, then listen for "allow" / "deny".
    /// The approval dialog on the computer stays open too; whichever answers first wins.
    private func handlePermission(from host: HostConfig, request: PermissionRequest) {
        pendingApproval = PendingApproval(host: host, request: request)
        let summary = request.description.isEmpty ? "" : ": \(request.description)"
        transcript.append(TranscriptMessage(
            role: .system,
            text: "\(host.name) asks to \(PermissionVoice.toolPhrase(request.toolName))\(summary)"
        ))
        approvalExpiryTask?.cancel()
        approvalExpiryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 10 * 60 * 1_000_000_000)
            guard !Task.isCancelled, self?.pendingApproval?.request.requestId == request.requestId else { return }
            self?.clearApproval()
        }
        sayApprovalPrompt(PermissionVoice.spokenPrompt(request, hostName: hasMultipleHosts ? host.spokenName : nil))
    }

    /// Speaks even while a question is pending (that's exactly when approvals come);
    /// the follow-up window opens afterwards, so "allow" needs no "Hey Claude".
    private func sayApprovalPrompt(_ text: String) {
        if isListeningNow { stopListening() }
        replyAskedQuestion = true // 30 s to answer without "Hey Claude", not the usual 10
        state = .speaking
        speechManager.preferHighQualityOutput = usesGlassesSpeech
        speechManager.speak(text)
        observeSpeechCompletion()
    }

    /// From the voice answer, or the Allow / Deny buttons.
    func answerApproval(_ allow: Bool) {
        guard let approval = pendingApproval else { return }
        clearApproval()
        hostManager.bridge(for: approval.host.id)?.sendPermissionVerdict(requestId: approval.request.requestId, allow: allow)
        transcript.append(TranscriptMessage(role: .system, text: allow ? "Allowed." : "Denied."))
        Earcons.shared.play(allow ? .sent : .error)
        if isProcessing {
            stopListening()
            currentTranscription = ""
            state = .thinking
        }
    }

    private func clearApproval() {
        pendingApproval = nil
        approvalExpiryTask?.cancel()
        approvalExpiryTask = nil
    }

    /// A short system sound per host, so you can tell computers apart without words.
    private func playHostTone(for host: HostConfig) {
        let tones: [SystemSoundID] = [1057, 1103, 1104, 1105, 1052]
        let index = config.hosts.firstIndex(where: { $0.id == host.id }) ?? 0
        AudioServicesPlaySystemSound(tones[index % tones.count])
    }

    /// Says a short notice from the app ("Switched to Laptop"), unless an answer is pending.
    private func speakNotice(_ text: String) {
        transcript.append(TranscriptMessage(role: .system, text: text))
        guard !isProcessing, state != .thinking else { return }
        if isListeningNow { stopListening() }
        state = .speaking
        speechManager.preferHighQualityOutput = usesGlassesSpeech
        speechManager.speak(text)
        observeSpeechCompletion()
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

    /// Connects to every host at once (WebSocket → each computer's Claude Code session).
    func connect() async {
        errorMessage = nil
        // Look for the glasses right away instead of waiting for a computer to answer
        // (start() ignores repeat calls, so the later start on first connection is harmless).
        if activeFrameSource == .rayBan { startActiveFrameSource() }
        hostManager.setHosts(config.hosts, defaultId: config.defaultHostId)
        hostManager.connectAll()

        // Start on the default host, or the first one that's online.
        currentHostChosen = false
        if let note = await hostManager.chooseCurrentHost(defaultId: config.defaultHostId), hasMultipleHosts {
            speakNotice(note)
        }
    }

    func disconnect() {
        handsFree = false
        followUpUntil = .distantPast
        stopListening()
        speechManager.stopSpeaking()
        cameraManager.stop()
        rayBanManager.stop()
        hostManager.disconnectAll()
        isProcessing = false
        pendingHostId = nil
        waitTimeoutTask?.cancel()
        clearApproval()
        missedWhileOff = nil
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
        // Before stopSpeaking, so replyFinished doesn't start listening too (it would start
        // again 0.3 s later), as bargeIn() does.
        state = .listening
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
        // Say why nothing happens instead of ignoring the tap: a silent tap feels like a missed one.
        guard isConnected else {
            print("[Session] Double-tap ignored: not connected")
            Earcons.shared.play(.error)
            return
        }
        guard state != .thinking else {
            print("[Session] Double-tap ignored: still waiting for a reply")
            Earcons.shared.play(.thinking)
            return
        }
        if speechManager.isSpeaking { speechManager.stopSpeaking() }
        if Earcons.shared.isPrompting { return } // a second tap while "Yeah?" plays
        audioInterrupted = false // the user asked to talk: an interruption that never reported its end is over
        openFollowUpWindow()
        if activeFrameSource == .rayBan && cameraLikelyNeeded(nil) { rayBanManager.warmUpCamera() }
        stopListening() // so the mic doesn't hear "Yeah?"
        state = .listening
        // "Yeah?" on the glasses, then the mic opens.
        Earcons.shared.sayListening { [weak self] in
            guard let self, self.isConnected, self.state == .listening else { return }
            self.startListening()
        }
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
        rayBanManager.onCapturePress = { [weak self] in self?.capturePhotoToLibrary() }
        rayBanManager.onTranscription = { [weak self] text, isFinal in
            self?.handleGlassesTranscription(text, isFinal: isFinal)
        }
    }

    /// The glasses' capture button: while our session runs the glasses don't save photos
    /// themselves, so take one and put it in the iPhone's Photos.
    private func capturePhotoToLibrary() {
        Earcons.shared.play(.sent) // shutter cue
        Task { @MainActor in
            guard let data = await rayBanManager.takePhoto() else {
                Earcons.shared.play(.error)
                transcript.append(TranscriptMessage(role: .system, text: "Couldn't take a photo with the glasses."))
                return
            }
            guard await PHPhotoLibrary.requestAuthorization(for: .addOnly) == .authorized else {
                transcript.append(TranscriptMessage(role: .system, text: "Allow VisionClaude to add photos in iPhone Settings → Privacy → Photos."))
                return
            }
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: nil)
                }
                transcript.append(TranscriptMessage(role: .system, text: "Photo saved to Photos."))
            } catch {
                print("[Session] Saving photo failed: \(error)")
                transcript.append(TranscriptMessage(role: .system, text: "Couldn't save the photo: \(error.localizedDescription)"))
            }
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
        if Earcons.shared.isPrompting { return } // "Yeah?" is playing; the mic opens after it
        // Checked after the prompt so a failure it reports is acted on below, not dropped.
        let glassesSpeechFailed = rayBanManager.checkTranscriptionHealth()
        // While an approval waits, keep listening for the answer even though a question is pending.
        let awaitingApproval = pendingApproval != nil && state == .listening
        // Glasses recognition stops after ~1 minute; keep barge-in alive through a long reply.
        if bargeInSpeech != nil, let since = rayBanManager.transcribingSince, Date().timeIntervalSince(since) > 50 {
            rayBanManager.startTranscribing()
        }
        guard !isProcessing || awaitingApproval, state != .speaking, state != .thinking, !speechManager.isSpeaking else { return }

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
            if !isListeningNow || glassesSpeechFailed || (stale && glassesUtteranceStartedAt == nil) {
                startListening()
            }
        }
    }

    func startListening(attempt: Int = 0) {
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
            // after playback, which can take a couple of seconds; retry with growing delays.
            let delays = [0.3, 0.6, 1.0, 1.5]
            guard attempt < delays.count else {
                errorMessage = "Mic: \(error.localizedDescription)"
                return
            }
            print("[Session] Mic start failed (attempt \(attempt + 1)), retrying: \(error)")
            DispatchQueue.main.asyncAfter(deadline: .now() + delays[attempt]) { [weak self] in
                self?.startListening(attempt: attempt + 1)
            }
        }
    }

    private func stopListening() {
        clearGlassesHold()
        speechManager.stopListening()
        rayBanManager.stopTranscribing()
        listeningVia = nil
        bargeInSpeech = nil
    }

    // MARK: - Barge-in

    /// What's being spoken while the glasses listen for an interruption; nil when not listening for one.
    private var bargeInSpeech: String?

    /// Keep the glasses listening while a reply plays, so "stop", "wait" or "Hey Claude" cuts it off.
    /// shortcut: glasses recognizer only (the phone mic shares the audio link with playback); add a phone path if needed.
    private func listenForBargeIn(over text: String) {
        guard usesGlassesSpeech, state == .speaking else { return }
        bargeInSpeech = text
        rayBanManager.startTranscribing()
    }

    /// Stop the reply and hand the utterance that interrupted it to normal listening,
    /// so "Hey Claude, what about…" goes straight through as the next question.
    private func bargeIn() {
        print("[Session] Barge-in: stopping the reply")
        bargeInSpeech = nil
        state = .listening // before stopSpeaking, so replyFinished doesn't restart listening
        speechManager.stopSpeaking()
        Earcons.shared.play(.listening)
        openFollowUpWindow()
        listeningVia = .glasses
        glassesUtteranceStartedAt = nil
        currentTranscription = ""
    }

    /// Glasses speech already marked final, waiting to see whether the user keeps talking.
    private var glassesHeldText = ""
    private var glassesPauseTimer: Timer?

    private func clearGlassesHold() {
        glassesPauseTimer?.invalidate()
        glassesPauseTimer = nil
        glassesHeldText = ""
    }

    /// The glasses' recognizer marks a segment final at its own short pause, which cut people
    /// off mid-thought. A final segment is held instead, and the question is sent only after
    /// the user's pause setting passes with no new speech; anything said meanwhile is appended.
    private func handleGlassesTranscription(_ text: String, isFinal: Bool) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let speaking = bargeInSpeech, listeningVia == nil {
            guard BargeIn.shouldInterrupt(heard: trimmed, speaking: speaking, isFinal: isFinal) else {
                // The recognizer can stop after a final result; keep listening for the rest of the reply.
                if isFinal && !rayBanManager.isTranscribing { rayBanManager.startTranscribing() }
                return
            }
            bargeIn()
        }
        guard listeningVia == .glasses else { return }
        guard !trimmed.isEmpty else { return }
        if glassesUtteranceStartedAt == nil { glassesUtteranceStartedAt = Date() }
        // Some results repeat the held text, others only carry the new segment.
        let combined: String
        if glassesHeldText.isEmpty || trimmed.lowercased().hasPrefix(glassesHeldText.lowercased()) {
            combined = trimmed
        } else {
            combined = glassesHeldText + " " + trimmed
        }
        currentTranscription = combined
        warmCameraIfAddressed(combined)
        glassesPauseTimer?.invalidate()
        glassesPauseTimer = nil
        guard isFinal else { return }

        glassesHeldText = combined
        print("[Session] Glasses segment final, waiting \(config.speechPauseThreshold)s for more")
        // If the recognizer stopped after its final result, start it again to catch the rest.
        if !rayBanManager.isTranscribing { rayBanManager.startTranscribing() }
        glassesPauseTimer = Timer.scheduledTimer(withTimeInterval: config.speechPauseThreshold, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.listeningVia == .glasses, !self.glassesHeldText.isEmpty else { return }
                let text = self.glassesHeldText
                self.clearGlassesHold()
                self.utteranceEnded(text)
            }
        }
    }

    /// Whether this question will probably want a snapshot (so the camera is worth warming up).
    private func cameraLikelyNeeded(_ partial: String?) -> Bool {
        switch config.snapshotMode {
        case .never: return false
        case .always: return true
        case .auto:
            return SnapshotPolicy.cameraModeIds.contains(modeManager.activeMode.id)
                || (partial.map(SnapshotPolicy.looksVisual) ?? false)
        }
    }

    /// Start the camera as soon as speech looks like it's for Claude (and wants a picture).
    private func warmCameraIfAddressed(_ partial: String) {
        guard activeFrameSource == .rayBan, !partial.isEmpty, cameraLikelyNeeded(partial) else { return }
        let started = utteranceStartedAt ?? Date()
        if !config.wakeWordEnabled || started < followUpUntil || matchesWakeWord(partial) {
            rayBanManager.warmUpCamera()
        }
    }

    private func utteranceEnded(_ text: String) {
        let startedAt = utteranceStartedAt ?? Date()
        stopListening()
        let command = commandAfterWakeWord(text, startedAt: startedAt)
        // An approval is waiting: "stop" / "cancel" answer it (deny), they don't end the conversation.
        if let command, pendingApproval != nil {
            Task { await handleUserSpeech(command) }
            return
        }
        if let command, BargeIn.intent(command) == .end {
            // "Okay, that's good": the conversation is over, no follow-up window.
            print("[Session] Conversation ended by voice: \"\(command.prefix(60))\"")
            Earcons.shared.play(.reply) // falling notes: done
            endListening()
            return
        }
        guard let command, BargeIn.intent(command) == nil else {
            print("[Session] Not a question, ignoring: \"\(text.prefix(60))\"")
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

        // Back from the background: check the connections right away.
        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.hostManager.appBecameActive() }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .audioInterruptionBegan)
            .receive(on: RunLoop.main) // posted from the audio session's thread
            .sink { [weak self] _ in
                self?.audioInterrupted = true
                self?.stopListening()
                self?.speechManager.stopSpeaking()
                self?.state = .idle
            }
            .store(in: &cancellables)

        // The watchdog resumes listening once the interruption (e.g. a phone call) is over.
        NotificationCenter.default.publisher(for: .audioInterruptionEnded)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.audioInterrupted = false }
            .store(in: &cancellables)
    }

    // MARK: - Wake Word

    /// Speech that *starts* before this time is sent without the wake word: after a
    /// double-tap, right after Claude finishes answering, or after a bare "Hey Claude".
    private var followUpUntil: Date = .distantPast

    private func openFollowUpWindow(minimum: TimeInterval = 0) {
        followUpUntil = Date().addingTimeInterval(max(config.followUpWindow, minimum))
    }

    /// The last reply ended with a question, so give the answer more time than a follow-up.
    private var replyAskedQuestion = false

    private func matchesWakeWord(_ text: String) -> Bool {
        WakeWord.matches(text)
    }

    /// What to send to Claude, or nil if the speech wasn't addressed to it.
    private func commandAfterWakeWord(_ text: String, startedAt: Date) -> String? {
        if let command = WakeWord.command(in: text) {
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
        // An approval is waiting: this is the answer to it, not a question.
        if pendingApproval != nil {
            currentTranscription = ""
            switch PermissionVoice.verdict(for: text) {
            case .allow?: answerApproval(true)
            case .deny?: answerApproval(false)
            case nil: sayApprovalPrompt("Say allow or deny.")
            }
            return
        }
        guard !isProcessing else { return }

        // "Repeat that", "shorter", "more detail": about the last reply.
        if let command = ReplyCommand.parse(text), lastSpoken != nil {
            await handleReplyCommand(command)
            return
        }

        // "Talk faster" / "slow down": the phone voice's speed, saved in Settings.
        if let change = SpeechRate.parse(text) {
            stopListening()
            currentTranscription = ""
            config.speechRate = SpeechRate.apply(change, to: config.speechRate)
            let atLimit = change != .normal && (config.speechRate == SpeechRate.range.upperBound || config.speechRate == SpeechRate.range.lowerBound)
            let word = change == .faster ? "faster" : (change == .slower ? "slower" : "normal speed")
            speakNotice(atLimit ? "That's as \(change == .faster ? "fast" : "slow") as it goes." : "Okay, \(word).")
            return
        }

        // "Switch to mechanic mode": changes the mode here, like tapping its pill.
        if let mode = ModeCommand.parse(text, modes: modeManager.allModes) {
            stopListening()
            currentTranscription = ""
            modeManager.setActiveMode(mode)
            objectWillChange.send() // the mode bar watches modeManager through this view model
            speakNotice("\(mode.name) mode.")
            return
        }

        // Host commands ("switch to the laptop", "on the PC, …", "no, the PC") never reach Claude.
        if let command = HostRouting.parseCommand(text, hosts: config.hosts) {
            await handleHostCommand(command)
            return
        }

        let decision = HostRouting.route(
            question: text,
            hosts: config.hosts,
            online: hostManager.connectedIds,
            contexts: hostManager.contexts,
            lastHostId: lastQuestionHostId,
            lastAskedAt: lastQuestionAt,
            currentHostId: hostManager.currentHostId,
            currentChosen: currentHostChosen,
            defaultHostId: config.defaultHostId
        )
        guard let decision, let host = config.host(id: decision.hostId) else {
            errorMessage = "Add a computer in Settings → Hosts first."
            return
        }
        if decision.reason == .explicit {
            print("[Session] Routed to \(host.name): the question names it")
        } else if decision.reason == .context {
            print("[Session] Routed to \(host.name) by recent activity (\(decision.projectPath ?? "no project"))")
        }
        await send(text, to: host, projectPath: decision.projectPath)
    }

    /// The last reply read out, for "repeat that" (and which host gave it, for "shorter").
    private var lastSpoken: (text: String, hostId: UUID?)?

    private func handleReplyCommand(_ command: ReplyCommand) async {
        guard let last = lastSpoken else { return }
        stopListening()
        currentTranscription = ""
        if command == .repeatLast {
            print("[Session] Repeating the last reply locally")
            transcript.append(TranscriptMessage(role: .system, text: "Repeating the last answer."))
            state = .speaking
            speechManager.preferHighQualityOutput = usesGlassesSpeech
            speechManager.speak(last.text)
            observeSpeechCompletion()
            listenForBargeIn(over: last.text)
            return
        }
        guard let instruction = command.instruction,
              let host = config.host(id: last.hostId ?? lastQuestionHostId ?? hostManager.currentHostId) else { return }
        // No new snapshot: it's about the answer, not what's in front of the camera.
        await send(instruction, to: host, projectPath: nil, reuse: (nil, activeFrameSource == .rayBan ? "rayban" : "iphone"))
    }

    private func handleHostCommand(_ command: HostCommand) async {
        stopListening()
        currentTranscription = ""
        switch command {
        case .switchTo(let id):
            guard let host = config.host(id: id) else { return }
            selectHost(id)
            let online = hostManager.isConnected(id)
            speakNotice(online ? "Switched to \(host.spokenName)." : "Switched to \(host.spokenName), but it's offline right now.")
        case .ask(let id, let question):
            guard let host = config.host(id: id) else { return }
            await send(question, to: host, projectPath: nil)
        case .status:
            speakNotice(HostRouting.statusSentence(current: currentHost, hosts: config.hosts,
                                                   online: hostManager.connectedIds))
        case .resendLast(let id):
            guard let host = config.host(id: id) else { return }
            guard let last = lastQuestion else {
                speakNotice("There's no question to send to \(host.spokenName) yet.")
                return
            }
            await send(last.text, to: host, projectPath: nil, reuse: (last.image, last.source))
        }
    }

    /// Sends one question (with a fresh snapshot, or the given one) to one host.
    private func send(_ text: String, to host: HostConfig, projectPath: String?,
                      reuse: (image: Data?, source: String)? = nil) async {
        guard !isProcessing else { return }
        guard let bridge = hostManager.bridge(for: host.id) else { return }
        isProcessing = true
        stopListening() // typed messages can arrive while the mic is on
        currentTranscription = ""
        errorMessage = nil

        guard hostManager.isConnected(host.id) else {
            isProcessing = false
            bridge.reconnectIfNeeded()
            rayBanManager.coolDownCamera()
            transcript.append(TranscriptMessage(role: .user, text: text, hostName: host.name))
            Earcons.shared.play(.error)
            // Kept, so "no, the laptop" sends this question there (it used to resend an older one).
            lastQuestion = (text, reuse?.image, activeFrameSource == .rayBan ? "rayban" : "iphone")
            if let other = config.hosts.first(where: { $0.id != host.id && hostManager.isConnected($0.id) }) {
                speakNotice("\(host.spokenName) is offline. Say \"no, \(other.spokenName)\" to ask \(other.spokenName) instead.")
            } else {
                speakNotice("\(host.spokenName) is offline. Is its VisionClaude window open?")
            }
            return
        }
        state = .thinking

        // Grab a frame, if this question wants one (Settings → Snapshots).
        var image: Data?
        let source = activeFrameSource == .rayBan ? "rayban" : "iphone"
        if let reuse {
            image = reuse.image
        } else if SnapshotPolicy.wantsSnapshot(question: text, modeId: modeManager.activeMode.id, setting: config.snapshotMode) {
            switch activeFrameSource {
            case .iPhone:
                image = cameraManager.consumeFrame()
            case .rayBan:
                // The camera is off between questions; this grabs one fresh frame.
                image = await rayBanManager.takeSnapshot()
            }
        } else {
            rayBanManager.coolDownCamera()
            print("[Session] No snapshot for this question (\(config.snapshotMode.label))")
        }

        let thumbnail = image.flatMap { ImageScaling.jpeg($0, maxDimension: 160, quality: 0.6) }
        transcript.append(TranscriptMessage(role: .user, text: text,
                                            hostName: hasMultipleHosts ? host.name : nil, thumbnail: thumbnail))

        // Mode instructions: in full the first time this host's session sees the mode (or after a
        // reconnect), then just the tag — the session keeps its context, so resending costs tokens.
        let mode = modeManager.activeMode
        let modeLine = modePromptSentTo[host.id] == mode.id
            ? "[Mode: \(mode.name)]"
            : "[Mode: \(mode.name)] \(mode.systemPrompt)"
        modePromptSentTo[host.id] = mode.id
        let projectLine = projectPath.map { "[Context: working in \($0)]\n" } ?? ""
        let fullText = "\(projectLine)\(modeLine)\n\nUser: \(text)"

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
        print("[Session] Sent to \(host.name): \"\(text)\" with \(image != nil ? "image" : "no image") [mode: \(modeManager.activeMode.name)]")

        lastQuestion = (text, image, source)
        lastQuestionHostId = host.id
        lastQuestionAt = Date()
        pendingHostId = host.id
        Earcons.shared.play(.sent)
        startWaitTimeout(for: host)
        // Reply comes back via onReply — isProcessing stays true until then.
    }

    /// While waiting: a soft tick every few seconds after the first 3 s, so silence doesn't
    /// feel like a dropped question. After 90 s, stop blocking new questions (long jobs);
    /// the answer is still read out whenever it arrives.
    private func startWaitTimeout(for host: HostConfig) {
        waitTimeoutTask?.cancel()
        waitTimeoutTask = Task { @MainActor [weak self] in
            let started = Date()
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            while !Task.isCancelled, Date().timeIntervalSince(started) < 90 {
                guard let self, self.isProcessing, self.pendingHostId == host.id else { return }
                if self.state == .thinking && !self.speechManager.isSpeaking { Earcons.shared.play(.thinking) }
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
            guard let self, !Task.isCancelled, self.isProcessing, self.pendingHostId == host.id else { return }
            self.isProcessing = false
            self.pendingHostId = nil
            if self.state == .thinking { self.state = .idle }
            self.transcript.append(TranscriptMessage(
                role: .system,
                text: "\(host.name) is still working. Its answer will be read out when it arrives."
            ))
        }
    }

    /// Calls replyFinished once the current speech ends. One subscription at a time: each
    /// reply used to add one to `cancellables` that was never removed.
    private var speechCompletion: AnyCancellable?

    /// The question never reached the host (its connection died and didn't come back quickly):
    /// say so now instead of ticking for 90 s, and leave the follow-up window open for a retry.
    private func questionNotDelivered(to host: HostConfig) {
        guard isProcessing, pendingHostId == host.id else { return }
        isProcessing = false
        pendingHostId = nil
        waitTimeoutTask?.cancel()
        if state == .thinking { state = isConnected ? .idle : .disconnected }
        Earcons.shared.play(.error)
        if let other = config.hosts.first(where: { $0.id != host.id && hostManager.isConnected($0.id) }) {
            speakNotice("That didn't reach \(host.spokenName). Say \"no, \(other.spokenName)\" to ask \(other.spokenName) instead.")
        } else {
            speakNotice("That didn't reach \(host.spokenName). Try again in a moment.")
        }
    }

    private func observeSpeechCompletion() {
        speechCompletion = speechManager.$isSpeaking
            .dropFirst()
            .filter { !$0 }
            .first()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.speechCompletion = nil
                self?.replyFinished()
            }
    }

    /// Claude finished speaking: open the follow-up window and, in hands-free mode, listen again.
    private func replyFinished() {
        guard state == .speaking else { return }
        if bargeInSpeech != nil { stopListening() } // the reply ended uninterrupted
        openFollowUpWindow(minimum: replyAskedQuestion ? 30 : 0)
        replyAskedQuestion = false
        // Still waiting for an answer (this was another host's reply, or one held while the user
        // talked): go back to waiting, not listening. An approval prompt does want an answer.
        if isProcessing && pendingApproval == nil {
            state = .thinking
            return
        }
        if listeningWanted {
            startListening()
        } else {
            state = isConnected ? .idle : .disconnected
        }
    }

    func resetConversation() async {
        transcript.removeAll()
        modePromptSentTo.removeAll()
        lastQuestion = nil
        lastQuestionHostId = nil
        lastQuestionAt = nil
        lastSpoken = nil
        errorMessage = nil
    }
}
