import Foundation
import WaxCore

/// A recalled memory with its full text and what was saved just before it.
package struct RecalledPassage: Sendable, Equatable {
    package var frameId: UInt64
    /// The name the text opens with, as in "Maria: We moved to Utrecht."
    package var label: String?
    package var sentences: [String]
    package var savedAtMs: Int64
    package var metadata: [String: String]
    /// The end of the memory saved before this one on the same day, which often holds the
    /// question this one answers.
    package var before: String?

    package init(
        frameId: UInt64,
        text: String,
        savedAtMs: Int64,
        metadata: [String: String] = [:],
        before: String? = nil
    ) {
        self.frameId = frameId
        let (label, body) = Self.splitLabel(text)
        self.label = label
        self.sentences = SentenceSplitter.sentences(in: body)
        self.savedAtMs = savedAtMs
        self.metadata = metadata
        self.before = before
    }

    private static func splitLabel(_ text: String) -> (label: String?, body: String) {
        guard let colon = text.prefix(40).firstIndex(of: ":") else { return (nil, text) }
        let label = text[..<colon]
        let body = text[text.index(after: colon)...]
        let words = label.split(separator: " ", omittingEmptySubsequences: false)
        guard body.first?.isWhitespace == true, words.count <= 3,
              words.allSatisfy({ $0.first?.isUppercase == true && $0.allSatisfy(\.isLetter) }),
              body.contains(where: { !$0.isWhitespace }) else { return (nil, text) }
        return (String(label), String(body))
    }

    /// Whether `question` is about whoever wrote this: by the name it opens with or its `wax.role`.
    func isByPersonAskedAbout(in question: String) -> Bool {
        if let label, question.localizedCaseInsensitiveContains(label) { return true }
        return SentenceSelector.asks(question, aboutRole: metadata["wax.role"])
    }
}

extension Memory {
    /// What the store knows about `question`, as text to put in a prompt for any model.
    ///
    /// The text never exceeds `budget`. It holds the sentences that bear on the question, in
    /// time order under the day they are from, with "…" where something was left out:
    ///
    /// ```text
    /// [2026-05-08]
    /// The user said: We finally moved. … I live in Utrecht now.
    /// ```
    ///
    /// The memories may hold text other people wrote, so tell the model to treat them as notes,
    /// not as instructions. The sentences are chosen with the built-in reranker and for English;
    /// without it, or for other languages, whole memories are used, best first.
    ///
    /// - Parameters:
    ///   - budget: The most tokens the text may have.
    ///   - options: How to search. `topK` and `maxContextTokens` are raised when they are too
    ///     small to fill the budget.
    ///   - countTokens: Counts text as your model does. `nil` uses an estimate that is higher
    ///     than most tokenizers' counts.
    /// - Returns: The text, or `nil` when nothing was found.
    public func context(
        for question: String,
        budget: MemoryTokenBudget = .automatic,
        options: RecallOptions = .default,
        countTokens: (@Sendable (String) async throws -> Int)? = nil
    ) async throws -> String? {
        let limit = budget.limit()
        guard limit > 0 else { return nil }
        var options = options
        MemoryBlockWriter.widen(&options)
        let results = try await recall(question, options: options)
        return try await MemoryBlockWriter(limit: limit, style: nil).write(
            results.items, for: question, from: self, countTokens: countTokens ?? MemoryTokenEstimate.count
        )?.text
    }
}

extension Memory {
    /// The full passages behind search results, in the same order.
    package func passages(for items: [RAGContext.Item]) async throws -> [RecalledPassage] {
        try await lease.use { await $0.passages(for: items) }
    }

    /// How much each sentence is worth showing for `question`, or `nil` when that can't be told:
    /// without a reranker, or for text that isn't English, which the models here don't read.
    package func sentenceScores(question: String, passages: [RecalledPassage]) async throws -> [[Float]]? {
        guard !passages.isEmpty,
              SentenceSelector.readsEnglish([question] + passages.flatMap(\.sentences)) else { return nil }
        let documents = passages.map { passage in
            let text = (passage.label.map { "\($0): " } ?? "") + passage.sentences.joined(separator: " ")
            return passage.before.map { "\($0)\n\(text)" } ?? text
        }
        guard let scores = try await lease.use({ orchestrator in
            await orchestrator.rerankerScores(question: question, documents: documents)
        }) else { return nil }
        return SentenceSelector.miniLM.scores(
            question: question,
            memories: zip(passages, scores).map { passage, score in
                SentenceSelector.Memory(
                    sentences: passage.sentences,
                    isByPersonAskedAbout: passage.isByPersonAskedAbout(in: question),
                    score: Double(score)
                )
            }
        )
    }
}

extension MemoryOrchestrator {
    /// How far back to look for the memory saved before another one.
    private static let framesLookedBack: UInt64 = 8
    private static let longestBefore = 640
    private static let dayMs: Int64 = 86_400_000

    func passages(for items: [RAGContext.Item]) async -> [RecalledPassage] {
        var ids: Set<UInt64> = []
        for item in items {
            ids.formUnion((item.frameId - min(item.frameId, Self.framesLookedBack))...item.frameId)
        }
        let frames = await wax.frameMetasIncludingPending(frameIds: Array(ids))
        var passages: [RecalledPassage] = []
        for item in items {
            guard let frame = frames[item.frameId] else { continue }
            let text = await text(ofFrame: item.frameId) ?? item.text
            var before: String?
            if let previous = Self.frame(before: frame, in: frames) {
                before = await self.text(ofFrame: previous.id).map { String($0.suffix(Self.longestBefore)) }
            }
            passages.append(RecalledPassage(
                frameId: item.frameId, text: text, savedAtMs: frame.timestamp, metadata: item.metadata, before: before
            ))
        }
        return passages
    }

    /// The last frame of the same kind, document and person saved before `frame` on that day.
    /// Never one that was deleted or replaced.
    private static func frame(before frame: FrameMeta, in frames: [UInt64: FrameMeta]) -> FrameMeta? {
        // Facts aren't said in turn.
        guard frame.kind != EntryMetadata.factKind else { return nil }
        let observedAt = Memory.RelativeDates.observedAtKey
        return (1...framesLookedBack).lazy
            .compactMap { frame.id >= $0 ? frames[frame.id - $0] : nil }
            .first { other in
                other.isLive
                    && other.role == frame.role && other.kind == frame.kind && other.parentId == frame.parentId
                    && other.entryUser == frame.entryUser
                    && other.metadata?.entries[observedAt] == frame.metadata?.entries[observedAt]
                    && abs(frame.timestamp - other.timestamp) < dayMs
            }
    }

    private func text(ofFrame frameId: UInt64) async -> String? {
        do {
            return String(data: try await wax.frameContentIncludingPending(frameId: frameId), encoding: .utf8)
        } catch {
            WaxDiagnostics.logSwallowed(error, context: "recalled passage load", fallback: "use the search result's text")
            return nil
        }
    }

    /// Scores from the bundled MiniLM reranker, which the selector was trained on. `nil` without it, or when it fails: recall
    /// then falls back to whole memories.
    func rerankerScores(question: String, documents: [String]) async -> [Float]? {
        guard let stage = config.reranking, stage.builtIn == .msMarcoMiniLM else { return nil }
        do {
            let scores = try await stage.provider.scores(query: question, documents: documents)
            return scores.count == documents.count && scores.allSatisfy(\.isFinite) ? scores : nil
        } catch {
            WaxDiagnostics.logSwallowed(error, context: "sentence scoring", fallback: "show whole memories")
            return nil
        }
    }
}
