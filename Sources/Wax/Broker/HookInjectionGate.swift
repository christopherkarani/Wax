import Foundation

/// Decides which recalled memories a context hook (session prime, prompt
/// prefetch) may inject.
///
/// A hook adds text to every session whether or not it helps, so the bar is
/// "clearly about what is being worked on", not "the best of what recall
/// returned". Recall always returns its top hits; without this gate the same
/// handful of old constraints and capture lines were injected into almost
/// every session. Injecting nothing is the right answer when nothing matches.
///
/// Relevance is scored locally from term overlap between the topic (prompt,
/// handoff, branch) and the memory, so the gate does not depend on the
/// broker's score scale, which differs between text and hybrid recall.
/// Identifiers, file paths and quoted strings (error messages) weigh more
/// than ordinary words.
package enum HookInjectionGate {
    /// Memories older than this need a stronger match and are flagged for
    /// the agent to check against the code before relying on them.
    package static let oldAfterDays = 60

    /// Text written by Wax's own capture hooks. It records that a session
    /// happened, not anything learned, so it is never worth injecting.
    package static let boilerplateMarkers: [String] = [
        "captured automatically by wax hooks",
    ]

    package enum DropReason: String, Sendable, CaseIterable, Equatable {
        /// Wax capture boilerplate ("session ended ... Captured automatically").
        case boilerplate
        /// Working or ephemeral memory: another session's scratch state.
        case notDurable = "not_durable"
        /// No clear overlap with the current topic, or no topic at all.
        case irrelevant
        /// Older than ``oldAfterDays`` without a strong enough match.
        case old
        /// Already injected earlier in this host session.
        case seen
    }

    package struct Candidate: Sendable, Equatable {
        package var text: String
        package var memoryType: String
        package var durability: String?
        package var createdAtMs: Int64
        package var files: [String]

        package init(
            text: String,
            memoryType: String,
            durability: String? = nil,
            createdAtMs: Int64 = 0,
            files: [String] = []
        ) {
            self.text = text
            self.memoryType = memoryType
            self.durability = durability
            self.createdAtMs = createdAtMs
            self.files = files
        }
    }

    package enum Verdict: Sendable, Equatable {
        case keep(relevance: Double, old: Bool)
        case drop(DropReason)

        package var isKept: Bool {
            if case .keep = self { return true }
            return false
        }
    }

    // MARK: - Topic

    /// What the current work is about, distilled from prompt text, a handoff
    /// or a branch name.
    package struct Topic: Sendable, Equatable {
        /// Stemmed ordinary words (stopwords and project names removed).
        package var words: Set<String>
        /// Lowercased identifiers, file names and path components.
        package var strong: Set<String>
        /// Lowercased, whitespace-collapsed quoted spans (error strings).
        package var phrases: Set<String>

        package init(words: Set<String> = [], strong: Set<String> = [], phrases: Set<String> = []) {
            self.words = words
            self.strong = strong
            self.phrases = phrases
        }

        package var isEmpty: Bool {
            words.isEmpty && strong.isEmpty && phrases.isEmpty
        }

        /// Topic of free text such as a prompt or a handoff. `ignoring`
        /// names (the project, the repo) appear in nearly every memory of a
        /// project, so they carry no signal and are dropped.
        package init(text: String, ignoring: [String?] = []) {
            let ignored = HookInjectionGate.ignoredTerms(ignoring)
            let features = HookInjectionGate.features(of: text)
            self.words = features.words.subtracting(ignored)
            self.strong = features.strong.subtracting(ignored)
            self.phrases = features.phrases
        }

        /// Topic of a git branch name. Branch prefixes and the generic words
        /// tools put in branch names say nothing about the work.
        package init(branch: String?, ignoring: [String?] = []) {
            guard let branch, !branch.isEmpty else {
                self.init()
                return
            }
            let ignored = HookInjectionGate.ignoredTerms(ignoring)
            let spaced = branch.map { character -> Character in
                character.isLetter || character.isNumber ? character : " "
            }
            let words = String(spaced)
                .split(separator: " ")
                .map { $0.lowercased() }
                .filter { word in
                    word.count >= 3
                        && !HookInjectionGate.branchNoise.contains(word)
                        && !HookInjectionGate.stopwords.contains(word)
                        // Random suffixes (e.g. "mllxwq") have no vowel run
                        // that makes them a word; they match nothing useful.
                        && word.contains(where: { "aeiouy".contains($0) })
                }
                .map(HookInjectionGate.stem)
            self.init(words: Set(words).subtracting(ignored))
        }

        package func union(_ other: Topic) -> Topic {
            Topic(
                words: words.union(other.words),
                strong: strong.union(other.strong),
                phrases: phrases.union(other.phrases)
            )
        }
    }

    // MARK: - Scoring

    package struct Match: Sendable, Equatable {
        package var sharedWords: Int
        package var sharedStrong: Int
        package var sharedPhrases: Int
        /// Words the comparison could have matched on: the smaller of the
        /// topic's and the memory's vocabularies.
        package var comparableWords: Int

        package var score: Double {
            Double(sharedWords) + 3 * Double(sharedStrong) + 4 * Double(sharedPhrases)
        }

        /// Ordinary words that must overlap when no identifier, path or
        /// quoted string does: two, or a quarter of the comparable vocabulary
        /// for long texts, so chance overlap between two long texts does not
        /// pass. A one-word topic needs its one word.
        package var requiredWords: Int {
            let scaled = Int((Double(comparableWords) * 0.25).rounded(.up))
            return max(1, min(max(2, scaled), comparableWords))
        }

        package var passes: Bool {
            sharedStrong + sharedPhrases >= 1 || (comparableWords > 0 && sharedWords >= requiredWords)
        }

        /// Bar for a memory older than ``HookInjectionGate/oldAfterDays``:
        /// an identifier plus a word, two identifiers, or twice the words.
        package var passesForOldMemory: Bool {
            let strongHits = sharedStrong + sharedPhrases
            if strongHits >= 2 { return true }
            if strongHits >= 1, sharedWords >= 1 { return true }
            return comparableWords > 0 && sharedWords >= max(2, requiredWords * 2)
        }
    }

    package static func match(_ topic: Topic, text: String, files: [String] = []) -> Match {
        let memory = features(of: text + "\n" + files.joined(separator: "\n"))
        let loweredText = collapseWhitespace(text.lowercased())
        let memoryTokens = memory.words.union(memory.strong).union(memory.rawTokens)
        let sharedWords = topic.words.intersection(memory.words).count
        let sharedStrong = topic.strong.filter { token in
            if memoryTokens.contains(token) { return true }
            // Paths and dotted names: a substring hit counts, so
            // "Sources/WaxCLI/Foo.swift" in the prompt matches a memory that
            // names "WaxCLI/Foo.swift" or the reverse.
            if token.contains("/") || token.contains(".") {
                return loweredText.contains(token)
                    || memory.strong.contains(where: { $0.contains(token) || token.hasSuffix($0) && $0.count >= 6 })
            }
            return false
        }.count
        let sharedPhrases = topic.phrases.filter { loweredText.contains($0) }.count
        return Match(
            sharedWords: sharedWords,
            sharedStrong: sharedStrong,
            sharedPhrases: sharedPhrases,
            comparableWords: min(topic.words.count, memory.words.count)
        )
    }

    // MARK: - Verdict

    /// Whether `candidate` may be injected for `topic`.
    ///
    /// Locked memories were pinned on purpose and skip the relevance and age
    /// checks; boilerplate never passes. With an empty topic only locked
    /// memories pass.
    package static func evaluate(
        _ candidate: Candidate,
        topic: Topic,
        nowMs: Int64
    ) -> Verdict {
        if isBoilerplate(candidate.text) {
            return .drop(.boilerplate)
        }
        let durability = candidate.durability?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if durability == MemoryDurability.locked.rawValue {
            return .keep(relevance: .infinity, old: false)
        }
        if durability == MemoryDurability.working.rawValue || durability == MemoryDurability.ephemeral.rawValue {
            return .drop(.notDurable)
        }
        guard !topic.isEmpty else {
            return .drop(.irrelevant)
        }
        let result = match(topic, text: candidate.text, files: candidate.files)
        guard result.passes else {
            return .drop(.irrelevant)
        }
        let old = isOld(createdAtMs: candidate.createdAtMs, nowMs: nowMs)
        if old, !result.passesForOldMemory {
            return .drop(.old)
        }
        return .keep(relevance: result.score, old: old)
    }

    package static func isBoilerplate(_ text: String) -> Bool {
        let lowered = text.lowercased()
        return boilerplateMarkers.contains { lowered.contains($0) }
    }

    /// Unknown timestamps (0) are not old: there is nothing to decay from.
    package static func isOld(createdAtMs: Int64, nowMs: Int64) -> Bool {
        guard createdAtMs > 0, nowMs > createdAtMs else { return false }
        let days = (nowMs - createdAtMs) / (1000 * 60 * 60 * 24)
        return days > Int64(oldAfterDays)
    }

    // MARK: - Features

    package struct Features: Sendable, Equatable {
        package var words: Set<String>
        package var strong: Set<String>
        package var phrases: Set<String>
        /// Every lowercased token, unstemmed, so an identifier in the topic
        /// matches the same word written plainly in a memory.
        package var rawTokens: Set<String>
    }

    package static func features(of text: String) -> Features {
        var words = Set<String>()
        var strong = Set<String>()
        var rawTokens = Set<String>()

        // Whitespace-separated chunks keep paths, dotted names and
        // snake_case intact for the strong lane.
        for chunk in text.split(whereSeparator: { $0.isWhitespace }) {
            let trimmed = String(chunk).trimmingCharacters(in: chunkEdgeCharacters)
            guard !trimmed.isEmpty else { continue }
            if looksLikePath(trimmed) {
                let lowered = trimmed.lowercased()
                strong.insert(lowered)
                for component in lowered.split(whereSeparator: { $0 == "/" || $0 == "\\" }) {
                    let part = String(component)
                    guard part.count >= 3, part != "..", !pathNoise.contains(part) else { continue }
                    strong.insert(part)
                    if let dot = part.lastIndex(of: "."), dot != part.startIndex {
                        let stemPart = String(part[..<dot])
                        if stemPart.count >= 3 { strong.insert(stemPart) }
                    }
                }
            }
            for token in identifierTokens(trimmed) {
                let lowered = token.lowercased()
                rawTokens.insert(lowered)
                if isStrongIdentifier(token) {
                    strong.insert(lowered)
                }
                for piece in lowered.split(separator: "_") where piece.count >= 3 {
                    let word = String(piece)
                    rawTokens.insert(word)
                    guard !stopwords.contains(word),
                          !fileExtensions.contains(word),
                          !pathNoise.contains(word),
                          word.contains(where: \.isLetter)
                    else { continue }
                    words.insert(stem(word))
                }
            }
        }
        return Features(words: words, strong: strong, phrases: quotedPhrases(in: text), rawTokens: rawTokens)
    }

    /// Light suffix stripping so "locks"/"locked"/"locking" meet "lock".
    package static func stem(_ word: String) -> String {
        var value = word
        if value.count > 5, value.hasSuffix("ing") {
            value.removeLast(3)
        } else if value.count > 4, value.hasSuffix("ed") {
            value.removeLast(2)
        } else if value.count > 4, value.hasSuffix("ies") {
            value.removeLast(3)
            value += "y"
        } else if value.count > 3, value.hasSuffix("s"), !value.hasSuffix("ss"), !value.hasSuffix("us") {
            value.removeLast()
        }
        return value
    }

    private static func identifierTokens(_ chunk: String) -> [String] {
        chunk
            .split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "_") })
            .map(String.init)
            .filter { !$0.isEmpty }
    }

    /// camelCase / PascalCase with an inner capital, snake_case, letters
    /// mixed with digits ("pipe2", "E404"), or an all-caps name of 3+.
    private static func isStrongIdentifier(_ token: String) -> Bool {
        guard token.count >= 3, token.contains(where: \.isLetter) else { return false }
        if token.contains("_") { return token.split(separator: "_").count >= 2 }
        if token.contains(where: \.isNumber) { return true }
        let characters = Array(token)
        if characters.dropFirst().contains(where: \.isUppercase), characters.contains(where: \.isLowercase) {
            return true
        }
        if characters.allSatisfy({ $0.isUppercase || $0.isNumber }), token.count >= 3 {
            return !uppercaseNoise.contains(token)
        }
        return false
    }

    private static func looksLikePath(_ chunk: String) -> Bool {
        guard chunk.count >= 4, chunk.contains(where: \.isLetter) else { return false }
        if chunk.contains("://") { return false }
        if chunk.contains("/") || chunk.contains("\\") { return true }
        guard let dot = chunk.lastIndex(of: "."), dot != chunk.startIndex else { return false }
        let ext = chunk[chunk.index(after: dot)...].lowercased()
        return fileExtensions.contains(ext)
    }

    private static func quotedPhrases(in text: String) -> Set<String> {
        var phrases = Set<String>()
        for delimiter in ["\"", "`", "\u{201C}"] {
            let closing = delimiter == "\u{201C}" ? "\u{201D}" : delimiter
            var remainder = Substring(text)
            while let open = remainder.range(of: delimiter) {
                let after = remainder[open.upperBound...]
                guard let close = after.range(of: closing) else { break }
                let inner = collapseWhitespace(String(after[..<close.lowerBound]).lowercased())
                if inner.count >= 6, inner.count <= 160, inner.contains(" ") || inner.contains(where: { !$0.isLetter }) {
                    phrases.insert(inner)
                }
                remainder = after[close.upperBound...]
            }
        }
        return phrases
    }

    private static func collapseWhitespace(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    static func ignoredTerms(_ names: [String?]) -> Set<String> {
        var ignored = Set<String>()
        for name in names.compactMap({ $0 }) {
            let lowered = name.lowercased()
            guard !lowered.isEmpty else { continue }
            ignored.insert(lowered)
            for token in identifierTokens(lowered) {
                ignored.insert(token)
                ignored.insert(stem(token))
                for piece in token.split(separator: "_") {
                    ignored.insert(String(piece))
                    ignored.insert(stem(String(piece)))
                }
            }
        }
        return ignored
    }

    private static let chunkEdgeCharacters = CharacterSet(charactersIn: "\"'`()[]{}<>,;:!?*").union(.whitespaces)

    private static let fileExtensions: Set<String> = [
        "swift", "py", "ts", "tsx", "js", "jsx", "mjs", "json", "md", "yml", "yaml", "sh", "rs", "go",
        "c", "h", "m", "mm", "cpp", "hpp", "toml", "plist", "metal", "kt", "java", "rb", "sql", "lock",
    ]

    private static let pathNoise: Set<String> = [
        "src", "sources", "tests", "test", "lib", "bin", "usr", "tmp", "users", "home", "var", "private",
        "local", "share", "resources", "scripts",
    ]

    private static let uppercaseNoise: Set<String> = [
        "THE", "AND", "FOR", "NOT", "BUT", "YOU", "ARE", "TODO", "FIXME", "NOTE", "API", "CLI", "URL",
        "JSON", "HTTP", "HTTPS", "PR", "CI", "OK", "IMPORTANT", "MUST", "NEVER", "ALWAYS",
    ]

    static let branchNoise: Set<String> = [
        "claude", "codex", "cursor", "grok", "feature", "feat", "fix", "bugfix", "hotfix", "chore", "wip",
        "thread", "project", "main", "master", "develop", "dev", "release", "head", "branch", "patch",
        "refactor", "docs", "test", "tests", "update", "users",
    ]

    /// English function words plus words that appear in nearly every coding
    /// prompt or memory, so they say nothing about the topic.
    static let stopwords: Set<String> = [
        "the", "and", "for", "are", "but", "not", "you", "all", "any", "can", "had", "her", "was", "one",
        "our", "out", "has", "have", "him", "his", "how", "its", "may", "new", "now", "old", "see", "two",
        "way", "who", "did", "does", "doing", "done", "get", "got", "let", "lets", "put", "say", "she", "too",
        "use", "used", "uses", "using", "that", "this", "with", "from", "they", "them", "then", "than",
        "there", "their", "here", "what", "when", "where", "which", "while", "why", "will", "would",
        "should", "could", "shall", "must", "might", "been", "being", "were", "into", "onto", "over",
        "under", "about", "after", "before", "again", "also", "just", "only", "very", "really", "more",
        "most", "much", "many", "some", "such", "each", "every", "other", "same", "both", "either",
        "neither", "own", "off", "per", "via", "etc", "yes", "okay", "please", "thanks", "thank",
        "make", "makes", "made", "making", "need", "needs", "want", "wants", "like", "look", "looks",
        "check", "fix", "fixes", "fixed", "add", "adds", "added", "run", "runs", "ran", "still",
        "know", "think", "try", "going", "sure", "help", "thing", "things", "something", "anything",
        "everything", "nothing", "stuff", "work", "works", "worked", "working", "code", "file", "files",
        "change", "changes", "changed", "update", "updates", "updated", "issue", "issues", "problem",
        "task", "tasks", "repo", "project", "test", "tests", "bug", "bugs", "first", "last", "next",
        "good", "bad", "well", "right", "wrong", "keep", "kept", "take", "give", "come", "goes",
        "your", "yours", "mine", "ours", "these", "those", "because", "since", "until",
        "dont", "doesnt", "didnt", "isnt", "cant", "wont", "im", "ive", "youre", "whats", "hows",
        "able", "without", "within", "between", "through", "during", "against", "among", "around",
        "always", "never", "maybe", "even", "ever", "already", "yet", "once", "back", "down",
        "today", "time", "times", "week", "day", "days", "currently", "current",
        "fixing", "adding", "running", "looking", "trying", "checking", "getting", "seeing", "wanted",
        "needed", "tried", "asked", "said", "says", "told",
    ]
}
