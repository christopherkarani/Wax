import Foundation
import WaxCore

/// What a new fact means for the ones the store has: some say the same, some stopped being
/// true. The model decides, about a few similar facts at a time.
enum FactRevision {
    static let instructions = """
        You keep a memory of facts about people up to date. You get one NEW fact and a numbered \
        list of OLD facts. Decide what the new fact means for the old ones.
        Reply with one of these and nothing else:
        SAME 2 - old fact 2 already says everything the new fact says.
        ENDED 2 - because of the new fact, old fact 2 is no longer true now. For example, the \
        person moved, changed jobs or stopped doing it.
        KEEP - anything else. Two facts that can both be true are KEEP, even about one subject.
        If you are not sure, reply KEEP. ENDED may name several numbers.
        """

    static func prompt(new: String, old: [String]) -> String {
        (["NEW: \(new)", "", "OLD:"] + old.enumerated().map { "\($0.offset + 1). \($0.element)" })
            .joined(separator: "\n")
    }

    enum Verdict: Equatable {
        case same(Int)
        /// Indexes into the old facts.
        case ended([Int])
        case keep
    }

    /// Anything but a clear answer keeps every fact.
    static func verdict(in reply: String, oldCount: Int) -> Verdict {
        guard let line = reply.split(whereSeparator: \.isNewline).first else { return .keep }
        let words = line.split { !$0.isLetter && !$0.isNumber }
        let numbers = words.dropFirst().prefix { $0.allSatisfy(\.isNumber) }.compactMap { Int($0) }
        let indexes = numbers.map { $0 - 1 }.filter { (0..<oldCount).contains($0) }
        guard !indexes.isEmpty, indexes.count == numbers.count else { return .keep }
        switch words.first?.uppercased() {
        case "SAME": return .same(indexes[0])
        case "ENDED": return .ended(indexes)
        default: return .keep
        }
    }
}

extension MemoryOrchestrator {
    /// The current facts of `user` that are about the same thing as `statement`, best first.
    func similarFacts(to statement: String, user: String?, limit: Int) async throws -> [StoredFact] {
        let hits = try await search(
            query: statement,
            topK: 30,
            frameFilter: await userFilter(user, includeSurrogates: false)
        )
        let ids = await memoryIDs(ofFrames: hits.map(\.frameId))
        let nowMs = nowProvider()
        let current = Dictionary(
            try await storedFacts().filter { $0.user == user && $0.isCurrent(atMs: nowMs) }.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var seen: Set<MemoryID> = []
        let similar = hits.compactMap { ids[$0.frameId] }
            .filter { seen.insert($0).inserted }
            .compactMap { current[$0] }
        // A new fact may take over the words of an old one, so not those of another app.
        let frames = await wax.frameMetasIncludingPending(frameIds: similar.map(\.frameId))
        return Array(similar.filter { frames[$0.frameId]?.entry(Self.sharedFromKey) == nil }.prefix(limit))
    }
}
