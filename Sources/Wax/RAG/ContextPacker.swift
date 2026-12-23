import Foundation

/// Packs ranked memories into text that never exceeds a token budget.
///
/// Memories are added best first and written in time order, under one line per day and one line
/// per memory. With sentence scores, a memory is cut to the sentences that bear on the question,
/// and a gap is marked with "…".
package struct ContextPacker: Sendable {
    package struct Candidate: Sendable, Equatable {
        package var id: UInt64
        package var sentences: [String]
        /// One score from 0 to 1 per sentence, or `nil` to keep the memory whole.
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
    /// Sentences scoring below this are dropped.
    package var threshold: Float
    /// A memory with no sentence at the threshold keeps its best one if that reaches this.
    package var floor: Float
    /// How many of the best memories are kept whole when they fit.
    package var wholeCount: Int

    package init(budget: Int, threshold: Float = 0.1, floor: Float = 0, wholeCount: Int = 0) {
        self.budget = max(0, budget)
        self.threshold = threshold
        self.floor = floor
        self.wholeCount = max(0, wholeCount)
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
        var kept: [Int: Set<Int>] = [:]
        var days: Set<String> = []
        var size = 0
        let sizes = candidates.map { $0.sentences.map(Self.size) }
        func cost(_ position: Int, _ sentences: [Int]) -> Int {
            let candidate = candidates[position]
            let header = candidate.day.map { days.contains($0) ? 0 : $0.count + 3 } ?? 0
            let speaker = candidate.speaker.map { $0.count + 2 } ?? 2
            return header + speaker + sentences.reduce(0) { $0 + sizes[position][$1] + 3 }
        }

        for (position, candidate) in candidates.enumerated() where !candidate.sentences.isEmpty {
            var wanted = Array(candidate.sentences.indices)
            let scores = candidate.scores ?? []
            if !scores.isEmpty, position >= wholeCount {
                wanted = wanted.filter { scores[$0] >= threshold }
                if wanted.isEmpty, let top = scores.indices.max(by: { scores[$0] < scores[$1] }), scores[top] >= floor {
                    wanted = [top]
                }
            }
            guard !wanted.isEmpty else { continue }
            if size + cost(position, wanted) > limit {
                // Too long for the room left: its best sentences that still fit. Without scores
                // those are the first ones.
                let order = scores.isEmpty ? wanted : wanted.sorted {
                    scores[$0] != scores[$1] ? scores[$0] > scores[$1] : $0 < $1
                }
                var fitting: [Int] = []
                for index in order where size + cost(position, fitting + [index]) <= limit {
                    fitting.append(index)
                }
                guard !fitting.isEmpty else { continue }
                wanted = fitting
            }
            size += cost(position, wanted)
            kept[position] = Set(wanted)
            if let day = candidate.day { days.insert(day) }
        }
        // Room left over goes back to the best memories' dropped sentences.
        for (position, candidate) in candidates.enumerated() {
            guard var sentences = kept[position] else { continue }
            for index in candidate.sentences.indices where !sentences.contains(index) {
                let extra = sizes[position][index] + 3
                guard size + extra <= limit else { continue }
                sentences.insert(index)
                size += extra
            }
            kept[position] = sentences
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
