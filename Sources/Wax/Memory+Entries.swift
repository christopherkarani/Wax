import Foundation
import WaxCore

/// Memories, facts, corrections, users and forgetting.
extension Memory {
    /// Something that was remembered, in the words it was saved in.
    public struct Entry: Identifiable, Hashable, Sendable {
        public let id: MemoryID
        public let text: String
        public let savedAt: Date
        /// The metadata it was saved with, and Wax's own under `wax.` keys.
        public let metadata: [String: String]
        /// Saved with `keepOnDevice`.
        public let isKeptOnDevice: Bool
    }

    /// A short statement that is true, or was.
    public struct Fact: Identifiable, Hashable, Sendable {
        public let id: MemoryID
        public let text: String
        /// What the fact is about, such as "home city". One fact per key is current.
        public let key: String?
        public let validFrom: Date
        /// When it stopped being true; `nil` while nothing says it did.
        public let validTo: Date?
        /// When Wax was told.
        public let learnedAt: Date
        /// The memories it came from that still exist.
        public let sources: [Source]
        /// Whether it is true now.
        public let isCurrent: Bool
        /// Whether a person wrote this version, with ``Memory/correct(_:to:)``.
        public let isCorrectedByPerson: Bool
        /// Whether it, or a memory it came from, was saved with `keepOnDevice`.
        public let isKeptOnDevice: Bool
    }

    /// A memory that a fact came from.
    public struct Source: Hashable, Sendable {
        public let id: MemoryID
        /// The words of the memory that say it. Forgetting the fact removes these words from
        /// the memory; without a quote it removes the whole memory.
        public let quote: String?

        /// - Parameter quote: Words copied from the memory. Case may differ.
        public init(_ id: MemoryID, quote: String? = nil) {
            self.id = id
            self.quote = quote
        }
    }

    /// Why a call about a memory or fact could not be carried out. Nothing was changed.
    public enum EntryError: Swift.Error, Equatable, LocalizedError {
        /// This user has no such memory or fact, or it was forgotten.
        case notFound(MemoryID)
        case emptyText
        case quoteNotFound(String, in: MemoryID)
        case emptyUserID

        public var errorDescription: String? {
            switch self {
            case .notFound(let id):
                "No memory or fact with ID \(id) for this user."
            case .emptyText:
                "The text is empty."
            case .quoteNotFound(let quote, let id):
                "Memory \(id) does not contain the quote “\(quote)”. Copy the words exactly."
            case .emptyUserID:
                "The user ID is empty. Use the Memory itself for the default person."
            }
        }
    }

    // MARK: Users

    /// The memory of one person in an app that several people use.
    ///
    /// Everything saved through it belongs to `id`, and it finds nothing else. The `Memory` it
    /// was made from sees only entries saved without a user, never this person's.
    ///
    /// Both share one open store: closing either closes it for both. An empty `id` makes
    /// every call throw ``EntryError/emptyUserID``.
    public nonisolated func user(_ id: String) -> Memory {
        Memory(sharing: self, userID: id)
    }

    // MARK: Writing

    /// Remembers what someone said or did.
    ///
    /// - Parameters:
    ///   - metadata: Your own keys, returned with the memory. ``Memory/RelativeDates`` describes
    ///     the one Wax reads: the day the text is from.
    ///   - keepOnDevice: Never syncs this memory, or any fact learned from it, to other
    ///     devices.
    /// - Returns: The memory's ID. Remembering the same text with the same metadata again
    ///   returns the ID it already has.
    @discardableResult
    public func remember(
        _ text: String,
        metadata: [String: String] = [:],
        keepOnDevice: Bool = false
    ) async throws -> MemoryID {
        let prepared = try prepareToRemember(text, metadata: metadata, keepOnDevice: keepOnDevice)
        return try await updatingSharedFolder { orchestrator in
            let frameId = try await orchestrator.remember(prepared.text, metadata: prepared.metadata).frameId
            return try await Self.memoryIDs(ofFrames: [frameId], in: orchestrator)[0]
        }
    }

