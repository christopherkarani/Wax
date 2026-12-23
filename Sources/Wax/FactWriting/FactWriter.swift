import Foundation
import WaxCore

/// Reads new chats with a language model and keeps the facts in them.
///
/// Everything a window of chat leads to is saved in one commit with the place reached, so a
/// run that is killed loses at most the reply it was waiting for and never repeats a window
/// that was saved. The store is free for other calls while the model thinks.
package struct FactWriter: Sendable {
    package struct Report: Sendable, Equatable {
        package var windows = 0
        package var written = 0
        /// Facts the store already had.
        package var known = 0
        /// Facts that a new one ended.
        package var ended = 0
        /// Facts that could not be traced to the chat.
        package var rejected = 0
        /// Windows the model would not answer about.
        package var refused = 0
        /// Nothing is left to read.
        package var isFinished = false
    }

    /// The last memory read, by ID and by time in case it is forgotten later.
    struct Place: Codable, Equatable {
        var id: String
        var savedAtMs: Int64
    }

    static let progressName = "facts"
    /// Memories loaded at a time.
    private static let pageSize = 100
    /// Similar facts the model compares a new one with.
    private static let comparedFacts = 4

    private let lease: StoreLease
    private let model: any FactModel
    private let limits: FactWindow.Limits
    private let timeZone: TimeZone

    init(
        lease: StoreLease,
        model: any FactModel,
        limits: FactWindow.Limits = .init(),
        timeZone: TimeZone = .current
    ) {
        self.lease = lease
        self.model = model
        self.limits = limits
        self.timeZone = timeZone
    }

    /// Reads until nothing is left, the task is cancelled, or the model fails.
    ///
    /// - Parameter onProgress: Called after each window is saved.
    @discardableResult
    package func run(onProgress: @Sendable (Report) -> Void = { _ in }) async throws -> Report {
        var report = Report()
        var read: [(user: String?, message: FactWindow.Message)] = []
        var place = try await lease.use { store in
            try await store.entryProgress(named: Self.progressName).map {
                try JSONDecoder().decode(Place.self, from: $0)
            }
        }
        while !Task.isCancelled {
            var pending = try await lease.use { [place] store in
                try await store.memoriesToRead(after: place, limit: Self.pageSize)
            }
            if pending.isEmpty {
                report.isFinished = true
                break
            }
            // The last window of a full page may go on into the next page.
            let mayContinue = pending.count == Self.pageSize
            while !pending.isEmpty, !Task.isCancelled {
                let window = FactWindow.next(in: pending, after: read, limits: limits)
                if mayContinue, window.messages.count == pending.count, pending.count < Self.pageSize { break }
                try await write(window, report: &report)
                read = (read + pending.prefix(window.messages.count)).suffix(limits.earlierMessages)
                pending.removeFirst(window.messages.count)
                if let last = window.messages.last { place = Place(last) }
                onProgress(report)
            }
        }
        return report
    }

    private func write(_ window: FactWindow, report: inout Report) async throws {
        var facts: [FactDraft] = []
        if window.messages.contains(where: \.isFromPerson) {
            do {
                for part in window.split(characters: limits.characters) {
                    let reply = try await model.reply(
                        instructions: FactPrompt.instructions,
                        prompt: FactPrompt.prompt(for: part.window)
                    )
                    for line in FactPrompt.lines(in: reply) {
                        do {
                            facts.append(draft(try FactGrounding.check(line, in: part.window), in: part))
                        } catch {
                            report.rejected += 1
                        }
                    }
                }
            } catch is FactModelRefusal {
                report.refused += 1
            }
        }
        var closings: [EntryBatch.Closing] = []
        for index in facts.indices {
            closings += try await revise(&facts[index], from: window).map {
                .init(id: $0.id, endMs: $0.endMs, endedBy: index)
            }
        }
        try Task.checkCancellation()
        guard let last = window.messages.last else { return }
        let batch = EntryBatch(
            facts: facts,
            closings: closings,
            progress: .init(name: Self.progressName, data: try JSONEncoder().encode(Place(last)))
        )
        let outcomes = try await lease.use { try await $0.perform(.write(batch)) }
        report.windows += 1
        report.ended += Set(closings.filter { closing in
            closing.endedBy.map { outcomes[$0] != .sourcesForgotten } ?? true
        }.map(\.id)).count
        for outcome in outcomes {
            switch outcome {
            case .written: report.written += 1
            case .existing, .keptPersonsFact: report.known += 1
            case .sourcesForgotten: report.rejected += 1
            }
        }
    }

    /// Words a repeated fact as the store has it, so that the two merge, and returns the
    /// facts that `draft` ended.
    private func revise(_ draft: inout FactDraft, from window: FactWindow) async throws -> [EntryBatch.Closing] {
        let old = try await lease.use { [draft] in
            try await $0.similarFacts(to: draft.statement, user: draft.user, limit: Self.comparedFacts)
        }
        guard !old.isEmpty, !old.contains(where: { $0.statement == draft.statement }) else { return [] }
        let sources = Set(draft.sources.map(\.id))
        guard let saidMs = window.messages.first(where: { sources.contains($0.id) })?.savedAtMs else { return [] }
        var closings: [EntryBatch.Closing] = []
        for fact in old {
            let reply: String
            do {
                reply = try await model.reply(
                    instructions: FactRevision.instructions,
                    prompt: FactRevision.prompt(new: draft.statement, old: fact.statement)
                )
            } catch is FactModelRefusal {
                continue
            }
            switch FactRevision.verdict(in: reply) {
            case .both:
                break
            case .same:
                draft.statement = fact.statement
                draft.key = fact.key
                return []
            case .replaced:
                // A person's own words stay, and an old chat cannot end a newer fact.
                if fact.author != .person, fact.validFromMs < saidMs,
                   let kind = try await kind(of: draft.statement), try await self.kind(of: fact.statement) == kind {
                    closings.append(.init(id: fact.id, endMs: saidMs))
                }
            }
        }
        return closings
    }

    private func kind(of statement: String) async throws -> FactRevision.Kind? {
        do {
            return FactRevision.kind(in: try await model.reply(
                instructions: FactRevision.kindInstructions,
                prompt: FactRevision.kindPrompt(statement)
            ))
        } catch is FactModelRefusal {
            return nil
        }
    }

    private func draft(_ fact: FactGrounding.Grounded, in part: FactWindow.Part) -> FactDraft {
        let message = part.window.messages[fact.message]
        let saved = Date(timeIntervalSince1970: Double(message.savedAtMs) / 1000)
        let start = fact.range.lowerBound + part.utf8Offset
        return FactDraft(
            // "Yesterday" means nothing once the fact stands alone.
            statement: RelativeDateAnnotator(observedDay: .today(timeZone: timeZone, now: saved))
                .annotate(fact.statement).text,
            sources: [.init(id: message.id, location: .range(start..<(start + fact.range.count)))],
            // When it was said, which for an imported chat is long before it was stored.
            validFromMs: message.savedAtMs,
            user: part.window.user,
            writer: "\(model.name)/\(FactPrompt.version)"
        )
    }
}

