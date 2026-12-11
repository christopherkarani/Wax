import Foundation

/// Ranking's text-lane interface: AND MATCH first, optional OR MATCH, token count.
/// Empty plan (stopwords / operators only) means no text hits — never the raw query.
package struct MatchPlan: Equatable, Sendable {
    package let primaryMatch: String
    package let fallbackMatch: String?
    package let tokenCount: Int

    package static func plan(query: String, maxTokens: Int = 16) -> MatchPlan? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let tokenList = tokens(from: trimmed, maxTokens: maxTokens)
        let phrases = normalizedQuotedPhrases(from: trimmed)
        guard let primary = matchQuery(phrases: phrases, tokens: tokenList, join: .andLike) else {
            return nil
        }
        let fallback = matchQuery(phrases: phrases, tokens: tokenList, join: .or)
        return MatchPlan(
            primaryMatch: primary,
            fallbackMatch: (fallback != nil && fallback != primary) ? fallback : nil,
            tokenCount: tokenList.count
        )
    }

    /// Distinct, lowercased FTS tokens of `query`, at most `maxTokens`.
    ///
    /// When the query has more distinct tokens than fit (a long prompt, a
    /// pasted log), the identifiers, error codes, file paths and quoted
    /// strings in it (``isSalient(rawToken:inPathOrQuote:)``) take the slots
    /// first, wherever they appear, and plain words fill the rest. Each group
    /// keeps the query's order. A query that fits is unchanged.
    package static func tokens(
        from query: String,
        maxTokens: Int = 16,
        splitIdentifierParts: Bool = true
    ) -> [String] {
        let capped = max(0, maxTokens)
        guard capped > 0 else { return [] }
        var seen: Set<String> = []
        var candidates: [(token: String, salient: Bool)] = []

        for candidate in salienceTaggedTokens(from: query, splitIdentifierParts: splitIdentifierParts) {
            let normalized = candidate.token.lowercased()
            guard !normalized.isEmpty else { continue }
            guard !ftsStopWords.contains(normalized) else { continue }
            let hasLettersOrDigits = normalized.unicodeScalars.contains {
                CharacterSet.letters.contains($0) || CharacterSet.decimalDigits.contains($0)
            }
            guard hasLettersOrDigits else { continue }
            if seen.insert(normalized).inserted {
                candidates.append((normalized, candidate.salient))
            } else if candidate.salient,
                      let index = candidates.firstIndex(where: { $0.token == normalized }) {
                candidates[index].salient = true
            }
        }

        guard candidates.count > capped else {
            return candidates.map { $0.token }
        }
        var keep = Set<Int>()
        for (index, candidate) in candidates.enumerated() where candidate.salient {
            guard keep.count < capped else { break }
            keep.insert(index)
        }
        for index in candidates.indices where !keep.contains(index) {
            guard keep.count < capped else { break }
            keep.insert(index)
        }
        return candidates.enumerated()
            .filter { keep.contains($0.offset) }
            .map { $0.element.token }
    }

    /// The lowercased query terms that name something specific: identifiers,
    /// error codes, path parts and quoted words (``isSalient(rawToken:inPathOrQuote:)``).
    /// A joined identifier counts whole (`stash-drop`, `o_cloexec`); its parts
    /// count only when they are identifiers themselves, so `drop` or `md` alone
    /// never lift an unrelated note. Stopwords and one-character terms are left out.
    package static func salientTerms(in query: String) -> Set<String> {
        var terms = Set<String>()
        func add(_ token: String) {
            let normalized = token.lowercased()
            guard normalized.count >= 2, !ftsStopWords.contains(normalized) else { return }
            guard normalized.unicodeScalars.contains(where: { CharacterSet.letters.contains($0) }) else {
                return
            }
            terms.insert(normalized)
        }
        for candidate in salienceTaggedTokens(from: query, splitIdentifierParts: false)
        where candidate.salient {
            add(candidate.token)
            for part in candidate.token.split(whereSeparator: { $0 == "-" || $0 == "_" })
            where part.count < candidate.token.count && isSalient(rawToken: String(part), inPathOrQuote: false) {
                add(String(part))
            }
        }
        return terms
    }

    /// Every lowercased token of `text`, with identifier parts, uncapped.
    /// The comparison side of ``salientTerms(in:)``.
    package static func termSet(of text: String) -> Set<String> {
        Set(aliasTokens(from: text, splitIdentifierParts: true).map { $0.lowercased() })
    }

    /// Whether a raw token reads as an identifier, code or error name rather
    /// than a plain word: it mixes letters and digits (`pipe2`, `E2BIG`),
    /// carries capitals past its first letter (`RVDomain`, `EPIPE`, `SSH`),
    /// joins words with `-` or `_` (`run-hook`, `max_tokens`), or sits in a
    /// file path, dotted name or quoted string.
    package static func isSalient(rawToken: String, inPathOrQuote: Bool) -> Bool {
        if inPathOrQuote { return true }
        var letters = 0
        var digits = 0
        var laterCapitals = 0
        var joined = false
        for (offset, scalar) in rawToken.unicodeScalars.enumerated() {
            if CharacterSet.decimalDigits.contains(scalar) {
                digits += 1
            } else if CharacterSet.letters.contains(scalar) {
                letters += 1
                if offset > 0, CharacterSet.uppercaseLetters.contains(scalar) {
                    laterCapitals += 1
                }
            } else if scalar == "-" || scalar == "_" {
                joined = true
            }
        }
        if letters > 0, digits > 0 { return true }
        if laterCapitals > 0 { return true }
        return joined && letters > 0
    }

    /// Whitespace chunks of `text` that hold an identifier, error code, path
    /// or quoted string, trimmed of surrounding brackets and punctuation, in
    /// order and without repeats. Lets a caller that must shorten a long
    /// query keep its specific terms.
    package static func salientChunks(in text: String) -> [String] {
        let quotedSpans = quotedRanges(in: text)
        var seen = Set<String>()
        var chunks: [String] = []
        var chunkStart = text.startIndex
        var index = text.startIndex
        let edge = CharacterSet(charactersIn: "\"'`()[]{}<>,;:!?").union(.whitespacesAndNewlines)

        func consider(_ range: Range<String.Index>) {
            guard !range.isEmpty else { return }
            let chunk = text[range]
            let inQuote = quotedSpans.contains { $0.overlaps(range) }
            let pathLike = isPathLike(chunk)
            let salient = rawTokens(from: String(chunk)).contains {
                isSalient(rawToken: $0, inPathOrQuote: inQuote || pathLike)
            }
            guard salient else { return }
            var trimmed = chunk.trimmingCharacters(in: edge)
            while trimmed.hasSuffix(".") { trimmed.removeLast() }
            guard !trimmed.isEmpty, seen.insert(trimmed.lowercased()).inserted else { return }
            chunks.append(trimmed)
        }

        while index < text.endIndex {
            if text[index].isWhitespace {
                consider(chunkStart..<index)
                chunkStart = text.index(after: index)
            }
            index = text.index(after: index)
        }
        consider(chunkStart..<text.endIndex)
        return chunks
    }

    /// ``aliasTokens(from:)`` with each token marked salient or not. Tokens
    /// from a whitespace chunk that holds a path (`/`), a dotted name
    /// (`foo.swift`, `os.pipe2`), a `::` path, or a quoted span count as salient.
    private static func salienceTaggedTokens(
        from query: String,
        splitIdentifierParts: Bool
    ) -> [(token: String, salient: Bool)] {
        let quotedSpans = quotedRanges(in: query)
        var tagged: [(token: String, salient: Bool)] = []
        var chunkStart = query.startIndex
        var index = query.startIndex

        func emit(_ range: Range<String.Index>) {
            guard !range.isEmpty else { return }
            let chunk = query[range]
            let inQuote = quotedSpans.contains { $0.overlaps(range) }
            let pathLike = isPathLike(chunk)
            for raw in rawTokens(from: String(chunk)) {
                let salient = isSalient(rawToken: raw, inPathOrQuote: inQuote || pathLike)
                tagged.append((raw, salient))
                if splitIdentifierParts, raw.contains(where: { $0 == "-" || $0 == "_" }) {
                    for part in raw.split(whereSeparator: { $0 == "-" || $0 == "_" }) where !part.isEmpty {
                        tagged.append((String(part), salient))
                    }
                }
            }
        }

        while index < query.endIndex {
            if query[index].isWhitespace {
                emit(chunkStart..<index)
                chunkStart = query.index(after: index)
            }
            index = query.index(after: index)
        }
        emit(chunkStart..<query.endIndex)
        return tagged
    }

    private static func isPathLike(_ chunk: Substring) -> Bool {
        if chunk.contains("::") { return true }
        let scalars = Array(chunk.unicodeScalars)
        for (offset, scalar) in scalars.enumerated() where scalar == "/" || scalar == "." || scalar == "\\" {
            let before = offset > 0 ? scalars[offset - 1] : nil
            let after = offset + 1 < scalars.count ? scalars[offset + 1] : nil
            let wordBefore = before.map { CharacterSet.alphanumerics.contains($0) } ?? false
            let wordAfter = after.map { CharacterSet.alphanumerics.contains($0) || $0 == "_" } ?? false
            if scalar == "/" || scalar == "\\" {
                // `src/main`, `/usr/lib`, `~/x` — a separator next to a name.
                if wordAfter || wordBefore { return true }
            } else if wordBefore, wordAfter {
                // `main.swift`, `os.pipe2` — not a sentence-ending period.
                return true
            }
        }
        return false
    }

    private static func quotedRanges(in query: String) -> [Range<String.Index>] {
        let range = NSRange(location: 0, length: query.utf16.count)
        var spans: [Range<String.Index>] = []
        for regex in salienceQuoteRegexes {
            for match in regex.matches(in: query, range: range) {
                if let swiftRange = Range(match.range(at: 1), in: query) {
                    spans.append(swiftRange)
                }
            }
        }
        return spans
    }

    /// Tokens of `text` split on whitespace, control scalars and ASCII
    /// punctuation other than `-` and `_`, without identifier splitting.
    private static func rawTokens(from text: String) -> [String] {
        aliasTokens(from: text, splitIdentifierParts: false)
    }

    package static func aliasTokens(from query: String) -> [String] {
        aliasTokens(from: query, splitIdentifierParts: true)
    }

    private static func aliasTokens(
        from query: String,
        splitIdentifierParts: Bool
    ) -> [String] {
        var tokens: [String] = []
        var buffer = String.UnicodeScalarView()

        func flush() {
            if !buffer.isEmpty {
                let raw = String(buffer)
                tokens.append(raw)
                if splitIdentifierParts,
                   raw.contains(where: { $0 == "-" || $0 == "_" }) {
                    for part in raw.split(whereSeparator: { $0 == "-" || $0 == "_" }) {
                        let piece = String(part)
                        if !piece.isEmpty {
                            tokens.append(piece)
                        }
                    }
                }
                buffer.removeAll(keepingCapacity: true)
            }
        }

        for scalar in query.unicodeScalars {
            // Control scalars separate too: FTS5 reads MATCH as a C string, so a NUL inside a
            // quoted token leaves it unterminated and the whole search throws.
            if scalar.properties.isWhitespace
                || scalar.properties.generalCategory == .control
                || (scalar.isASCII && asciiPunctuationScalars.contains(scalar)) {
                flush()
            } else {
                buffer.append(scalar)
            }
        }
        flush()

        return tokens
    }

    package static func rawQuotedPhrases(from query: String, maxPhrases: Int = 4) -> [String] {
        let range = NSRange(location: 0, length: query.utf16.count)
        var matches: [(location: Int, phrase: String)] = []

        for regex in quotedPhraseRegexes {
            for match in regex.matches(in: query, range: range) {
                let capture = match.range(at: 1)
                guard capture.location != NSNotFound,
                      let swiftRange = Range(capture, in: query)
                else {
                    continue
                }
                let phrase = query[swiftRange].trimmingCharacters(in: .whitespacesAndNewlines)
                guard !phrase.isEmpty else { continue }
                matches.append((location: capture.location, phrase: String(phrase)))
            }
        }

        matches.sort { lhs, rhs in
            if lhs.location != rhs.location { return lhs.location < rhs.location }
            return lhs.phrase.count < rhs.phrase.count
        }

        var seen: Set<String> = []
        var phrases: [String] = []
        phrases.reserveCapacity(min(maxPhrases, matches.count))
        for match in matches {
            guard phrases.count < maxPhrases else { break }
            let hasSignal = match.phrase.unicodeScalars.contains {
                CharacterSet.letters.contains($0) || CharacterSet.decimalDigits.contains($0)
            }
            guard hasSignal else { continue }
            let key = match.phrase.lowercased()
            if seen.insert(key).inserted {
                phrases.append(match.phrase)
            }
        }
        return phrases
    }

    package static func normalizedQuotedPhrases(
        from query: String,
        maxPhrases: Int = 4,
        maxTokensPerPhrase: Int = 8
    ) -> [String] {
        var seen: Set<String> = []
        var normalized: [String] = []

        for phrase in rawQuotedPhrases(from: query, maxPhrases: maxPhrases) {
            // A quoted phrase is an intentional adjacency constraint. Keep
            // identifier glue inside the phrase so `"foo-bar"` remains a
            // single FTS phrase instead of becoming `"foo-bar foo bar"`.
            let phraseTokens = tokens(
                from: phrase,
                maxTokens: maxTokensPerPhrase,
                splitIdentifierParts: false
            )
            guard !phraseTokens.isEmpty else { continue }
            let value = phraseTokens.joined(separator: " ")
            if seen.insert(value).inserted {
                normalized.append(value)
            }
        }

        return normalized
    }

    private enum FTSMatchJoin {
        case andLike
        case or

        var separator: String {
            switch self {
            case .andLike: " "
            case .or: " OR "
            }
        }
    }

    private static func matchQuery(
        phrases: [String],
        tokens: [String],
        join: FTSMatchJoin
    ) -> String? {
        let quotedPhrases = phrases.map(quotedFTSLiteral)
        let quotedTokens = tokens.map(quotedFTSLiteral)
        let clauses = quotedPhrases + quotedTokens
        guard !clauses.isEmpty else { return nil }
        return clauses.joined(separator: join.separator)
    }

    private static func quotedFTSLiteral(_ value: String) -> String {
        let escaped = value.replacingOccurrences(of: "\"", with: "\"\"")
        return "\"\(escaped)\""
    }

    private static let ftsStopWords: Set<String> = [
        "a", "an", "and", "are", "at", "did", "do", "for", "from", "in", "is", "of",
        "on", "or", "the", "to", "what", "when", "where", "which", "who", "with",
        "date",
        "not", "near",
    ]

    private static let asciiPunctuationScalars: Set<UnicodeScalar> = {
        // Keep '-' and '_' as identifier glue so hyphenated tokens stay intact;
        // split parts are still emitted from `aliasTokens` for OR fallback.
        let scalars = "!\\\"#$%&'()*+,./:;<=>?@[\\\\]^`{|}~".unicodeScalars
        return Set(scalars)
    }()

    /// Quoted spans for salience. A single quote counts only when it is not
    /// an apostrophe (`don't ... it's` is not a quote).
    private static let salienceQuoteRegexes: [NSRegularExpression] = {
        let patterns = [
            #""([^"\n]+)""#,
            #"(?<![\p{L}\p{N}])'([^'\n]+)'(?![\p{L}\p{N}])"#,
            #"`([^`\n]+)`"#,
        ]
        return patterns.compactMap { try? NSRegularExpression(pattern: $0) }
    }()

    private static let quotedPhraseRegexes: [NSRegularExpression] = {
        let patterns = [
            #""([^"]+)""#,
            #"'([^']+)'"#,
        ]
        return patterns.compactMap { try? NSRegularExpression(pattern: $0) }
    }()
}