    /// Remembers many texts that share their metadata. Faster than one call per text.
    ///
    /// - Returns: One ID per text, in order: what ``remember(_:metadata:keepOnDevice:)`` would
    ///   return for each in turn.
    ///
    /// Not atomic: if it throws, texts before the failing one may already be saved. An empty text
    /// or an invalid `wax.observed_at` throws before anything is written.
    @discardableResult
    public func remember(
        contentsOf texts: some Sequence<String>,
        metadata: [String: String] = [:],
        keepOnDevice: Bool = false
    ) async throws -> [MemoryID] {
        try await remember(contentsOf: texts.map { (text: $0, metadata: metadata) }, keepOnDevice: keepOnDevice)
    }

    /// Remembers many texts, each with its own metadata. Faster than one call per text.
    ///
    /// Returns and throws as ``remember(contentsOf:metadata:keepOnDevice:)`` does.
    @discardableResult
    public func remember(
        contentsOf documents: some Sequence<(text: String, metadata: [String: String])>,
        keepOnDevice: Bool = false
    ) async throws -> [MemoryID] {
        let prepared = try documents.map {
            try prepareToRemember($0.text, metadata: $0.metadata, keepOnDevice: keepOnDevice)
        }
        return try await updatingSharedFolder { orchestrator in
            let frameIds = try await orchestrator.remember(batch: prepared)
            return try await Self.memoryIDs(ofFrames: frameIds, in: orchestrator)
        }
    }

    /// Remembers many texts as one atomic write: the fast way to load a large corpus.
    ///
    /// Saves what ``remember(contentsOf:keepOnDevice:)`` would: the same frames, chunks, vectors and text
    /// index entries, so searches return the same results. Instead of writing through the
    /// write-ahead log and committing every few thousand documents, it writes each document
    /// straight to the store, embeds in batches of ``Config/ingestBatchSize``, indexes its
    /// text while it writes, and publishes everything in a single commit at the end.
    ///
    /// - Returns: One ID per document, in order: what ``remember(_:metadata:keepOnDevice:)``
    ///   would return for each in turn.
    ///
    /// Atomic: nothing of the import is visible to searches or durable until it returns. If
    /// it throws, or the process stops before it returns, the store holds exactly what it held
    /// before the call, and the space the import wrote is reused by later writes. An empty text
    /// or an invalid `wax.observed_at` throws before anything is written.
    ///
    /// It first commits pending saves, as ``flush()`` would. While it runs, other saves,
    /// deletes and flushes on this store wait and then run after it. Searches see the store as
    /// it was before the import. Text and hybrid searches wait from the end of its first
    /// batch of 1,024 documents until the commit, while its text is indexed.
    ///
    /// Memory: until the commit, it holds every new frame's record (with its text and
    /// metadata) and every vector, about `4 × dimensions` bytes per searchable frame. For
    /// 100,000 MS MARCO passages with 384-dimension vectors the benchmark process peaked at
    /// 1.4 GB, its own copy of the dataset included. Split a corpus too large for that into
    /// several calls; each one is atomic on its own. A call whose frames cannot fit one
    /// commit's TOC or text index throws `capacityExceeded` at the first batch that does not
    /// fit, before the commit.
    @discardableResult
    public func remember(
        importing documents: some Sequence<(text: String, metadata: [String: String])>,
        keepOnDevice: Bool = false
    ) async throws -> [MemoryID] {
        let prepared = try documents.map {
            try prepareToRemember($0.text, metadata: $0.metadata, keepOnDevice: keepOnDevice)
        }
        return try await updatingSharedFolder { orchestrator in
            let frameIds = try await orchestrator.importDocuments(prepared)
            return try await Self.memoryIDs(ofFrames: frameIds, in: orchestrator)
        }
    }

