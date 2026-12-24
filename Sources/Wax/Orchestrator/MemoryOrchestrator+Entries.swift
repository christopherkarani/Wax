import Foundation
import WaxCore

/// Reading memories and facts. ``MemoryOrchestrator/perform(_:)`` changes them.
extension MemoryOrchestrator {
    /// The index with every frame of the store in it, uncommitted ones included.
    func currentEntryIndex() async -> EntryIndex {
        let stats = await wax.stats()
        let total = stats.frameCount + stats.pendingFrames
        let start = entryIndex.scannedCount
        if start == 0, total > 0 {
            entryIndex.add(await wax.frameMetasIncludingPending())
        } else if start < total {
            let new = await wax.frameMetasIncludingPending(frameIds: Array(start..<total))
            entryIndex.add(new.values.sorted { $0.id < $1.id })
        }
        return entryIndex
    }

    /// The memory or fact with this ID, in whatever state, if it is `user`'s.
    func entryFrame(_ id: MemoryID, user: String?) async -> FrameMeta? {
        guard let frame = await entryFrame(id), frame.entryUser == user else { return nil }
        return frame
    }

    package func entryFrame(_ id: MemoryID) async -> FrameMeta? {
        let index = await currentEntryIndex()
        var frameId = index.storedFrameId(of: id)
        if frameId == nil, !index.framesWithoutStoredID.isEmpty {
            let unhashed = await wax.frameMetasIncludingPending(frameIds: index.framesWithoutStoredID)
            entryIndex.addDerivedIDs(of: unhashed.values.sorted { $0.id < $1.id })
            frameId = entryIndex.storedFrameId(of: id)
        }
        guard let frameId else { return nil }
        return await wax.frameMetasIncludingPending(frameIds: [frameId])[frameId]
    }

    /// Every version of the entry that still has its text, oldest first.
    func entryVersions(of id: MemoryID) async -> [FrameMeta] {
        var versions: [FrameMeta] = []
        for version in await currentEntryIndex().versions(of: id) {
            if let frame = await entryFrame(version), frame.status == .active {
                versions.append(frame)
            }
        }
        return versions.sorted { $0.id < $1.id }
    }

    /// The IDs of the entries that `frameIds` are, or are parts of.
    package func memoryIDs(ofFrames frameIds: [UInt64]) async -> [UInt64: MemoryID] {
        await rootFrames(ofFrames: frameIds).mapValues { MemoryID(document: $0) }
    }

    /// The document that each of `frameIds` is, or is a part of, found through `parentId`.
    /// Frames that are not in the store are left out.
    package func rootFrames(ofFrames frameIds: [UInt64]) async -> [UInt64: FrameMeta] {
        var roots = Dictionary(frameIds.map { ($0, $0) }, uniquingKeysWith: { first, _ in first })
        var found: [UInt64: FrameMeta] = [:]
        while !roots.isEmpty {
            let frames = await wax.frameMetasIncludingPending(frameIds: Array(Set(roots.values)))
            var parents: [UInt64: UInt64] = [:]
            for (frameId, root) in roots {
                guard let frame = frames[root] else { continue }
                // Parents are always older, so this ends.
                if let parent = frame.parentId, parent < root {
                    parents[frameId] = parent
                } else {
                    found[frameId] = frame
                }
            }
            roots = parents
        }
        return found
    }

    /// What keeps other people's entries out of a search for `user`. Empty when the store has
    /// only the default person's, so those stores search exactly as they did before users.
    package func userFilter(_ user: String?, includeSurrogates: Bool) async -> FrameFilter {
        let index = await currentEntryIndex()
        guard user != nil || index.namedUserFrameCount > 0 else {
            return FrameFilter(includeSurrogates: includeSurrogates)
        }
        return FrameFilter(
            includeSurrogates: includeSurrogates,
            metadataFilter: MetadataFilter(
                acceptedValues: [EntryMetadata.user: [user ?? MetadataFilter.unsetValue]]
            ),
            knownRejectedFrameCount: index.otherUsersFrameCount(for: user)
        )
    }

    /// The first of `frameIds` that is missing or belongs to someone other than `user`.
    package func firstFrame(in frameIds: [UInt64], notOf user: String) async -> UInt64? {
        let frames = await wax.frameMetasIncludingPending(frameIds: frameIds)
        return frameIds.first { frames[$0]?.entryUser != user }
    }

    package struct StoredMemory: Sendable, Equatable {
        package var id: MemoryID
        package var text: String
        package var savedAtMs: Int64
        package var metadata: [String: String]
        package var deviceOnly: Bool
    }

