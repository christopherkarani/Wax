import Foundation
import WaxCore

/// A recalled memory with its full text and what was saved just before it.
package struct RecalledPassage: Sendable, Equatable {
    package var frameId: UInt64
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
        self.sentences = SentenceSplitter.sentences(in: text)
        self.savedAtMs = savedAtMs
        self.metadata = metadata
        self.before = before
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
            let text = passage.sentences.joined(separator: " ")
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
                    isByPersonAskedAbout: SentenceSelector.asks(question, aboutRole: passage.metadata["wax.role"]),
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