    /// Keeps a fact.
    ///
    /// A new fact with the same `key` takes the place of the current one, which stays readable
    /// with ``facts(key:includeOutdated:)``. Learning a fact the store already has returns its
    /// ID.
    ///
    /// - Parameters:
    ///   - fact: A statement that makes sense on its own, such as "Lives in Utrecht".
    ///   - key: What the fact is about, such as "home city". Leave it out for facts that can
    ///     be true together, such as two allergies.
    ///   - sources: The memories it came from. When the last one is forgotten, so is the fact.
    ///   - since: When it became true. Defaults to when the newest source was saved, or now. A
    ///     fact older than the current one with its key is kept as outdated.
    @discardableResult
    public func learn(
        _ fact: String,
        key: String? = nil,
        from sources: [Source] = [],
        since: Date? = nil
    ) async throws -> MemoryID {
        let draft = FactDraft(
            statement: fact,
            key: key,
            sources: sources.map { .init(id: $0.id, location: $0.quote.map(FactDraft.Location.quote) ?? .whole) },
            validFromMs: since.map(Self.milliseconds),
            user: try checkedUserID(),
            writer: EntryMetadata.appWriter
        )
        return try await performReturningID(.learn(draft), checking: sources.map(\.id))
    }

    /// Replaces the text of a memory or fact.
    ///
    /// Search and lists show only the new text. The old version is kept: a corrected fact is
    /// still returned by ``facts(key:includeOutdated:)`` as true until now.
    ///
    /// - Returns: The new version's ID. The old ID keeps working in later calls.
    @discardableResult
    public func correct(_ id: MemoryID, to text: String) async throws -> MemoryID {
        try await performReturningID(.correct(
            id,
            text: text,
            user: try checkedUserID(),
            resolvesRelativeDates: resolvesRelativeDates
        ))
    }

    /// Forgets a memory or fact, with its earlier versions.
    ///
    /// Forgetting a memory also forgets facts that came from nothing else. Forgetting a fact
    /// also removes the words it was quoted from, wherever they appear in that memory, and the
    /// whole memory when it was learned without a quote. Nothing finds or lists it from here
    /// on. Its bytes stay in the store file until the file is compacted.
    ///
    /// Does nothing if it was forgotten already.
    ///
    /// Forgetting something that is shared, here or by another app (``SharedFact``), forgets it
    /// in every app that shares the folder.
    public func forget(_ id: MemoryID) async throws {
        let user = try checkedUserID()
        let sharing = user == nil ? self.sharing : nil
        do {
            try await updatingSharedFolder { _ = try await $0.perform(.forget(id, user: user)) }
        } catch EntryError.notFound(let missing) {
            guard let sharing, try await lease.use({ try await sharing.forgetClaim(id, store: $0) }) else {
                throw EntryError.notFound(missing)
            }
        }
    }

    /// Forgets every memory and fact of this user, and of nobody else.
    ///
    /// On a `Memory` that is not a ``user(_:)``, that is everything saved without a user. What
    /// this app shared goes from the folder too; what other apps shared stays.
    public func forgetEverything() async throws {
        let user = try checkedUserID()
        try await updatingSharedFolder { _ = try await $0.perform(.forgetEverything(user: user)) }
    }

    // MARK: Reading

    /// The facts that are true now, oldest first.
    ///
    /// - Parameters:
    ///   - key: Only facts about this. Case does not matter.
    ///   - includeOutdated: Also facts that were true before, and versions that were corrected.
    public func facts(key: String? = nil, includeOutdated: Bool = false) async throws -> [Fact] {
        let user = try checkedUserID()
        let wanted = key.map(EntryMetadata.comparableKey)
        return try await afterReadingSharedFolder { orchestrator in
            let nowMs = orchestrator.nowProvider()
            let stored = try await orchestrator.storedFacts()
                .filter { fact in
                    fact.user == user && (wanted == nil || fact.comparableKey == wanted)
                        && (includeOutdated || fact.isCurrent(atMs: nowMs))
                }
                .sorted { $1.takesPrecedence(over: $0) }
            var facts: [Fact] = []
            for fact in stored {
                var sources: [Source] = []
                for reference in fact.sources {
                    guard let source = try await orchestrator.quotedSource(reference) else { continue }
                    sources.append(Source(source.id, quote: source.quote))
                }
                facts.append(Fact(
                    id: fact.id,
                    text: fact.statement,
                    key: fact.key,
                    validFrom: Self.date(fact.validFromMs),
                    validTo: fact.validToMs.map(Self.date),
                    learnedAt: Self.date(fact.learnedAtMs),
                    sources: sources,
                    isCurrent: fact.isCurrent(atMs: nowMs),
                    isCorrectedByPerson: fact.author == .person,
                    isKeptOnDevice: fact.deviceOnly
                ))
            }
            return facts
        }
    }