    /// `user`'s live memories, newest first, without facts.
    package func memories(user: String?, limit: Int, before: MemoryID?) async throws -> [StoredMemory] {
        guard limit > 0 else { return [] }
        let index = await currentEntryIndex()
        // Of two memories saved in one millisecond, the one stored first is older, also
        // after a correction stored it again.
        func position(_ frame: FrameMeta) -> (savedAtMs: Int64, firstFrameId: UInt64) {
            (
                frame.milliseconds(MemoryMetadataKeys.createdAtMs) ?? frame.timestamp,
                index.firstFrameId(of: frame)
            )
        }
        var frames = await wax.frameMetasIncludingPending()
            .filter { $0.isLive && $0.isEntryRoot && $0.role == .document && $0.kind == nil && $0.entryUser == user }
        if let before {
            guard let last = await entryFrame(before, user: user) else { throw Memory.EntryError.notFound(before) }
            let end = position(last)
            frames.removeAll { position($0) >= end }
        }
        let positioned = frames.map { (frame: $0, position: position($0)) }
            .sorted { $0.position > $1.position }
        var memories: [StoredMemory] = []
        for (frame, position) in positioned.prefix(limit) {
            let stored = try await storedText(of: frame)
            let metadata = frame.metadata?.entries ?? [:]
            let id = MemoryID(document: frame)
            let text = RelativeDateMetadata.originalText(stored, metadata: metadata) ?? stored
            memories.append(StoredMemory(
                id: id,
                text: index.redactedRanges[id] == nil ? text : EntryText.closingGaps(in: text),
                savedAtMs: position.savedAtMs,
                metadata: metadata,
                deviceOnly: frame.isDeviceOnly
            ))
        }
        return memories
    }

    /// Every fact that is not forgotten, for every user.
    package func storedFacts() async throws -> [StoredFact] {
        let index = await currentEntryIndex()
        guard !index.factFrameIds.isEmpty else { return [] }
        let frames = await wax.frameMetasIncludingPending(frameIds: index.factFrameIds)
        let active = index.factFrameIds.compactMap { frames[$0] }.filter { $0.status == .active }
        var contents = try await wax.frameContents(frameIds: active.map(\.id))
        var facts: [StoredFact] = []
        for frame in active {
            let id = MemoryID(document: frame)
            guard !index.forgottenIDs.contains(id) else { continue }
            let content = if let content = contents.removeValue(forKey: frame.id) {
                content
            } else {
                try await wax.frameContentIncludingPending(frameId: frame.id)
            }
            let closing = index.closings[id]
            facts.append(StoredFact(
                id: id,
                frameId: frame.id,
                statement: String(decoding: content, as: UTF8.self),
                key: frame.entry(EntryMetadata.factKey),
                user: frame.entryUser,
                validFromMs: frame.milliseconds(EntryMetadata.validFrom) ?? frame.timestamp,
                validToMs: closing?.endMs ?? frame.milliseconds(EntryMetadata.validTo),
                learnedAtMs: frame.milliseconds(EntryMetadata.learnedAt) ?? frame.timestamp,
                author: frame.entry(EntryMetadata.author).flatMap(FactAuthor.init) ?? .model,
                writer: frame.entry(EntryMetadata.writer) ?? EntryMetadata.appWriter,
                sources: FactSourceReference.decodeList(frame.entry(EntryMetadata.sources)),
                deviceOnly: frame.isDeviceOnly,
                isLive: closing == nil && frame.isLive
            ))
        }
        return facts
    }

    /// The words a fact came from: `nil` when the source is gone, and a `nil` quote when the
    /// fact names no words or they were cut since.
    package func quotedSource(
        _ source: FactSourceReference
    ) async throws -> (id: MemoryID, quote: String?)? {
        guard let frame = await entryFrame(source.id), frame.status == .active else { return nil }
        guard let range = source.range,
              !(await currentEntryIndex().redactedRanges[source.id] ?? []).contains(where: range.overlaps) else {
            return (source.id, nil)
        }
        return (source.id, EntryText.text(in: range, of: try await storedText(of: frame)))
    }

    func storedText(of frame: FrameMeta) async throws -> String {
        String(decoding: try await wax.frameContentIncludingPending(frameId: frame.id), as: UTF8.self)
    }

    /// What the last ``EntryBatch`` with this progress name saved.
    package func entryProgress(named name: String) async throws -> Data? {
        let frameIds = await currentEntryIndex().progressFrameIds[name] ?? []
        let frames = await wax.frameMetasIncludingPending(frameIds: frameIds)
        guard let latest = frameIds.last(where: { frames[$0]?.status == .active }) else { return nil }
        return try await wax.frameContentIncludingPending(frameId: latest)
    }
}
