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
        case sent        // one soft high note
        case reply       // falling two notes
        case error       // two low notes
        case thinking    // very soft tick, repeated while waiting
    }

    static let shared = Earcons()
    var isEnabled = true

    private var sounds: [Cue: Data] = [:]
    private var players: [AVAudioPlayer] = []

    private init() {
        for cue in Cue.allCases { sounds[cue] = Self.render(cue) }
    }

    func play(_ cue: Cue) {
        guard isEnabled, let data = sounds[cue], let player = try? AVAudioPlayer(data: data) else { return }
        player.volume = cue == .thinking ? 0.25 : 0.5
        player.prepareToPlay()
        player.play()
        // Keep it alive until it's done; drop finished ones.
        players.removeAll { !$0.isPlaying }
        players.append(player)
    }

    // MARK: - Synthesis

    private static let sampleRate = 22_050.0

    /// (frequency Hz, duration s) notes with a short gap between them.
    private static func notes(for cue: Cue) -> [(Double, Double)] {
        switch cue {
        case .listening: return [(660, 0.07), (990, 0.09)]
        case .sent: return [(1175, 0.06)]
        case .reply: return [(880, 0.07), (660, 0.09)]
        case .error: return [(330, 0.1), (262, 0.14)]
        case .thinking: return [(523, 0.04)]
        }
    }

    private static func render(_ cue: Cue) -> Data {
        var samples: [Int16] = []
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
