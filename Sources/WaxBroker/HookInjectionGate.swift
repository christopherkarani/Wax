import Foundation
import Wax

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
        /// An older version of another kept memory of the same type.
        case superseded
    }

    /// Word overlap (Jaccard) at which two memories of one type are taken
    /// as versions of the same statement.
    package static let supersedeSimilarity = 0.5

    /// Leading words two memories must share to be taken as versions of one
    /// statement whatever the rest says ("LaunchAgent ai.wax.mcp-http now
    /// runs staged 0.1.45 …" and "… 0.1.46 …").
    package static let supersedeLeadingWords = 5

    /// Indices of entries that an entry of the same type, written later,
    /// restates: word Jaccard at or above ``supersedeSimilarity``, or the
    /// same first ``supersedeLeadingWords`` words. Entries with no timestamp
    /// are never superseded or superseding.
    package static func supersededIndices(
        _ entries: [(text: String, memoryType: String, createdAtMs: Int64)]
    ) -> Set<Int> {
        let words = entries.map { features(of: $0.text).words }
        let leads = entries.map { leadingWords(of: $0.text) }
        var superseded = Set<Int>()
        for older in entries.indices where entries[older].createdAtMs > 0 {
            for newer in entries.indices where newer != older {
                guard entries[newer].createdAtMs > entries[older].createdAtMs,
                      entries[newer].memoryType == entries[older].memoryType
                else { continue }
                if leads[older].count == supersedeLeadingWords, leads[older] == leads[newer] {
                    superseded.insert(older)
                    break
                }
                let union = words[older].union(words[newer]).count
                guard union > 0 else { continue }
                let shared = words[older].intersection(words[newer]).count
                if Double(shared) / Double(union) >= supersedeSimilarity {
                    superseded.insert(older)
                    break
                }
            }
        }
        return superseded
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
        /// Abbreviations written in the text ("TSan", "LLVM"), lowercased,
        /// to match against the other side's spelled-out words.
        package var acronyms: Set<String>
        /// Lowercased words in reading order (camelCase split), where an
        /// abbreviation on the other side may be spelled out. Empty strings
        /// separate texts joined by ``union(_:)``.
        package var sequence: [String]

        package init(
            words: Set<String> = [],
            strong: Set<String> = [],
            phrases: Set<String> = [],
            acronyms: Set<String> = [],
            sequence: [String] = []
        ) {
            self.words = words
            self.strong = strong
            self.phrases = phrases
            self.acronyms = acronyms
            self.sequence = sequence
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
            self.acronyms = features.acronyms.subtracting(ignored)
            self.sequence = features.sequence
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
            let sequence = words
            self.init(
                words: Set(words.map(HookInjectionGate.stem)).subtracting(ignored),
                sequence: sequence
            )
        }

        package func union(_ other: Topic) -> Topic {
            Topic(
                words: words.union(other.words),
                strong: strong.union(other.strong),
                phrases: phrases.union(other.phrases),
                acronyms: acronyms.union(other.acronyms),
                sequence: sequence.isEmpty || other.sequence.isEmpty
                    ? sequence + other.sequence
                    : sequence + [""] + other.sequence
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
        /// an identifier plus a word, two identifiers, or one word more than
        /// a fresh memory needs (and at least three). Doubling the word bar
        /// dropped old lessons that a prompt plainly named.
        package var passesForOldMemory: Bool {
            let strongHits = sharedStrong + sharedPhrases
            if strongHits >= 2 { return true }
            if strongHits >= 1, sharedWords >= 1 { return true }
            return comparableWords > 0 && sharedWords >= max(3, requiredWords + 1)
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
        // An abbreviation on one side spelled out on the other ("TSan" and
        // "Thread Sanitizer") is the same identifier written two ways.
        let sharedAcronyms = topic.acronyms.filter { acronym in
            !memoryTokens.contains(acronym) && spellsOut(acronym, in: memory.sequence)
        }.count + memory.acronyms.filter { acronym in
            !topic.strong.contains(acronym) && !topic.words.contains(acronym)
                && spellsOut(acronym, in: topic.sequence)
        }.count
        return Match(
            sharedWords: sharedWords,
            sharedStrong: sharedStrong + sharedAcronyms,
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
        package var acronyms: Set<String> = []
        package var sequence: [String] = []
    }

    package static func features(of text: String) -> Features {
        var words = Set<String>()
        var strong = Set<String>()
        var rawTokens = Set<String>()
        var acronyms = Set<String>()
        var sequence: [String] = []

        // Whitespace-separated chunks keep paths, dotted names and
        // snake_case intact for the strong lane.
        for chunk in text.split(whereSeparator: { $0.isWhitespace }) {
            let trimmed = String(chunk).trimmingCharacters(in: chunkEdgeCharacters)
            guard !trimmed.isEmpty else { continue }
            // A URL's path names the thing (a repo, a package, a plugin):
            // its components are identifiers, its scheme and host are not.
            if let schemeEnd = trimmed.range(of: "://") {
                let afterScheme = trimmed[schemeEnd.upperBound...]
                let pathParts = afterScheme.split(separator: "/").dropFirst()
                for part in pathParts {
                    let lowered = part.lowercased()
                    guard lowered.count >= 4,
                          lowered.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }),
                          !urlPathNoise.contains(lowered),
                          !stopwords.contains(lowered)
                    else { continue }
                    strong.insert(lowered)
                }
            }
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
                if isAcronym(token) {
                    acronyms.insert(token.lowercased())
                }
                if sequence.count < maxSequenceWords {
                    sequence.append(contentsOf: spelledWords(token))
                }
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
        return Features(
            words: words,
            strong: strong,
            phrases: quotedPhrases(in: text),
            rawTokens: rawTokens,
            acronyms: acronyms,
            sequence: sequence
        )
    }

    // MARK: - Standing environment lessons

    /// Recall query that surfaces lessons about what the machine, toolchain
    /// or environment can and cannot do.
    package static let standingLessonQuery =
        "unavailable not available not installed doesn't work fails machine locally environment toolchain requires instead"

    /// Whether a memory states how the working environment behaves (a tool
    /// that is missing or broken on this machine, a toolchain requirement),
    /// as opposed to what some past task did. Such lessons apply to any
    /// session in the repo, whether or not its opening topic names them.
    package static func isStandingEnvironmentLesson(_ text: String) -> Bool {
        let lowered = " " + collapseWhitespace(text.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")) + " "
        guard environmentLimits.contains(where: { lowered.contains($0) }) else { return false }
        if environmentPlaces.contains(where: { lowered.contains($0) }) { return true }
        let tokens = Set(
            lowered.split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "_") }).map(String.init)
        )
        return !tokens.isDisjoint(with: environmentTools)
    }

    /// First words of a text, lowercased, letters only (numbers and
    /// versions skipped), up to ``supersedeLeadingWords``.
    static func leadingWords(of text: String) -> [String] {
        var words: [String] = []
        for token in text.split(whereSeparator: { !($0.isLetter || $0.isNumber) }) {
            guard token.contains(where: \.isLetter), !token.contains(where: \.isNumber) else { continue }
            words.append(token.lowercased())
            if words.count == supersedeLeadingWords { break }
        }
        return words
    }

    /// Whether a text reads as a status record (a PR number, a commit
    /// hash, "merged", "shipped") rather than a lasting lesson, whatever
    /// type it was saved with.
    package static func readsAsStatus(_ text: String) -> Bool {
        let lowered = text.lowercased()
        if statusWords.contains(where: { lowered.contains($0) }) { return true }
        for token in lowered.split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "#") }) {
            if token.hasPrefix("#"), token.count >= 3, token.dropFirst().allSatisfy(\.isNumber) { return true }
            if (7...40).contains(token.count), token.allSatisfy(\.isHexDigit),
               token.contains(where: \.isNumber), token.contains(where: \.isLetter) {
                return true
            }
        }
        return false
    }

    private static let statusWords: [String] = [
        "merged", "squash-merged", "shipped", "released", "tagged", "published", " is complete", "complete (",
    ]

    /// What an environment cannot do or needs.
    private static let environmentLimits: [String] = [
        "unavailable", "not available", "isn't available", "is not available", "not installed",
        "isn't installed", "doesn't work", "does not work", "don't work", "do not work", "not supported",
        "unsupported", "isn't supported", " fails", " can't ", " cannot ", " won't ", " hangs", " crashes",
        " missing", " requires ", " must use ", " only works", "times out", " blocked", " denied",
        " instead", " broken",
    ]

    /// Phrases that place a statement on this machine or environment.
    private static let environmentPlaces: [String] = [
        "this machine", "this mac", "this host", "this computer", "this laptop", "this box",
        " locally", "local machine", "on my machine", "on macos", " in ci ", " on ci ", "in the sandbox",
        "this environment",
    ]

    /// Tools and platforms whose availability is an environment fact.
    private static let environmentTools: Set<String> = [
        "xcode", "xcodebuild", "sdk", "toolchain", "simulator", "homebrew", "brew", "ssh", "keychain",
        "codesign", "sandbox", "entitlement", "entitlements", "docker", "gpu", "rosetta", "arm64",
        "x86_64", "macos", "linux", "tsan", "asan", "ubsan", "sanitizer", "valgrind", "lldb", "instruments",
        "swiftly", "cmake", "pyenv", "nvm",
    ]

    // MARK: - Abbreviations

    /// Words of a text the abbreviation check scans. Long pastes are cut;
    /// abbreviations are spelled out near where the topic is stated.
    static let maxSequenceWords = 2000

    /// An abbreviation: 3 to 8 letters with at least two capitals, such as
    /// "TSan", "UBSan", "LLVM" or "MCP". Plain words and common all-caps
    /// words are not.
    static func isAcronym(_ token: String) -> Bool {
        guard (3...8).contains(token.count), token.allSatisfy({ $0.isLetter && $0.isASCII }) else { return false }
        let capitals = token.filter(\.isUppercase).count
        guard capitals >= 2, token.first?.isUppercase == true else { return false }
        return !uppercaseNoise.contains(token.uppercased())
    }

    /// Lowercased letter-only words of a token, split at camelCase
    /// boundaries ("ThreadSanitizer" gives "thread", "sanitizer").
    static func spelledWords(_ token: String) -> [String] {
        var words: [String] = []
        var current = ""
        var previous: Character?
        for character in token {
            guard character.isLetter else {
                if !current.isEmpty { words.append(current.lowercased()); current = "" }
                previous = nil
                continue
            }
            if let previous, character.isUppercase, previous.isLowercase, !current.isEmpty {
                words.append(current.lowercased())
                current = ""
            }
            current.append(character)
            previous = character
        }
        if !current.isEmpty { words.append(current.lowercased()) }
        return words
    }

    /// Whether `acronym` abbreviates two or more consecutive words of
    /// `sequence`: each word gives a leading piece, in order ("tsan" is
    /// "t" of thread + "san" of sanitizer). A spelling may not start or end
    /// on a stopword, so "the sanitizer" is not "TSan".
    static func spellsOut(_ acronym: String, in sequence: [String]) -> Bool {
        let letters = Array(acronym)
        guard letters.count >= 3, sequence.count >= 2 else { return false }
        let words = sequence.map { Array($0) }

        func matches(_ letterIndex: Int, _ wordIndex: Int, _ used: Int) -> Bool {
            if letterIndex == letters.count {
                return used >= 2 && !stopwords.contains(sequence[wordIndex - 1])
            }
            guard wordIndex < words.count else { return false }
            let word = words[wordIndex]
            guard word.first == letters[letterIndex] else { return false }
            let longest = min(word.count, letters.count - letterIndex)
            for length in 1...longest {
                guard word[length - 1] == letters[letterIndex + length - 1] else { break }
                if matches(letterIndex + length, wordIndex + 1, used + 1) { return true }
            }
            return false
        }

        for start in words.indices where words[start].first == letters[0] {
            guard !stopwords.contains(sequence[start]) else { continue }
            if matches(0, start, 0) { return true }
        }
        return false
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

    private static let urlPathNoise: Set<String> = [
        "tree", "blob", "main", "master", "pull", "pulls", "issues", "commit", "commits", "releases",
        "download", "docs", "wiki", "raw", "refs", "heads", "tags", "plugins", "packages", "index", "html",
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
