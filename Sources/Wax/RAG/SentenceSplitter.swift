import Foundation

/// Splits a memory into sentences and list lines, so a small budget can keep the ones that matter.
package enum SentenceSplitter {
    /// Pieces shorter than this join the next one: "1." or "Hi!" says nothing alone.
    static let minimumLength = 12

    /// The sentences of `text`, in order and trimmed. Joining them with spaces gives back the
    /// text, except for whitespace.
    package static func sentences(in text: String) -> [String] {
        var sentences: [String] = []
        var carry = ""
        func add(_ piece: Substring) {
            let trimmed = piece.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            carry = carry.isEmpty ? trimmed : carry + " " + trimmed
            if carry.count >= minimumLength {
                sentences.append(carry)
                carry = ""
            }
        }

        var start = text.startIndex
        var index = text.startIndex
        var endsSentence = false
        while index < text.endIndex {
            let character = text[index]
            let next = text.index(after: index)
            if character.isNewline || (endsSentence && character.isWhitespace) {
                add(text[start..<index])
                start = next
                endsSentence = false
            } else if fullWidthTerminators.contains(character) {
                // Chinese and Japanese put no space after a sentence.
                add(text[start..<next])
                start = next
                endsSentence = false
            } else if terminators.contains(character) {
                endsSentence = true
            } else if !closers.contains(character) {
                endsSentence = false
            }
            index = next
        }
        add(text[start...])
        if !carry.isEmpty {
            if let last = sentences.indices.last {
                sentences[last] += " " + carry
            } else {
                sentences.append(carry)
            }
        }
        return sentences
    }

    private static let terminators: Set<Character> = [".", "!", "?", "…"]
    private static let fullWidthTerminators: Set<Character> = ["。", "！", "？"]
    private static let closers: Set<Character> = ["\"", "'", "”", "’", ")", "]", "*"]
}
