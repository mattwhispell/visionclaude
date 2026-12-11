import Foundation

/// A spoken instruction about hosts, handled on the phone and never sent to Claude.
enum HostCommand: Equatable {
    /// "switch to the laptop": make it the current host.
    case switchTo(UUID)
    /// "on the laptop, run the tests" / "ask the PC what changed": just this question, to that host.
    case ask(UUID, String)
    /// "no, the PC": send the last question again, to that host.
    case resendLast(UUID)
    /// "which computer am I on?": say the current host and which ones are online.
    case status
}

/// Why a question went to the host it did.
enum RouteReason: String, Equatable {
    case explicit   // the question named a host
    case followUp   // continues the last exchange
    case context    // matches what that host has been working on
    case current    // the host picked by "switch to …" (or the last one used)
    case fallback   // the default host, or the first one online
}

struct RouteDecision: Equatable {
    var hostId: UUID
    var reason: RouteReason
    /// Project folder that matched (for `.context`), sent along so Claude knows where to look.
    var projectPath: String?
}

/// Pure functions for host commands and routing, kept free of app state so they can be unit tested.
enum HostRouting {

    // MARK: - Normalising speech

    /// Lowercase, punctuation to spaces, single spaces. "On the P.C., run it!" → "on the p c run it".
    static func normalize(_ text: String) -> String {
        let lowered = text.lowercased()
        var out = ""
        for scalar in lowered.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) || scalar == "'" {
                out.unicodeScalars.append(scalar)
            } else {
                out.append(" ")
            }
        }
        return out.split(separator: " ").joined(separator: " ")
    }

    /// Ways speech recognition writes a host's name. Matching is on normalised text.
    static func aliases(for name: String) -> [String] {
        let base = normalize(name)
        guard !base.isEmpty else { return [] }
        var result: Set<String> = [base]
        let squashed = base.replacingOccurrences(of: " ", with: "")
        result.insert(squashed)
        result.insert(base + "s")
        // Short names are often spelled out: "pc" → "p c".
        if squashed.count <= 3, squashed.allSatisfy({ $0.isLetter }) {
            result.insert(squashed.map(String.init).joined(separator: " "))
        }
        for (key, extra) in commonMishearings where key == squashed || key == base {
            result.formUnion(extra)
        }
        return result.sorted { $0.count > $1.count } // longest first, so "lap top" beats "lap"
    }

    private static let commonMishearings: [String: [String]] = [
        "pc": ["peace", "piece", "pieces", "p see", "pee see", "bc", "pcs"],
        "laptop": ["lap top", "laptops", "lab top", "lap dog"],
        "desktop": ["desk top", "desktops"],
        "mac": ["mack", "max", "mak", "macbook", "mac book"],
        "macbook": ["mac book", "macbooks"],
        "beast": ["the beast", "beasts", "feast"],
        "server": ["servers", "surfer"],
        "work": ["works", "work computer"],
        "home": ["home computer"],
    ]

    /// Finds which host a phrase names. `phrase` must already be normalised.
    static func host(named phrase: String, in hosts: [HostConfig]) -> HostConfig? {
        let cleaned = strippingArticles(phrase)
        for host in hosts {
            if aliases(for: host.name).contains(cleaned) { return host }
        }
        // Also accept the host's address ("100.84.175.4" is unlikely to be spoken, but "beast" is).
        for host in hosts {
            let addr = normalize(host.host.split(separator: ".").first.map(String.init) ?? host.host)
            if !addr.isEmpty, addr == cleaned { return host }
        }
        return nil
    }

    private static func strippingArticles(_ phrase: String) -> String {
        var words = phrase.split(separator: " ").map(String.init)
        while let first = words.first, ["the", "my", "a", "our"].contains(first) { words.removeFirst() }
        while let last = words.last, ["please", "computer", "machine"].contains(last), words.count > 1 { words.removeLast() }
        return words.joined(separator: " ")
    }

    // MARK: - Commands

    /// Recognises host commands. Returns nil for ordinary questions.
    ///
    /// - "switch to the laptop", "use the PC", "change to laptop" → `.switchTo`
    /// - "on the laptop, …", "ask the PC …", "tell the laptop to …", "laptop: …" → `.ask`
    /// - "no, the PC", "no, ask the laptop", "no on the PC" → `.resendLast`
    static func parseCommand(_ text: String, hosts: [HostConfig]) -> HostCommand? {
        guard !hosts.isEmpty else { return nil }
        let words = normalize(text).split(separator: " ").map(String.init)
        guard !words.isEmpty else { return nil }
        if statusPhrases.contains(words.joined(separator: " ")) { return .status }

        // Try every split "<verb phrase> <host name> <rest>" with host names up to 3 words long.
        func hostAt(_ start: Int) -> (HostConfig, Int)? {
            var best: (HostConfig, Int)?
            for length in 1...4 where start + length <= words.count {
                let phrase = words[start..<(start + length)].joined(separator: " ")
                if let host = host(named: phrase, in: hosts) { best = (host, start + length) }
            }
            return best
        }
        func rest(from index: Int) -> String {
            var tail = Array(words[min(index, words.count)...])
            if tail.first == "to" { tail.removeFirst() }
            return tail.joined(separator: " ")
        }
        /// The tail of the original text after the matched words, keeping the user's punctuation
        /// and capitalisation for Claude.
        func originalRest(from index: Int) -> String {
            let tailWordCount = words.count - index
            guard tailWordCount > 0 else { return "" }
            let original = text.split(whereSeparator: { $0 == " " })
            var tail = original.suffix(tailWordCount).joined(separator: " ")
            // Normalised words and original words can differ in count ("P.C." → "p c").
            if normalize(tail) != words.suffix(tailWordCount).joined(separator: " ") { tail = rest(from: index) }
            tail = tail.trimmingCharacters(in: CharacterSet(charactersIn: " ,:;-"))
            if tail.lowercased().hasPrefix("to ") { tail = String(tail.dropFirst(3)) }
            return tail
        }

        // "no, the PC" / "no ask the PC" / "no on the laptop" / "no I meant the laptop"
        if words[0] == "no" || words[0] == "nope" {
            var i = 1
            while i < words.count, ["i", "meant", "mean", "ask", "on", "use", "try", "send", "it", "to"].contains(words[i]) { i += 1 }
            if let (host, end) = hostAt(i), end == words.count || (end == words.count - 1 && words[end] == "please") {
                return .resendLast(host.id)
            }
        }

        // "switch to the laptop" / "use the pc" / "change over to laptop" / "go to the pc"
        let switchPrefixes: [[String]] = [
            ["switch", "to"], ["switch", "over", "to"], ["change", "to"], ["change", "over", "to"],
            ["go", "to"], ["use"], ["switch", "back", "to"], ["talk", "to"],
        ]
        for prefix in switchPrefixes where words.starts(with: prefix) {
            if let (host, end) = hostAt(prefix.count), end == words.count || (end == words.count - 1 && words[end] == "please") {
                return .switchTo(host.id)
            }
        }

        // "on the laptop, …" / "ask the pc …" / "tell the laptop to …" / "over on the pc …"
        let askPrefixes: [[String]] = [["on"], ["ask"], ["tell"], ["over", "on"], ["hey"], ["using"]]
        for prefix in askPrefixes where words.starts(with: prefix) {
            if let (host, end) = hostAt(prefix.count) {
                let question = originalRest(from: end)
                if !question.isEmpty { return .ask(host.id, question) }
                if prefix == ["ask"] || prefix == ["hey"] { return .switchTo(host.id) }
            }
        }

        // "laptop: run the tests" (host name first, then a pause)
        if let colon = text.firstIndex(where: { $0 == ":" || $0 == "," }) {
            let head = normalize(String(text[..<colon]))
            if let host = host(named: head, in: hosts) {
                let question = String(text[text.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                if !question.isEmpty { return .ask(host.id, question) }
            }
        }
        return nil
    }

    /// Whole utterances that ask which computer is listening (normalised).
    static let statusPhrases: Set<String> = [
        "which computer", "which computer am i on", "which computer am i using", "which computer is this",
        "what computer am i on", "what computer am i talking to", "which computer am i talking to",
        "who am i talking to", "who am i talking with", "where am i connected", "what am i connected to",
        "which host", "which host am i on", "what host am i on", "connection status", "are you connected",
        "is the pc online", "is the laptop online", "what's online", "whats online", "which computers are online",
    ]

    /// The sentence for `.status`.
    static func statusSentence(current: HostConfig?, hosts: [HostConfig], online: Set<UUID>) -> String {
        guard let current else { return "No computer is set up yet." }
        let others = hosts.filter { $0.id != current.id }
        var sentence = online.contains(current.id)
            ? "You're talking to \(current.spokenName)."
            : "You're set to \(current.spokenName), but it's offline."
        let up = others.filter { online.contains($0.id) }.map(\.spokenName)
        let down = others.filter { !online.contains($0.id) }.map(\.spokenName)
        if !up.isEmpty { sentence += " \(list(up)) \(up.count == 1 ? "is" : "are") online too." }
        if !down.isEmpty { sentence += " \(list(down)) \(down.count == 1 ? "is" : "are") offline." }
        return sentence
    }

    private static func list(_ names: [String]) -> String {
        names.count <= 1 ? (names.first ?? "") : names.dropLast().joined(separator: ", ") + " and " + names.last!
    }

    // MARK: - Routing unlabelled questions

    /// The one host a question names anywhere in it ("switch to the laptop and fix that",
    /// "why is the PC slow"), or nil if it names none or more than one.
    /// Only the plain name and its spellings count here, not the loose mishearings
    /// ("peace", "max", "work"), which are too common in ordinary sentences.
    static func mentionedHost(in question: String, hosts: [HostConfig]) -> HostConfig? {
        let padded = " " + normalize(question) + " "
        let named = hosts.filter { host in
            strictAliases(for: host.name).contains { padded.contains(" \($0) ") }
        }
        let ids = Set(named.map(\.id))
        return ids.count == 1 ? named[0] : nil
    }

    private static func strictAliases(for name: String) -> [String] {
        let base = normalize(name)
        guard !base.isEmpty else { return [] }
        let squashed = base.replacingOccurrences(of: " ", with: "")
        var result: Set<String> = [base, squashed, base + "s", squashed + "s"]
        if squashed.count <= 3, squashed.allSatisfy({ $0.isLetter }) {
            result.insert(squashed.map(String.init).joined(separator: " "))
        }
        // Split spellings like "lap top" are safe; single-word mishearings are not.
        for (key, extra) in commonMishearings where key == squashed || key == base {
            result.formUnion(extra.filter { $0.contains(" ") && $0.replacingOccurrences(of: " ", with: "") == squashed })
        }
        return Array(result)
    }

    /// Phrases that continue the previous exchange, so the question should go where the last one went.
    static let followUpCues: [String] = [
        // Not "this": "what's this?" is about what the camera sees, not the last exchange.
        "that", "it", "keep going", "continue", "go on", "again", "also", "too", "same",
        "what about", "and then", "do it", "try again", "undo", "redo", "the last", "you just", "your last",
    ]

    static func isFollowUp(_ question: String) -> Bool {
        let words = " " + normalize(question) + " "
        return followUpCues.contains { words.contains(" \($0) ") }
    }

    /// Words worth comparing between a question and a host's activity note.
    static func keywords(_ text: String) -> Set<String> {
        let separated = text.replacingOccurrences(of: "([a-z])([A-Z])", with: "$1 $2", options: .regularExpression)
        let words = normalize(separated).split(separator: " ").map(String.init)
        return Set(words.filter { $0.count >= 3 && !stopWords.contains($0) && !$0.allSatisfy(\.isNumber) })
    }

    private static let stopWords: Set<String> = [
        "the", "and", "for", "you", "your", "with", "what", "whats", "that", "this", "can", "could", "would",
        "should", "please", "about", "from", "into", "have", "has", "had", "are", "was", "were", "will",
        "just", "how", "why", "when", "where", "which", "who", "does", "did", "doing", "done", "make",
        "get", "got", "let", "lets", "tell", "show", "give", "need", "want", "like", "some", "any", "all",
        "there", "here", "them", "they", "then", "than", "now", "out", "use", "using", "file", "files",
        "users", "user", "desktop", "documents", "code", "src", "app", "new", "one", "too", "also",
        "hey", "claude", "okay", "yeah", "yes", "not", "don't", "its", "it's", "i'm", "look", "see",
    ]

    /// Keywords from a host's note: project folder names, edited file names, recent prompts.
    static func keywords(for context: HostContext) -> Set<String> {
        var result = Set<String>()
        for project in context.projects ?? [] { result.formUnion(keywords(project.path)) }
        for file in context.files ?? [] { result.formUnion(keywords(file.path)) }
        for prompt in context.prompts ?? [] { result.formUnion(keywords(prompt.text)) }
        return result
    }

    /// The project in a note that best matches a question (most shared keywords, most recent first).
    static func bestProject(for question: String, in context: HostContext) -> String? {
        let asked = keywords(question)
        var best: (String, Int)?
        for project in context.projects ?? [] {
            var words = keywords(project.path)
            for file in context.files ?? [] where file.path.hasPrefix(project.path) { words.formUnion(keywords(file.path)) }
            for prompt in context.prompts ?? [] where prompt.cwd == project.path { words.formUnion(keywords(prompt.text)) }
            let score = asked.intersection(words).count
            if score > 0, score > (best?.1 ?? 0) { best = (project.path, score) }
        }
        return best?.0 ?? context.projects?.first?.path
    }

    /// Where an unlabelled question goes, in this order:
    /// 0. a question that names exactly one host ("…on the laptop…") goes to it, online or not;
    /// 1. a follow-up (asked within `followUpWindow` of the last question, or with words like
    ///    "that", "it", "keep going") goes to the host that got the last question;
    /// 2. a clear keyword match with one host's recent activity goes to that host, unless the
    ///    user picked the current host themselves (`currentChosen`: "switch to …" or the host
    ///    chip), which beats guessing from activity;
    /// 3. otherwise the current host, then the default, then the first online host.
    /// Hosts that are offline are skipped at every step.
    static func route(
        question: String,
        hosts: [HostConfig],
        online: Set<UUID>,
        contexts: [UUID: HostContext],
        lastHostId: UUID?,
        lastAskedAt: Date?,
        currentHostId: UUID?,
        currentChosen: Bool = false,
        defaultHostId: UUID?,
        now: Date = Date(),
        followUpWindow: TimeInterval = 600
    ) -> RouteDecision? {
        // 0. Named host: the user said which computer, so use it (an offline one fails visibly).
        if let named = mentionedHost(in: question, hosts: hosts) {
            return RouteDecision(hostId: named.id, reason: .explicit)
        }

        let available = hosts.filter { online.contains($0.id) }
        guard !available.isEmpty else {
            // Nothing online: keep the user's choice so the send fails visibly on the right host.
            if let id = currentHostId ?? defaultHostId ?? hosts.first?.id { return RouteDecision(hostId: id, reason: .fallback) }
            return nil
        }
        func isAvailable(_ id: UUID?) -> Bool { id.map { online.contains($0) } ?? false }

        // 1. Follow-up
        if let last = lastHostId, isAvailable(last) {
            let recent = lastAskedAt.map { now.timeIntervalSince($0) < followUpWindow } ?? false
            if recent || isFollowUp(question) { return RouteDecision(hostId: last, reason: .followUp) }
        }

        // 2. Activity match (only meaningful with more than one host to choose from, and never
        //    over a host the user picked: "switch to the PC" must stick).
        let pickedByUser = currentChosen && isAvailable(currentHostId)
        if available.count > 1, !pickedByUser {
            let asked = keywords(question)
            let scored = available.map { host -> (HostConfig, Int) in
                let note = (contexts[host.id] ?? .empty).recent(now: now)
                return (host, asked.intersection(keywords(for: note)).count)
            }.sorted { $0.1 > $1.1 }
            if let top = scored.first, top.1 > 0 {
                let second = scored.count > 1 ? scored[1].1 : 0
                // A clear winner: nobody else matched, or it matched at least twice as much.
                if second == 0 || top.1 >= second * 2 {
                    let project = bestProject(for: question, in: (contexts[top.0.id] ?? .empty).recent(now: now))
                    return RouteDecision(hostId: top.0.id, reason: .context, projectPath: project)
                }
            }
        }

        // 3. Current, default, first online
        if isAvailable(currentHostId), let id = currentHostId { return RouteDecision(hostId: id, reason: .current) }
        if isAvailable(defaultHostId), let id = defaultHostId { return RouteDecision(hostId: id, reason: .fallback) }
        return RouteDecision(hostId: available[0].id, reason: .fallback)
    }
}
