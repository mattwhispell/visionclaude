import Foundation
import Speech
import AVFoundation

// MARK: - ElevenLabs Voice Directory

struct ElevenLabsVoice: Identifiable, Codable, Hashable {
    let id: String
    let name: String
    let description: String
    let gender: String

    var icon: String {
        gender == "female" ? "person.crop.circle.fill" : "person.crop.circle"
    }

    static let allVoices: [ElevenLabsVoice] = [
        ElevenLabsVoice(id: "21m00Tcm4TlvDq8ikWAM", name: "Rachel", description: "Calm & warm", gender: "female"),
        ElevenLabsVoice(id: "29vD33N1CtxCmqQRPOHJ", name: "Drew", description: "Well-rounded", gender: "male"),
        ElevenLabsVoice(id: "2EiwWnXFnvU5JabPnv8n", name: "Clyde", description: "Deep & strong", gender: "male"),
        ElevenLabsVoice(id: "5Q0t7uMcjvnagumLfvZi", name: "Paul", description: "Ground news", gender: "male"),
        ElevenLabsVoice(id: "AZnzlk1XvdvUeBnXmlld", name: "Domi", description: "Assertive", gender: "female"),
        ElevenLabsVoice(id: "CYw3kZ02Hs0563khs1Fj", name: "Dave", description: "British conversational", gender: "male"),
        ElevenLabsVoice(id: "D38z5RcWu1voky8WS1ja", name: "Fin", description: "Irish", gender: "male"),
        ElevenLabsVoice(id: "EXAVITQu4vr4xnSDxMaL", name: "Sarah", description: "Soft & young", gender: "female"),
        ElevenLabsVoice(id: "ErXwobaYiN019PkySvjV", name: "Antoni", description: "Well-rounded", gender: "male"),
        ElevenLabsVoice(id: "MF3mGyEYCl7XYWbV9V6O", name: "Elli", description: "Young & emotional", gender: "female"),
    ]

    static func voice(for id: String) -> ElevenLabsVoice {
        allVoices.first { $0.id == id } ?? allVoices[0]
    }
}

// MARK: - ElevenLabs REST TTS Client (no package dependency)

class ElevenLabsTTSClient {
    private let apiKey: String
    private let session = URLSession.shared

    init(apiKey: String) {
        self.apiKey = apiKey
    }

    /// Synthesize with optimized latency settings
    func synthesize(text: String, voiceId: String) async throws -> Data {
        // Use streaming endpoint for lower time-to-first-byte
        let url = URL(string: "https://api.elevenlabs.io/v1/text-to-speech/\(voiceId)/stream")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("audio/mpeg", forHTTPHeaderField: "Accept")
        request.setValue(apiKey, forHTTPHeaderField: "xi-api-key")
        request.timeoutInterval = 15

        let body: [String: Any] = [
            "text": text,
            // Flash model — ~75% faster than multilingual_v2, still high quality
            "model_id": "eleven_flash_v2_5",
            "voice_settings": [
                "stability": 0.5,
                "similarity_boost": 0.75,
                "style": 0.0,
                "use_speaker_boost": true
            ],
            // Optimize for low latency
            "optimize_streaming_latency": 3
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            let errorBody = String(data: data, encoding: .utf8) ?? "unknown"
            throw NSError(domain: "ElevenLabs", code: statusCode,
                         userInfo: [NSLocalizedDescriptionKey: "ElevenLabs API error \(statusCode): \(errorBody)"])
        }

        return data
    }
}

// MARK: - Audio Player for MP3 data

class AudioDataPlayer: NSObject, AVAudioPlayerDelegate {
    static let shared = AudioDataPlayer()
    private var player: AVAudioPlayer?
    private var completion: (() -> Void)?

    func play(data: Data, completion: @escaping () -> Void) {
        self.completion = completion

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
            try session.setActive(true)

            player = try AVAudioPlayer(data: data)
            player?.delegate = self
            player?.play()
        } catch {
            print("[AudioPlayer] Error: \(error)")
            self.completion = nil // so a later stop() doesn't call it a second time
            completion()
        }
    }

    func stop() {
        player?.stop()
        player = nil
        completion?()
        completion = nil
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            self.completion?()
            self.completion = nil
        }
    }
}

