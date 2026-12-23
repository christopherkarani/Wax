import Foundation

/// Finds and cuts quoted words in a stored text. Offsets are UTF-8 bytes.
enum EntryText {
    /// Where `quote` is in `stored`: as written, then ignoring case, then in the text as it
    /// was before relative dates were annotated.
    static func range(of quote: String, in stored: String, metadata: [String: String]) -> Range<Int>? {
        let quote = quote.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !quote.isEmpty else { return nil }
        if let range = stored.range(of: quote, options: .literal) ?? stored.range(of: quote, options: .caseInsensitive) {
            return bytes(range, in: stored)
        }
        guard let original = RelativeDateMetadata.originalText(stored, metadata: metadata), original != stored,
              let range = original.range(of: quote, options: .literal)
              ?? original.range(of: quote, options: .caseInsensitive) else { return nil }
        return RelativeDateMetadata.storedRange(ofOriginal: bytes(range, in: original), metadata: metadata)
    }

    static func text(in range: Range<Int>, of stored: String) -> String? {
        let utf8 = stored.utf8
        guard let start = utf8.index(utf8.startIndex, offsetBy: range.lowerBound, limitedBy: utf8.endIndex),
              let end = utf8.index(start, offsetBy: range.count, limitedBy: utf8.endIndex) else { return nil }
        return String(utf8[start..<end])
    }

    /// Every place `quote` appears in `stored`, ignoring case.
    static func occurrences(of quote: String, in stored: String) -> [Range<Int>] {
        guard !quote.isEmpty else { return [] }
        var found: [Range<Int>] = []
        var from = stored.startIndex
        while let range = stored.range(of: quote, options: .caseInsensitive, range: from..<stored.endIndex),
              !range.isEmpty {
            found.append(bytes(range, in: stored))
            from = range.upperBound
        }
        return found
    }

    /// `stored` with spaces for the bytes in `ranges`, or `nil` when no words are left.
    static func blanking(_ ranges: [Range<Int>], in stored: String) -> String? {
        var bytes = Array(stored.utf8)
        for range in ranges {
            for index in range.clamped(to: 0..<bytes.count) {
                bytes[index] = UInt8(ascii: " ")
            }
        }
        guard let text = String(bytes: bytes, encoding: .utf8),
              text.unicodeScalars.contains(where: CharacterSet.alphanumerics.contains) else { return nil }
        return text
    }

    /// Text to show for a blanked one: without the gaps.
    static func closingGaps(in text: String) -> String {
        text.split(separator: " ").joined(separator: " ")
    }

    private static func bytes(_ range: Range<String.Index>, in text: String) -> Range<Int> {
        let start = text.utf8.distance(from: text.startIndex, to: range.lowerBound)
        return start..<(start + text.utf8.distance(from: range.lowerBound, to: range.upperBound))
    }
}
