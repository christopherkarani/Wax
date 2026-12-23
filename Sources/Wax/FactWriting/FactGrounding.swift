import Foundation

/// Drops facts whose words cannot be traced to the chat. Models make things up, and a made-up
/// fact is worse than a missing one.
enum FactGrounding {
    struct Grounded: Equatable {
        /// Index into the window's messages.
        var message: Int
        /// UTF-8 bytes of the message's stored text that say it.
        var range: Range<Int>
        var statement: String
    }

    enum Rejection: Error, Equatable {
        case empty
        case quoteNotFound
        /// The statement has names or numbers that the chat does not.
        case unsupported([String])
        case namesNobody
        /// The speaker said it about themselves, and the statement is about someone they mentioned.
        case wrongPerson
    }

    static func check(_ line: FactPrompt.Line, in window: FactWindow) throws(Rejection) -> Grounded {
        var statement = line.statement.trimmingCharacters(in: .whitespacesAndNewlines)
        let isUnnamed = window.messages.allSatisfy { !$0.isFromPerson || $0.speaker == FactWindow.unnamedPerson }
        if isUnnamed { statement = namingUser(statement) }
        guard line.quote.count >= 4, statement.count >= 8 else { throw .empty }

        // Models miscount messages, so the quote decides and the number only breaks ties.
        var order = Array(window.messages.indices)
        if order.contains(line.message - 1) { order.insert(line.message - 1, at: 0) }
        var found: Grounded?
        for index in order where window.messages[index].isFromPerson {
            if let range = range(of: line.quote, in: window.messages[index].text) {
                found = Grounded(message: index, range: range, statement: statement)
                break
            }
        }
        guard let found else { throw .quoteNotFound }

        let chat = window.earlier + window.messages
        let words = Set(chat.flatMap { tokens(in: $0.line).map { $0.lowercased() } })
        let unsupported = specifics(in: statement).filter { !words.contains($0) }
        guard unsupported.isEmpty else { throw .unsupported(unsupported.sorted()) }

        if isUnnamed {
            // The chat may give the name ("I'm Tomas"), or the fact may be about a friend.
            let written = Set(chat.flatMap { tokens(in: $0.line) })
            let isName = { (word: String) in
                word.lowercased() == user
                    || word.first?.isUppercase == true && written.contains(word) && !commonWords.contains(word.lowercased())
            }
            let stated = tokens(in: statement)
            guard stated.contains(where: isName) else { throw .namesNobody }
            // "I climb with Ines" says nothing about what Ines does on her own.
            let said = tokens(in: line.quote).map { $0.lowercased().replacingOccurrences(of: "’", with: "'") }
            let isAboutSelf = said.first == "i" || said.first?.hasPrefix("i'") == true
            if isAboutSelf, let subject = stated.first, isName(subject), said.contains(subject.lowercased()) {
                throw .wrongPerson
            }
            return found
        }
        let speakers = Set(chat.filter(\.isFromPerson).flatMap { speakerWords(of: $0) })
        guard speakers.isEmpty || tokens(in: statement).contains(where: { speakers.contains($0.lowercased()) }) else {
            throw .namesNobody
        }
        return found
    }

    private static let user = FactWindow.unnamedPerson.lowercased()

    /// "The person likes tea" as "User likes tea".
    private static func namingUser(_ statement: String) -> String {
        for opening in ["the user", "the person", "the speaker", "person", "speaker"] {
            guard let range = statement.range(of: opening, options: [.caseInsensitive, .anchored]),
                  range.upperBound == statement.endIndex || !statement[range.upperBound].isLetter else { continue }
            return FactWindow.unnamedPerson + statement[range.upperBound...]
        }
        return statement
    }

    /// Where `quote` is in `text`, whatever its case and quotation marks, in UTF-8 bytes.
    static func range(of quote: String, in text: String) -> Range<Int>? {
        let wanted = folded(quote.trimmingCharacters(in: edges))
        guard wanted.count >= 3 else { return nil }
        let characters = folded(text)
        guard characters.count >= wanted.count else { return nil }
        for start in 0...(characters.count - wanted.count)
        where characters[start] == wanted[0] && characters[start..<(start + wanted.count)].elementsEqual(wanted) {
            let from = text.index(text.startIndex, offsetBy: start)
            let to = text.index(from, offsetBy: wanted.count)
            let lower = text.utf8.distance(from: text.startIndex, to: from)
            return lower..<(lower + text.utf8.distance(from: from, to: to))
        }
        return nil
    }

    private static let edges = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"“”'‘’.,!?…"))

    /// One element per character, so offsets carry over to the original.
    private static func folded(_ text: String) -> [String] {
        text.map { character in
            switch character {
            case "’", "‘": "'"
            case "“", "”": "\""
            default: character.isWhitespace ? " " : character.lowercased()
            }
        }
    }

    /// Lowercased names and numbers: what an invented fact most often gets wrong.
    static func specifics(in statement: String) -> Set<String> {
        Set(tokens(in: statement).filter { token in
            token.first.map { $0.isUppercase || $0.isNumber } ?? false
        }.map { $0.lowercased() }.filter { !commonWords.contains($0) })
    }

    /// Words without a possessive ending; numbers keep inner separators, as in 1,500 or 7:30.
    private static func tokens(in text: String) -> [String] {
        text.split { !($0.isLetter || $0.isNumber || "'’,.:-".contains($0)) }.compactMap { part in
            var token = part.trimmingCharacters(in: CharacterSet(charactersIn: "'’,.:-"))
            for ending in ["'s", "’s"] where token.hasSuffix(ending) { token.removeLast(2) }
            return token.isEmpty ? nil : token
        }
    }

    private static func speakerWords(of message: FactWindow.Message) -> [String] {
        if let speaker = message.speaker { return tokens(in: speaker).map { $0.lowercased() } }
        return FactWindow.namedSpeaker(in: message.text).map { tokens(in: $0).map { $0.lowercased() } } ?? []
    }

    /// Capitalized words that are not names when they open a sentence, and "User", which the
    /// prompt itself uses.
    private static let commonWords: Set<String> = Set("""
        a an and as at but by for from he her his i i'm in is it its my no not of on or our she so that the their \
        they this to user was we when with you monday tuesday wednesday thursday friday saturday sunday
        """.split(separator: " ").map(String.init))
}
