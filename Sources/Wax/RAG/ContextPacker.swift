import Foundation

/// Packs ranked memories into text that never exceeds a token budget.
///
/// The text is in time order, with one line per day and one line per memory. Without sentence
/// scores, whole memories are added best first. With them, the best sentences of any memory are,
/// and a gap is marked with "…".
package struct ContextPacker: Sendable {
    package struct Candidate: Sendable, Equatable {
        package var id: UInt64
        package var sentences: [String]
        /// How much each sentence is worth showing, from 0 to 1. Used when every candidate has them.
        package var scores: [Float]?
        /// Orders the memories in the text.
        package var timestampMs: Int64
        /// The day the memory is from, as shown to the model.
        package var day: String?
        package var speaker: String?

        package init(
            id: UInt64,
            sentences: [String],
            scores: [Float]? = nil,
            timestampMs: Int64 = 0,
            day: String? = nil,
            speaker: String? = nil
        ) {
            precondition(scores == nil || scores?.count == sentences.count, "one score per sentence")
            self.id = id
            self.sentences = sentences
            self.scores = scores
            self.timestampMs = timestampMs
            self.day = day
            self.speaker = speaker
        }
    }

    package struct Packed: Sendable, Equatable {
        package var text: String
        /// Tokens of `text` as the caller's tokenizer counts them.
        package var tokens: Int
        /// The memories in `text`, in time order.
        package var ids: [UInt64]
        /// Whether a memory was cut or left out for lack of room.
        package var isTruncated: Bool
    }

    /// The most tokens the packed text may have.
    package var budget: Int
    /// How strongly short sentences are preferred: they are ordered by score / length^density.
    package var density: Double

    package init(budget: Int, density: Double = 0.25) {
        self.budget = max(0, budget)
        self.density = density
    }

    /// Packs `candidates`, given best first. `countTokens` counts the text as the model will.
    /// Returns `nil` when nothing fits.
    package func pack(
        _ candidates: [Candidate],
        countTokens: (String) async throws -> Int
    ) async rethrows -> Packed? {
        guard budget > 0, !candidates.isEmpty else { return nil }
        var best: Packed?
        // Lengths are cheap to add up and tokens are not, so memories are chosen by length and
        // the finished text is counted. The length limit then moves toward the budget, between
        // the longest limit that fit and the shortest that did not.
        var limit = budget * 4
        var fitting = 0
        var tooLong = Int.max
        for _ in 0..<Self.maxAttempts {
            let kept = select(candidates, limit: limit)
            guard !kept.isEmpty else {
                // Too little room for the next memory. A longer limit was too long, so look between.
                guard tooLong < Int.max, tooLong - limit > 1 else { break }
                fitting = max(fitting, limit)
                limit += (tooLong - limit) / 2
                continue
            }
            let text = Self.render(candidates, kept: kept)
            let tokens = try await countTokens(text)
            if tokens <= budget {
                if tokens > best?.tokens ?? 0 {
                    best = Packed(
                        text: text,
                        tokens: tokens,
                        ids: Self.timeOrder(candidates).map { candidates[$0].id }.filter { id in
                            kept.keys.contains { candidates[$0].id == id }
                        },
                        isTruncated: kept.count < candidates.count
                            || kept.contains { $0.value.count < candidates[$0.key].sentences.count }
                    )
                }
                let isComplete = best?.isTruncated == false
                if isComplete || tokens * 100 >= budget * Self.fullEnoughPercent { break }
            }
            if tokens <= budget { fitting = max(fitting, limit) } else { tooLong = min(tooLong, limit) }
            guard tooLong - fitting > 1 else { break }
            var next = limit * budget * 98 / max(1, tokens * 100)
            if next <= fitting || next >= tooLong {
                next = tooLong == Int.max ? limit * 2 : fitting + (tooLong - fitting) / 2
            }
            limit = next
        }
        return best
    }

    private static let maxAttempts = 10
    /// A text this close to the budget is not packed again for the last few tokens.
    private static let fullEnoughPercent = 95

    /// A length that follows token counts: a character of English is about a quarter of a token,
    /// while one of Chinese or an emoji is one or more.
    private static func size(_ text: String) -> Int {
        text.utf8.reduce(0) { $0 + ($1 < 0x80 ? 1 : 2) }
    }

    /// The sentences to keep, by candidate index, within a total length of `limit`.
    private func select(_ candidates: [Candidate], limit: Int) -> [Int: Set<Int>] {
        candidates.allSatisfy { $0.scores != nil }
            ? selectSentences(candidates, limit: limit)
            : selectMemories(candidates, limit: limit)
    }

    /// The length of a memory's line without its sentences, and of its day's line if that is new.
    private static func headingSize(_ candidate: Candidate, days: Set<String>) -> Int {
        let day = candidate.day.map { days.contains($0) ? 0 : size($0) + 3 } ?? 0
        return day + (candidate.speaker.map { size($0) + 2 } ?? 2)
    }

    private func selectSentences(_ candidates: [Candidate], limit: Int) -> [Int: Set<Int>] {
        struct Entry {
            var position: Int
            var index: Int
            var size: Int
            var value: Double
        }
        var entries: [Entry] = []
        for (position, candidate) in candidates.enumerated() {
            for (index, score) in (candidate.scores ?? []).enumerated() {
                let size = Self.size(candidate.sentences[index]) + 3
                let value = Double(score) / pow(Double(size), density)
                entries.append(Entry(position: position, index: index, size: size, value: value))
            }
        }
        entries.sort { ($1.value, $0.position, $0.index) < ($0.value, $1.position, $1.index) }

        var kept: [Int: Set<Int>] = [:]
        var days: Set<String> = []
        var total = 0
        for entry in entries {
            let candidate = candidates[entry.position]
            let heading = kept[entry.position] == nil ? Self.headingSize(candidate, days: days) : 0
            guard total + heading + entry.size <= limit else { continue }
            total += heading + entry.size
            kept[entry.position, default: []].insert(entry.index)
            if let day = candidate.day { days.insert(day) }
        }
        return kept
    }

    private func selectMemories(_ candidates: [Candidate], limit: Int) -> [Int: Set<Int>] {
        var kept: [Int: Set<Int>] = [:]
        var days: Set<String> = []
        var total = 0
        for (position, candidate) in candidates.enumerated() {
            var size = Self.headingSize(candidate, days: days)
            // One too long for the room left keeps the first sentences that fit.
            for (index, sentence) in candidate.sentences.enumerated() {
                let next = size + Self.size(sentence) + 3
                guard total + next <= limit else { break }
                size = next
                kept[position, default: []].insert(index)
            }
            guard kept[position] != nil else { continue }
            total += size
            if let day = candidate.day { days.insert(day) }
        }
        return kept
    }

    private static func timeOrder(_ candidates: [Candidate]) -> [Int] {
        candidates.indices.sorted {
            let (lhs, rhs) = (candidates[$0], candidates[$1])
            return (lhs.timestampMs, lhs.id) < (rhs.timestampMs, rhs.id)
        }
    }

    private static func render(_ candidates: [Candidate], kept: [Int: Set<Int>]) -> String {
        var lines: [String] = []
        var day: String?
        for position in timeOrder(candidates) {
            guard let sentences = kept[position]?.sorted() else { continue }
            let candidate = candidates[position]
            if candidate.day != day {
                day = candidate.day
                lines.append("[\(day ?? "undated")]")
            }
            var text = ""
            var last: Int?
            for index in sentences {
                if let last { text += index > last + 1 ? " … " : " " }
                text += candidate.sentences[index]
                last = index
            }
            lines.append(candidate.speaker.map { "\($0): \(text)" } ?? "- \(text)")
        }
        return lines.joined(separator: "\n")
    }
}