    /// What was remembered, newest first, without facts.
    ///
    /// - Parameter before: The last entry of the previous page, to continue after it.
    public func entries(limit: Int = 50, before: MemoryID? = nil) async throws -> [Entry] {
        let user = try checkedUserID()
        return try await afterReadingSharedFolder { orchestrator in
            try await orchestrator.memories(user: user, limit: limit, before: before).map {
                Entry(
                    id: $0.id,
                    text: $0.text,
                    savedAt: Self.date($0.savedAtMs),
                    metadata: $0.metadata,
                    isKeptOnDevice: $0.deviceOnly
                )
            }
        }
    }

    /// The ID of the memory that a frame is, or is a part of; `nil` when this user has none.
    ///
    /// For apps that stored the frame IDs earlier versions returned: ``correct(_:to:)`` and
    /// ``forget(_:)`` take a `MemoryID`, which unlike a frame ID is the same on every device.
    public func memoryID(forFrameID frameID: UInt64) async throws -> MemoryID? {
        let user = try checkedUserID()
        return try await lease.use { orchestrator in
            guard let root = await orchestrator.rootFrames(ofFrames: [frameID])[frameID],
                  root.entryUser == user
            else { return nil }
            return MemoryID(document: root)
        }
    }

    // MARK: Support

    /// What ``prepareForSave(_:metadata:)`` returns, for a memory with a new ID.
    private func prepareToRemember(
        _ text: String,
        metadata: [String: String],
        keepOnDevice: Bool
    ) throws -> (text: String, metadata: [String: String]) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw EntryError.emptyText }
        var metadata = metadata
        metadata[MemoryID.metadataKey] = MemoryID().description
        if keepOnDevice { metadata[EntryMetadata.deviceOnly] = "true" }
        return try prepareForSave(text, metadata: metadata)
    }

    /// One ID per frame just written, in order.
    private static func memoryIDs(
        ofFrames frameIds: [UInt64],
        in orchestrator: MemoryOrchestrator
    ) async throws -> [MemoryID] {
        let ids = await orchestrator.memoryIDs(ofFrames: frameIds)
        return try frameIds.map { frameId in
            guard let id = ids[frameId] else { throw WaxError.frameNotFound(frameId: frameId) }
            return id
        }
    }

    /// - Parameter sources: Entries that must not come from another app, in part or in whole.
    private func performReturningID(
        _ operation: EntryOperation,
        checking sources: [MemoryID] = []
    ) async throws -> MemoryID {
        try await updatingSharedFolder { orchestrator in
            for id in sources where await orchestrator.entryFrame(id)?.entry(SharedClaim.sourceKey) != nil {
                throw SharingError.fromAnotherApp(id)
            }
            guard let id = try await orchestrator.perform(operation).first?.id else {
                throw WaxError.io("the store returned no ID for a saved entry")
            }
            return id
        }
    }

    /// The user this memory is for; `nil` for the default person.
    func checkedUserID() throws -> String? {
        guard let userID else { return nil }
        guard !userID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw EntryError.emptyUserID }
        return userID
    }

    private static func date(_ milliseconds: Int64) -> Date {
        Date(timeIntervalSince1970: Double(milliseconds) / 1000)
    }

    private static func milliseconds(_ date: Date) -> Int64 {
        // `Int64(_:)` traps out of range, and `Date.distantPast` in milliseconds is far inside it.
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }
}
