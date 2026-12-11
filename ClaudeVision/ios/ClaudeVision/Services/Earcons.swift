import AVFoundation

/// Short, quiet sounds that say what the app is doing without looking at the phone:
/// listening, sent, reply coming, error, and a soft "still thinking" tick.
///
/// Synthesised once as tiny WAVs and played with AVAudioPlayer through the current route
/// (the glasses when connected). Unlike system sounds they aren't silenced by the ringer switch.
@MainActor
final class Earcons {
    enum Cue: CaseIterable {
        case listening   // rising two notes
        case sent        // two quick bright beeps: question sent
        case reply       // falling two notes
        case error       // two low notes
        case thinking    // very soft tick, repeated while waiting
    }

    static let shared = Earcons()
    var isEnabled = true

    private var sounds: [Cue: Data] = [:]
    private var players: [AVAudioPlayer] = []

    /// Speaks the short "Yeah?" that says the glasses are listening.
    private let synthesizer = AVSpeechSynthesizer()
    private let promptDelegate = PromptDelegate()
    /// True while "Yeah?" is playing: don't start the mic yet, or it hears it.
    private(set) var isPrompting = false
    /// Which "Yeah?" is current: a cancelled earlier one, or its safety timer, must not end a newer one.
    private var promptGeneration = 0

    private init() {
        for cue in Cue.allCases { sounds[cue] = Self.render(cue) }
        synthesizer.delegate = promptDelegate
    }

    /// Says "Yeah?" and calls `done` when it has finished (at once if cues are off).
    func sayListening(done: @escaping @MainActor () -> Void) {
        guard isEnabled else { done(); return }
        promptGeneration += 1
        let generation = promptGeneration
        promptDelegate.onFinish = nil // the cancel of an older prompt mustn't end this one
        synthesizer.stopSpeaking(at: .immediate)
        let utterance = AVSpeechUtterance(string: "Yeah?")
        utterance.voice = SpeechManager.bestAppleVoice()
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 1.1
        // Silence first: a Bluetooth link to the glasses that is idle or switching (mic just
        // closed) drops the first few hundred ms of audio, which was the whole of "Yeah?".
        utterance.preUtteranceDelay = Self.preRoll
        utterance.postUtteranceDelay = 0.05
        isPrompting = true
        let utteranceId = ObjectIdentifier(utterance)
        promptDelegate.onFinish = { [weak self] finished in
            guard finished == utteranceId else { return }
            Task { @MainActor in
                guard let self, self.isPrompting, self.promptGeneration == generation else { return }
                self.isPrompting = false
                done()
            }
        }
        synthesizer.speak(utterance)
        // Safety net: if the synthesizer never reports back, listen anyway. Long enough for the
        // pre-roll plus a slow first load of the voice, so it doesn't cut a late "Yeah?" off.
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard let self, self.isPrompting, self.promptGeneration == generation else { return }
            self.isPrompting = false
            self.promptDelegate.onFinish = nil
            self.synthesizer.stopSpeaking(at: .immediate)
            done()
        }
    }

    func play(_ cue: Cue, retry: Bool = true) {
        guard isEnabled, let data = sounds[cue], let player = try? AVAudioPlayer(data: data) else { return }
        player.volume = cue == .thinking ? 0.25 : (cue == .sent ? 0.7 : 0.5)
        // The session may have been deactivated or interrupted (mic stop, a call, Siri):
        // then play() quietly returns false and the cue is lost.
        try? AVAudioSession.sharedInstance().setActive(true)
        player.prepareToPlay()
        // Keep it alive until it's done; drop finished ones.
        players.removeAll { !$0.isPlaying }
        if player.play() {
            players.append(player)
        } else if retry {
            // Usually the Bluetooth route is mid-switch; try once more when it has settled.
            print("[Earcons] \(cue) didn't start; retrying")
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 300_000_000)
                self?.play(cue, retry: false)
            }
        } else {
            print("[Earcons] \(cue) didn't play")
        }
    }

    // MARK: - Synthesis

    private static let sampleRate = 22_050.0
    /// Silence before each cue. The glasses' Bluetooth link drops the first ~200 ms of audio
    /// when it wakes from idle or switches between the mic (HFP) and playback (A2DP) profiles,
    /// which is exactly when "sent" plays (the mic just closed); the cues are shorter than that.
    private static let preRoll = 0.25

    /// (frequency Hz, duration s) notes with a short gap between them.
    private static func notes(for cue: Cue) -> [(Double, Double)] {
        switch cue {
        case .listening: return [(660, 0.07), (990, 0.09)]
        case .sent: return [(1319, 0.06), (1319, 0.08)] // "got it": two quick bright beeps
        case .reply: return [(880, 0.07), (660, 0.09)]
        case .error: return [(330, 0.1), (262, 0.14)]
        case .thinking: return [(523, 0.04)]
        }
    }

    private static func render(_ cue: Cue) -> Data {
        var samples = [Int16](repeating: 0, count: Int(preRoll * sampleRate))
        let gap = Int(0.03 * sampleRate)
        for (index, (frequency, duration)) in notes(for: cue).enumerated() {
            if index > 0 { samples.append(contentsOf: repeatElement(0, count: gap)) }
            let count = Int(duration * sampleRate)
            let fade = max(1, Int(0.012 * sampleRate)) // soft attack/release: no clicks
            for i in 0..<count {
                let envelope = min(1, Double(i) / Double(fade), Double(count - i) / Double(fade))
                let value = sin(2 * .pi * frequency * Double(i) / sampleRate) * envelope * 0.6
                samples.append(Int16(value * Double(Int16.max)))
            }
        }
        return wav(samples)
    }

    /// 16-bit mono PCM WAV.
    private static func wav(_ samples: [Int16]) -> Data {
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        let byteCount = UInt32(samples.count * 2)
        data.append(contentsOf: Array("RIFF".utf8)); append(UInt32(36) + byteCount)
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8)); append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
        append(UInt32(sampleRate)); append(UInt32(sampleRate * 2)); append(UInt16(2)); append(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); append(byteCount)
        for sample in samples { append(sample) }
        return data
    }
}

/// Reports when the spoken "Yeah?" finishes (or is cut off).
private final class PromptDelegate: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    /// Called with the utterance that finished or was cut off.
    var onFinish: ((ObjectIdentifier) -> Void)?

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        onFinish?(ObjectIdentifier(utterance))
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        onFinish?(ObjectIdentifier(utterance))
    }
}