// MARK: - Heartbeat

/// Thread-safe "last time something happened" clock, written from the audio thread.
final class Heartbeat: @unchecked Sendable {
    private let lock = NSLock()
    private var last = ProcessInfo.processInfo.systemUptime

    func beat() {
        lock.lock(); last = ProcessInfo.processInfo.systemUptime; lock.unlock()
    }

    var secondsSinceLastBeat: TimeInterval {
        lock.lock(); defer { lock.unlock() }
        return ProcessInfo.processInfo.systemUptime - last
    }
}

// MARK: - Speech Manager

@MainActor
class SpeechManager: NSObject, ObservableObject {
    // STT state
    @Published var transcribedText: String = ""
    @Published var isListening: Bool = false
    @Published var isSpeaking: Bool = false

    // STT
    private let speechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var audioEngine = AVAudioEngine()

    // TTS — ElevenLabs (direct REST, no package)
    private var elevenLabsClient: ElevenLabsTTSClient?
    private var elevenLabsVoiceId: String = "21m00Tcm4TlvDq8ikWAM" // Rachel default

    // Fallback TTS — Apple (if no ElevenLabs key)
    private let appleSynthesizer = AVSpeechSynthesizer()

    /// When the current utterance's first words were heard (for the follow-up window).
    @Published private(set) var utteranceStartedAt: Date?

    /// Updated from the audio thread on every mic buffer, so a stalled engine can be detected.
    private let heartbeat = Heartbeat()

    /// True only if listening AND mic audio actually arrived recently. A Bluetooth route change
    /// (playback → glasses mic) can stop the engine without any callback, leaving
    /// `isListening` true while nothing is heard.
    var isHearingAudio: Bool {
        isListening && heartbeat.secondsSinceLastBeat < 3
    }

    /// Bumped by every start: callbacks from an earlier (cancelled) recognition task are ignored.
    /// Its cancel arrives as an error after the new task started and used to stop the new one.
    private var listenGeneration = 0

    // Pause detection
    private var silenceTimer: Timer?
    private var pauseThreshold: TimeInterval = 1.5
    var onSpeechPause: ((String) -> Void)?
    var onSpeechFinished: (() -> Void)?

    override init() {
        super.init()
        appleSynthesizer.delegate = self
    }

    // MARK: - Configuration

    func configureElevenLabs(apiKey: String, voiceId: String? = nil) {
        if !apiKey.isEmpty {
            elevenLabsClient = ElevenLabsTTSClient(apiKey: apiKey)
            if let voiceId { elevenLabsVoiceId = voiceId }
            let voice = ElevenLabsVoice.voice(for: elevenLabsVoiceId)
            print("[Speech] ElevenLabs TTS configured (voice: \(voice.name))")
        } else {
            elevenLabsClient = nil
            print("[Speech] No ElevenLabs key — using Apple TTS fallback")
        }
    }

    func setVoice(_ voiceId: String) {
        elevenLabsVoiceId = voiceId
        let voice = ElevenLabsVoice.voice(for: voiceId)
        print("[Speech] Voice changed to: \(voice.name)")
    }

    // MARK: - Authorization

    func requestAuthorization() async -> Bool {
        let status = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
        return status == .authorized
    }

    // MARK: - STT (Apple Speech — on-device)