extension FactWriter.Place {
    init(_ message: FactWindow.Message) {
        self.init(id: message.id.description, savedAtMs: message.savedAtMs)
    }
}

extension FactWindow {
    /// What the model reads in one prompt, and where its single message starts when a memory
    /// is too long for one.
    struct Part: Sendable, Equatable {
        var window: FactWindow
        var utf8Offset = 0
    }

    /// The window itself, unless its first message alone is over the limit.
    func split(characters limit: Int) -> [Part] {
        guard messages.count == 1, let message = messages.first, message.text.count > limit else {
            return [Part(window: self)]
        }
        var parts: [Part] = []
        var rest = message.text[...]
        while !rest.isEmpty {
            var piece = rest.prefix(limit)
            if piece.endIndex < rest.endIndex, let space = piece.lastIndex(where: \.isWhitespace), space > piece.startIndex {
                piece = rest[..<space]
            }
            var window = self
            window.messages[0].text = String(piece)
            if !parts.isEmpty { window.earlier = [] }
            parts.append(Part(
                window: window,
                utf8Offset: message.text.utf8.distance(from: message.text.startIndex, to: piece.startIndex)
            ))
            rest = rest[piece.endIndex...]
        }
        return parts
    }
}

extension MemoryOrchestrator {
    /// On entries that repeat, or may repeat, what another app claimed.
    static let sharedFromKey = "wax.shared_from"

    /// Live memories saved after `place`, in the order they were saved, for every user.
    func memoriesToRead(
        after place: FactWriter.Place?,
        limit: Int
    ) async throws -> [(user: String?, message: FactWindow.Message)] {
        func savedAt(_ frame: FrameMeta) -> Int64 {
            frame.milliseconds(MemoryMetadataKeys.createdAtMs) ?? frame.timestamp
        }
        // Frames are in the order this device stored them. Times are not: clocks change.
        let frames = await wax.frameMetasIncludingPending().filter {
            $0.isEntryRoot && $0.role == .document && $0.kind == nil
        }
        var start = frames.startIndex
        if let place {
            var last: FrameMeta?
            if let id = MemoryID(place.id) { last = await entryFrame(id) }
            start = if let last {
                frames.firstIndex { $0.id > last.id } ?? frames.endIndex
            } else {
                (frames.lastIndex { savedAt($0) <= place.savedAtMs }).map { $0 + 1 } ?? frames.startIndex
            }
        }
        var found: [(user: String?, message: FactWindow.Message)] = []
        // What another app claimed is not the person's word, not even as context.
        let readable = frames[start...].lazy.filter { $0.isLive && $0.entry(Self.sharedFromKey) == nil }
        for frame in readable.prefix(limit) {
            let role = frame.entry("wax.role")
            let text = try await storedText(of: frame)
            found.append((frame.entryUser, FactWindow.Message(
                id: MemoryID(document: frame),
                speaker: FactWindow.namedSpeaker(in: text) == nil ? (role == "assistant" ? "Assistant" : FactWindow.unnamedPerson) : nil,
                text: text,
                savedAtMs: savedAt(frame),
                isFromPerson: role != "assistant"
            )))
        }
        return found
    }
}
