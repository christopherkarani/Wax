import Foundation
import WaxCore

/// Decides which search hits a request to forget means.
///
/// Search ranks by any shared word, so "Buy peanuts for the squirrels" also finds "Sam is
/// allergic to peanuts". That is right for reading and wrong for deleting.
package struct ForgetMatcher: Sendable {
    package struct Candidate: Sendable, Equatable {
        /// The document to delete.
        package var rootFrameID: UInt64
        /// The whole memory, as it was saved.
        package var memoryText: String
        /// The parts of the memory that search found. Kept apart, so words from distant parts
        /// of a long note do not add up to a match.
        package var passages: [String]
    }

    private let query: String
    private let terms: Set<String>

    package init(query: String) {
        self.query = Self.normalized(query)
        self.terms = Self.terms(in: query).subtracting(Self.fillerWords)
    }

    /// The memories whose text is the query. Without one, those with every word of the query,
    /// filler words aside, in one passage that search found. Keeps the order of `candidates`.
    package func matches(in candidates: [Candidate]) -> [Candidate] {
        let exact = candidates.filter { !query.isEmpty && Self.normalized($0.memoryText) == query }
        guard exact.isEmpty else { return exact }
        guard !terms.isEmpty else { return [] }
        return candidates.filter { candidate in
            candidate.passages.contains { terms.isSubset(of: Self.terms(in: $0)) }
        }
    }

    private static func terms(in text: String) -> Set<String> {
        Set(words(in: text))
    }

    private static func normalized(_ text: String) -> String {
        words(in: text).joined(separator: " ")
    }

    private static func words(in text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
    }

    /// Words that say nothing about which memory is meant. "s" is what is left of "user's".
    /// Negations stay out of this list: they change which memory is meant.
    private static let fillerWords: Set<String> = [
        "a", "about", "all", "an", "and", "any", "are", "at", "be", "delete", "erase", "for",
        "forget", "from", "had", "has", "have", "i", "in", "is", "it", "m", "me", "memories",
        "memory", "my", "of", "on", "or", "our", "please", "remove", "s", "that", "the", "their",
        "they", "this", "to", "user", "users", "was", "we", "were", "with", "you", "your",
    ]
}

extension Memory {
    /// The memories behind search hits, best hit first, each once.
    package func forgetCandidates(for hits: [RAGContext.Item]) async throws -> [ForgetMatcher.Candidate] {
        try await lease.use { orchestrator in
            let frameIDs = hits.map(\.frameId)
            let roots = await orchestrator.rootFrames(ofFrames: frameIDs)
            let frames = await orchestrator.wax.frameMetasIncludingPending(frameIds: frameIDs)
            var position: [UInt64: Int] = [:]
            var candidates: [ForgetMatcher.Candidate] = []
            for frameID in frameIDs {
                guard let root = roots[frameID], let frame = frames[frameID] else { continue }
                let passage = try await orchestrator.storedText(of: frame)
                if let known = position[root.id] {
                    candidates[known].passages.append(passage)
                    continue
                }
                position[root.id] = candidates.count
                let stored = frame.id == root.id ? passage : try await orchestrator.storedText(of: root)
                candidates.append(ForgetMatcher.Candidate(
                    rootFrameID: root.id,
                    memoryText: RelativeDateMetadata.originalText(
                        stored,
                        metadata: root.metadata?.entries ?? [:]
                    ) ?? stored,
                    passages: [passage]
                ))
            }
            return candidates
        }
    }
}
