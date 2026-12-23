import Foundation
import WaxCore

/// What a new fact means for one the store has. The model decides, about one pair at a time:
/// asked about a numbered list, Apple's model named the same number whatever the facts said.
enum FactRevision {
    static let instructions = """
        You compare two facts about people. Decide whether both can be true at the same time.
        """

    /// The reply format is at the end, where Apple's model follows it.
    static func prompt(new: String, old: String) -> String {
        """
        Earlier fact: \(old)
        Later fact: \(new)

        Reply with one word:
        SAME if both say the same thing. "Ana loves tea" and "Ana is fond of tea" are SAME.
        REPLACED if the later fact means that the earlier one is no longer true. \
        "Ana lives in Rome" and "Ana moved to Oslo" are REPLACED.
        BOTH if both can be true. "Ana lives in Rome" and "Ana has a cat" are BOTH.
        If you are not sure, reply BOTH.
        """
    }

    enum Verdict: Equatable {
        case same
        case replaced
        case both
    }

    /// Anything but a clear answer keeps both facts.
    static func verdict(in reply: String) -> Verdict {
        let words = Set(reply.uppercased().split { !$0.isLetter })
        let named = words.intersection(["SAME", "REPLACED", "BOTH"])
        guard named.count == 1 else { return .both }
        return named == ["SAME"] ? .same : named == ["REPLACED"] ? .replaced : .both
    }

    /// What people have one of at a time, so that a new one ends the old one.
    enum Kind: String, CaseIterable {
        case home = "HOME"
        case job = "JOB"
        case school = "SCHOOL"
        case partner = "PARTNER"
        case contact = "CONTACT"
    }

    static let kindInstructions = """
        You sort facts about people by what they tell.
        """

    /// Small models call too much REPLACED: a new laptop "ended" an allergy. So a fact only
    /// ends one of its own kind, and most facts have none.
    static func kindPrompt(_ statement: String) -> String {
        """
        Fact: \(statement)

        What does the fact tell? Reply with one word:
        HOME if it tells where someone lives. "Ana moved to Oslo" is HOME. "Ana is visiting Oslo" is OTHER.
        JOB if it tells where someone works or what their work is.
        SCHOOL if it tells where someone studies.
        PARTNER if it tells whom someone is married to or together with, or that they split up.
        CONTACT if it tells someone's address, phone number or email.
        OTHER if it tells anything else, such as health, pets, children, hobbies, trips, plans, things or \
        opinions, or if it tells more than one of these.
        """
    }

    static func kind(in reply: String) -> Kind? {
        let words = Set(reply.uppercased().split { !$0.isLetter }.map(String.init))
        let named = Kind.allCases.filter { words.contains($0.rawValue) }
        return named.count == 1 && !words.contains("OTHER") ? named[0] : nil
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
