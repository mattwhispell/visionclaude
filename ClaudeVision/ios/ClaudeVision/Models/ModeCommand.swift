import Foundation

/// "Switch to mechanic mode", "plumber mode", "normal mode": changes the mode by voice, on the
/// phone. The word "mode" is required, so ordinary questions about plumbing aren't commands.
enum ModeCommand {
    private static let prefixes: [[String]] = [
        ["switch", "to"], ["switch", "into"], ["change", "to"], ["go", "to"], ["go", "into"], ["use"],
        ["turn", "on"], ["enable"], ["start"], ["enter"], ["set"], ["put", "me", "in"],
    ]

    /// Extra spoken names for built-in modes (by id).
    private static let extraNames: [String: [String]] = [
        "general": ["normal", "default", "regular", "standard"],
        "hvac": ["h v a c", "heating", "air conditioning"],
        "qr_scanner": ["q r", "qr", "qr code", "scanner", "barcode"],
        "safety_inspector": ["safety inspector", "inspector", "inspection"],
        "document_reader": ["document", "reading", "reader", "document reader"],
        "electrician": ["electrical", "electric"],
        "plumber": ["plumbing"],
    ]

    /// The mode an utterance asks for, or nil.
    static func parse(_ text: String, modes: [VisionMode]) -> VisionMode? {
        var words = HostRouting.normalize(text).split(separator: " ").map(String.init)
        guard words.last == "mode" else { return nil }
        words.removeLast()
        for prefix in prefixes where words.starts(with: prefix) {
            words.removeFirst(prefix.count)
            break
        }
        while let first = words.first, ["the", "a", "my"].contains(first) { words.removeFirst() }
        let name = words.joined(separator: " ")
        guard !name.isEmpty else { return nil }
        return modes.first { mode in
            let names = [HostRouting.normalize(mode.name)] + (extraNames[mode.id] ?? [])
            return names.contains(name)
        }
    }
}