    func startListening() throws {
        // Stop any current speech first, then wait for audio session to settle
        if isSpeaking {
            stopSpeaking()
            // Give audio session time to transition before reconfiguring
            Thread.sleep(forTimeInterval: 0.15)
        }
        stopListening()

        // Reconfigure audio session for recording
        try? AudioSessionManager.shared.configureForVoiceChat()

        // Reset audio engine to pick up current route (iPhone mic vs Bluetooth)
        audioEngine.reset()

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true

        if speechRecognizer?.supportsOnDeviceRecognition == true {
            request.requiresOnDeviceRecognition = true
        }

        recognitionRequest = request

        var inputNode = audioEngine.inputNode
        // Use the node's ACTUAL output format — this adapts to whatever
        // audio route is active (iPhone mic = 48kHz, Bluetooth HFP = 16kHz)
        var recordingFormat = inputNode.outputFormat(forBus: 0)
        if recordingFormat.channelCount == 0 || recordingFormat.sampleRate == 0 {
            // After playback the route switches (e.g. glasses A2DP → HFP mic) and the old
            // engine's input node stays stuck on the dead route; a fresh engine picks up the new one.
            audioEngine = AVAudioEngine()
            inputNode = audioEngine.inputNode
            recordingFormat = inputNode.outputFormat(forBus: 0)
        }

        // Guard against zero-channel format (happens during route transitions)
        guard recordingFormat.channelCount > 0, recordingFormat.sampleRate > 0 else {
            throw NSError(domain: "SpeechManager", code: -1,
                         userInfo: [NSLocalizedDescriptionKey: "Audio input not ready — try again"])
        }

        let heartbeat = self.heartbeat
        heartbeat.beat() // counts as fresh until the first buffer arrives
        inputNode.installTap(onBus: 0, bufferSize: 4096, format: recordingFormat) { [weak self] buffer, _ in
            heartbeat.beat()
            self?.recognitionRequest?.append(buffer)
        }

        audioEngine.prepare()
        try audioEngine.start()

        listenGeneration += 1
        let generation = listenGeneration
        recognitionTask = speechRecognizer?.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor in
                guard let self, generation == self.listenGeneration else { return }
                if let result {
                    if self.utteranceStartedAt == nil { self.utteranceStartedAt = Date() }
                    self.transcribedText = result.bestTranscription.formattedString
                    self.resetSilenceTimer()
                    if result.isFinal { self.handleFinalResult() }
                }
                if error != nil { self.stopListening() }
            }
        }

        isListening = true
        transcribedText = ""
        utteranceStartedAt = nil
    }

    func stopListening() {
        listenGeneration += 1
        silenceTimer?.invalidate()
        silenceTimer = nil
        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        isListening = false
    }

    private func resetSilenceTimer() {
        silenceTimer?.invalidate()
        silenceTimer = Timer.scheduledTimer(withTimeInterval: pauseThreshold, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.handleSpeechPause() }
        }
    }

    private func handleSpeechPause() {
        let text = transcribedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        stopListening()
        onSpeechPause?(text)
    }

    private func handleFinalResult() {
        let text = transcribedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        stopListening()
        onSpeechPause?(text)
    }

    // MARK: - TTS

    /// Play replies over high-quality Bluetooth audio (A2DP) instead of the voice-call link,
    /// when the phone mic isn't in use (speech is recognized on the glasses).
    var preferHighQualityOutput = false

    /// Bumped by every speak/stop, so a finish or cancel from an older utterance can't mark a
    /// newer one as done (which made the app start listening over a reply).
    private var speechGeneration = 0
    private var currentAppleUtterance: AVSpeechUtterance?

    private func finishedSpeaking(generation: Int) {
        guard generation == speechGeneration else { return }
        isSpeaking = false
        onSpeechFinished?()
    }

    func speak(_ text: String) {
        speechGeneration += 1
        isSpeaking = true
        if preferHighQualityOutput && !isListening {
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, mode: .spokenAudio)
            try? session.setActive(true)
        }

        if let client = elevenLabsClient {
            speakWithElevenLabs(client, text: text)
        } else {
            speakWithApple(text)
        }
    }

    func stopSpeaking() {
        speechGeneration += 1
        currentAppleUtterance = nil
        AudioDataPlayer.shared.stop()
        appleSynthesizer.stopSpeaking(at: .immediate)
        isSpeaking = false
    }

    /// Play TTS audio from a remote URL (used in channel mode where server generates TTS).
    /// If the audio can't be fetched, `fallbackText` is spoken with the phone's voice instead,
    /// so the reply isn't lost; `completion` is then not called (watch `isSpeaking`).
    func playRemoteAudio(url: URL, fallbackText: String? = nil, completion: @escaping () -> Void) {
        speechGeneration += 1
        let generation = speechGeneration
        isSpeaking = true
        func fallBack() {
            guard generation == speechGeneration else { return } // stopped meanwhile
            if let fallbackText, !fallbackText.isEmpty {
                print("[Speech] Speaking the reply with the phone voice instead")
                speakWithApple(fallbackText)
            } else {
                finishedSpeaking(generation: generation)
                completion()
            }
        }
        Task {
            do {
                var request = URLRequest(url: url)
                request.timeoutInterval = 15
                let (data, response) = try await URLSession.shared.data(for: request)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                    print("[Speech] Remote audio fetch failed")
                    fallBack()
                    return
                }
                guard generation == self.speechGeneration else { return } // stopped meanwhile
                print("[Speech] Playing remote audio: \(data.count) bytes from \(url.lastPathComponent)")
                AudioDataPlayer.shared.play(data: data) { [weak self] in
                    Task { @MainActor in
                        self?.finishedSpeaking(generation: generation)
                        print("[Speech] Remote audio playback finished")
                    }
                    completion()
                }
            } catch {
                print("[Speech] Remote audio error: \(error)")
                fallBack()
            }
        }
    }

    private func speakWithElevenLabs(_ client: ElevenLabsTTSClient, text: String) {
        let generation = speechGeneration
        Task {
            do {
                let voiceName = ElevenLabsVoice.voice(for: elevenLabsVoiceId).name
                print("[Speech] ElevenLabs: synthesizing (voice: \(voiceName))...")
                let audioData = try await client.synthesize(text: text, voiceId: elevenLabsVoiceId)
                guard generation == self.speechGeneration else { return } // stopped meanwhile
                print("[Speech] ElevenLabs: received \(audioData.count) bytes, playing...")

                AudioDataPlayer.shared.play(data: audioData) { [weak self] in
                    Task { @MainActor in
                        self?.finishedSpeaking(generation: generation)
                        print("[Speech] ElevenLabs playback finished")
                    }
                }
            } catch {
                print("[Speech] ElevenLabs error: \(error.localizedDescription)")
                print("[Speech] Falling back to Apple TTS...")
                guard generation == self.speechGeneration else { return }
                speakWithApple(text)
            }
        }
    }

    /// Chosen in Settings; nil (or a voice that's no longer installed) = the best downloaded one.
    var appleVoiceId: String?
    /// Multiple of the normal speaking rate ("talk faster" / "slow down").
    var rateMultiplier: Double = 1.0

    private func speakWithApple(_ text: String) {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = appleVoiceId.flatMap(AVSpeechSynthesisVoice.init(identifier:)) ?? Self.bestAppleVoice()
        utterance.rate = min(AVSpeechUtteranceMaximumSpeechRate,
                             max(AVSpeechUtteranceMinimumSpeechRate, AVSpeechUtteranceDefaultSpeechRate * Float(rateMultiplier)))

        currentAppleUtterance = utterance
        appleSynthesizer.speak(utterance)
    }

    /// The best downloaded English voice: Premium, then Enhanced, US English before other English.
    /// Premium voices are downloaded in iOS Settings → Accessibility → Spoken Content → Voices.
    static func bestAppleVoice() -> AVSpeechSynthesisVoice? {
        let english = AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix("en") }
        for quality in [AVSpeechSynthesisVoiceQuality.premium, .enhanced] {
            let matches = english.filter { $0.quality == quality }
            if let voice = matches.first(where: { $0.language == "en-US" }) ?? matches.first {
                return voice
            }
        }
        return AVSpeechSynthesisVoice(language: "en-US")
    }

    func setPauseThreshold(_ threshold: TimeInterval) {
        pauseThreshold = threshold
    }
}

// MARK: - AVSpeechSynthesizerDelegate (Apple TTS fallback)

extension SpeechManager: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in
            // Only the latest utterance ends speech; earlier ones were queued notices.
            guard let current = self.currentAppleUtterance, ObjectIdentifier(current) == id else { return }
            self.currentAppleUtterance = nil
            self.finishedSpeaking(generation: self.speechGeneration)
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        // stopSpeaking() already updated the state; a cancel never ends a newer utterance.
    }
}
