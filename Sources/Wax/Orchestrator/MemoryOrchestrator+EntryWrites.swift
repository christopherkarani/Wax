import Foundation
import WaxCore

extension MemoryOrchestrator {
    /// Applies `operation` in one commit: on a throw, or if the process stops before this
    /// returns, the store is as it was. Other writes and flushes wait for it; reads do not.
    ///
    /// Returns one outcome per fact for ``EntryOperation/learn(_:)`` and
    /// ``EntryOperation/write(_:)``, the new version for ``EntryOperation/correct(_:text:user:resolvesRelativeDates:)``,
    /// and nothing for the others.
    @discardableResult
    package func perform(_ operation: EntryOperation) async throws -> [FactOutcome] {
        try beginWrite()
        defer { endWrite() }
        return try await flushMutex.withLock { [self] in
            try await performSerialized(operation)
        }
    }

    private func performSerialized(_ operation: EntryOperation) async throws -> [FactOutcome] {
        lastWriteActivityAt = .now
        try await openFrameImport()
        let attached = await embedderSnapshotForWrite()
        var plan = EntryPlan(
            nowMs: nowProvider(),
            embedderIsAttached: attached != nil,
            firstFrameId: await wax.stats().frameCount
        )
        let outcomes: [FactOutcome]
        do {
            outcomes = try await self.plan(operation, into: &plan)
            guard !plan.isEmpty else {
                await wax.abandonFrameImport()
                return outcomes
            }
            try await writeImportWindow(
                plan.frames,
                firstFrameId: plan.firstFrameId,
                repairEmbeddings: [],
                embedder: config.enableVectorSearch ? attached : nil,
                additions: &plan.additions
            )
            try await wax.importRetirements(superseding: plan.supersedes, deleting: plan.deletedFrameIds)
            try await commitImport(
                texts: plan.additions.texts,
                additions: plan.additions,
                deletedFrameIds: plan.deletedFrameIds
            )
        } catch {
            await session.abandonImportTextIndexing()
            await wax.abandonFrameImport()
            throw error
        }
        await didCommitImport(plan.additions)
        if !plan.deletedFrameIds.isEmpty {
            await removeForgottenWordsFromTextIndex()
        }
        lastWriteActivityAt = .now
        return outcomes
    }

    /// Searches already skip the deleted frames. Staging the text index again drops their
    /// words from it, and this commits that instead of leaving it to the next write.
    private func removeForgottenWordsFromTextIndex() async {
        do {
            try await session.commit()
        } catch {
            WaxDiagnostics.logSwallowed(
                error,
                context: "text index commit after forgetting",
                fallback: "the forgotten words leave the text index with the next commit"
            )
        }
    }

    private func plan(_ operation: EntryOperation, into plan: inout EntryPlan) async throws -> [FactOutcome] {
        switch operation {
        case .learn(let draft):
            return [try await planFact(draft, mayReplacePersonsFacts: true, into: &plan)]
        case .write(let batch):
            return try await planBatch(batch, into: &plan)
        case .correct(let id, let text, let user, let resolvesRelativeDates):
            return [.written(try await planCorrection(
                of: id,
                text: text,
                user: user,
                resolvesRelativeDates: resolvesRelativeDates,
                into: &plan
            ))]
        case .forget(let id, let user):
            try await planForgetting(id, user: user, into: &plan)
            return []
        case .forgetEverything(let user):
            for frame in await wax.frameMetasIncludingPending()
            where frame.isEntryRoot && frame.status == .active && frame.entryUser == user {
                await planForgetting(frame, into: &plan)
            }
            return []
        }
    }

    /// A new ID that sorts after every one this store handle made before. Of two facts learned
    /// in one millisecond, the ID decides which is current, here and on other devices.
    private func mintMemoryID(atMs nowMs: Int64) -> MemoryID {
        var id = MemoryID(date: Date(timeIntervalSince1970: Double(nowMs) / 1000))
        if let last = lastMintedMemoryID, id <= last { id = last.successor }
        lastMintedMemoryID = id
        return id
    }

    // MARK: - Facts

    private func planBatch(_ batch: EntryBatch, into plan: inout EntryPlan) async throws -> [FactOutcome] {
        var outcomes: [FactOutcome] = []
        for draft in batch.facts {
            outcomes.append(try await planFact(draft, mayReplacePersonsFacts: false, into: &plan))
        }
        for closing in batch.closings {
            guard let fact = try await facts(for: &plan).first(where: { $0.id == closing.id }),
                  fact.isLive, fact.author != .person else { continue }
            await close(fact, endMs: closing.endMs, replacement: nil, in: &plan)
        }
        if let progress = batch.progress {
            plan.delete(await currentEntryIndex().progressFrameIds[progress.name] ?? [])
            plan.appendSystemFrame(
                kind: EntryMetadata.progressKind,
                content: progress.data,
                entries: [EntryMetadata.progressName: progress.name, EntryMetadata.deviceOnly: "true"]
            )
        }
        return outcomes
    }

    private func facts(for plan: inout EntryPlan) async throws -> [StoredFact] {
        if let facts = plan.facts { return facts }
        let facts = try await storedFacts()
        plan.facts = facts
        return facts
    }

    private func planFact(
        _ draft: FactDraft,
        mayReplacePersonsFacts: Bool,
        into plan: inout EntryPlan
    ) async throws -> FactOutcome {
        let statement = draft.statement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !statement.isEmpty else { throw Memory.EntryError.emptyText }
        var fact = StoredFact(
            id: mintMemoryID(atMs: plan.nowMs),
            frameId: 0,
            statement: statement,
            key: draft.key.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 },
            user: draft.user,
            validFromMs: draft.validFromMs ?? plan.nowMs,
            validToMs: draft.validToMs,
            learnedAtMs: plan.nowMs,
            author: draft.author,
            writer: draft.writer,
            sources: [],
            deviceOnly: draft.deviceOnly,
            isLive: true
        )
        var newestSourceMs: Int64?
        for source in draft.sources {
            guard let frame = await entryFrame(source.id, user: draft.user) else {
                throw Memory.EntryError.notFound(source.id)
            }
            // A person can correct a memory while a background writer reads it. A fact from
            // the old wording would outlive the correction.
            if !mayReplacePersonsFacts, frame.supersededBy != nil { continue }
            guard let reference = try await reference(to: source, in: frame) else { continue }
            if !fact.sources.contains(reference) { fact.sources.append(reference) }
            fact.deviceOnly = fact.deviceOnly || frame.isDeviceOnly
            newestSourceMs = max(newestSourceMs ?? .min, frame.timestamp)
        }
        guard draft.sources.isEmpty || !fact.sources.isEmpty else {
            if mayReplacePersonsFacts { throw Memory.EntryError.notFound(draft.sources[0].id) }
            return .sourcesForgotten
        }
        if draft.validFromMs == nil, let newestSourceMs { fact.validFromMs = newestSourceMs }

        let known = try await facts(for: &plan).filter { $0.user == fact.user }
        let rivals = fact.comparableKey.map { key in known.filter { $0.isLive && $0.comparableKey == key } } ?? []
        if let same = known.first(where: { other in
            other.states(statement) && (fact.key == nil || other.comparableKey == fact.comparableKey)
                && (other.isLive || Self.covers(other, fact.validFromMs))
        }) {
            guard same.isLive, !fact.sources.allSatisfy(same.sources.contains),
                  mayReplacePersonsFacts || same.author != .person else { return .existing(same.id) }
            // The same fact, heard again. The version that also names the new source keeps it
            // alive if the old source is forgotten.
            fact.key = same.key
            fact.sources = same.sources + fact.sources.filter { !same.sources.contains($0) }
            fact.validFromMs = min(same.validFromMs, fact.validFromMs)
            fact.author = same.author
            fact.deviceOnly = same.deviceOnly || fact.deviceOnly
            fact = try await append(fact, correcting: same.id, to: &plan)
            await close(same, endMs: fact.validFromMs, replacement: fact.frameId, in: &plan)
            return .written(fact.id)
        }
        if !mayReplacePersonsFacts, let persons = rivals.first(where: { $0.author == .person }) {
            return .keptPersonsFact(persons.id)
        }

        let beaten = rivals.filter { fact.takesPrecedence(over: $0) }
        let winners = rivals.filter { !fact.takesPrecedence(over: $0) }
        fact = try await append(fact, replacing: beaten.first?.id, to: &plan)
        for rival in beaten {
            await close(rival, endMs: fact.validFromMs, replacement: fact.frameId, in: &plan)
        }
        if let end = (winners.map(\.validFromMs) + [fact.validToMs].compactMap { $0 }).min(),
           !winners.isEmpty || end <= plan.nowMs {
            // It was already over when it was learned.
            await close(fact, endMs: end, replacement: nil, in: &plan)
        }
        return .written(fact.id)
    }

    private static func covers(_ fact: StoredFact, _ timeMs: Int64) -> Bool {
        fact.validFromMs <= timeMs && timeMs < (fact.validToMs ?? .max)
    }

    /// Finds a draft's words in its source. `nil` when the source or those words were
    /// forgotten; throws when the words were never in it.
    private func reference(
        to source: FactDraft.Source,
        in frame: FrameMeta
    ) async throws -> FactSourceReference? {
        guard frame.status == .active else { return nil }
        switch source.location {
        case .whole:
            return FactSourceReference(id: source.id)
        case .quote(let quote):
            guard let range = EntryText.range(
                of: quote,
                in: try await storedText(of: frame),
                metadata: frame.metadata?.entries ?? [:]
            ) else { throw Memory.EntryError.quoteNotFound(quote, in: source.id) }
            return FactSourceReference(id: source.id, range: range)
        case .range(let range):
            let cuts = await currentEntryIndex().redactedRanges[source.id] ?? []
            guard !cuts.contains(where: range.overlaps),
                  EntryText.text(in: range, of: try await storedText(of: frame)) != nil else { return nil }
            return FactSourceReference(id: source.id, range: range)
        }
    }

    /// Adds the frames of `fact` to the plan and returns it with its frame number.
    private func append(
        _ fact: StoredFact,
        correcting corrected: MemoryID? = nil,
        replacing replaced: MemoryID? = nil,
        to plan: inout EntryPlan
    ) async throws -> StoredFact {
        var entries: [String: String] = [
            MemoryID.metadataKey: fact.id.description,
            MemoryMetadataKeys.createdAtMs: String(fact.learnedAtMs),
            EntryMetadata.validFrom: String(fact.validFromMs),
            EntryMetadata.learnedAt: String(fact.learnedAtMs),
            EntryMetadata.author: fact.author.rawValue,
            EntryMetadata.writer: fact.writer,
        ]
        entries[EntryMetadata.factKey] = fact.key
        entries[EntryMetadata.user] = fact.user
        entries[EntryMetadata.validTo] = fact.validToMs.map(String.init)
        entries[EntryMetadata.replaces] = corrected?.description
        entries[EntryMetadata.factReplaces] = replaced?.description
        if !fact.sources.isEmpty {
            entries[EntryMetadata.sources] = fact.sources.map(\.encoded).joined(separator: "\n")
        }
        if fact.deviceOnly { entries[EntryMetadata.deviceOnly] = "true" }
        var fact = fact
        fact.frameId = try await appendDocument(
            fact.statement,
            entries: entries,
            kind: EntryMetadata.factKind,
            timestampMs: plan.nowMs,
            to: &plan
        )
        plan.facts?.append(fact)
        return fact
    }

    private func appendDocument(
        _ text: String,
        entries: [String: String],
        kind: String?,
        timestampMs: Int64,
        to plan: inout EntryPlan
    ) async throws -> UInt64 {
        let content = Data(text.utf8)
        let frameId = plan.nextFrameId
        plan.append(try documentFrames(
            content: content,
            chunks: await ingestChunks(for: text),
            documentMetadata: rememberDocumentMetadata(entries, contentHash: ContentHasher.hash(content).hexString),
            callerMetadata: entries,
            kind: kind,
            timestampMs: timestampMs,
            firstFrameId: frameId,
            embedderIsAttached: plan.embedderIsAttached,
            additions: &plan.additions
        ))
        return frameId
    }

    private func close(
        _ fact: StoredFact,
        endMs: Int64,
        replacement: UInt64?,
        in plan: inout EntryPlan
    ) async {
        plan.close(
            fact.id,
            frameIds: await frames(of: fact.frameId, in: plan),
            deviceOnly: fact.deviceOnly,
            endMs: endMs,
            replacement: replacement
        )
    }

    /// A document's frame and those derived from it, for a stored or a planned document.
    private func frames(of frameId: UInt64, in plan: EntryPlan) async -> [UInt64] {
        guard frameId >= plan.firstFrameId else {
            return await currentEntryIndex().frameWithDescendants(frameId)
        }
        let chunks = plan.frames.enumerated()
            .filter { $0.element.options.parentId == frameId }
            .map { plan.firstFrameId + UInt64($0.offset) }
        return [frameId] + chunks
    }

    // MARK: - Correcting

    private func planCorrection(
        of id: MemoryID,
        text: String,
        user: String?,
        resolvesRelativeDates: Bool,
        into plan: inout EntryPlan
    ) async throws -> MemoryID {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw Memory.EntryError.emptyText }
        guard await entryFrame(id, user: user) != nil else { throw Memory.EntryError.notFound(id) }
        let versions = await entryVersions(of: id)
        // The version asked for if nothing corrected it, otherwise the newest that nothing did.
        let corrected = Set(versions.compactMap { $0.entry(EntryMetadata.replaces) })
        let newest = versions.filter { !corrected.contains(MemoryID(document: $0).description) }
        guard let current = newest.first(where: { MemoryID(document: $0) == id }) ?? newest.last else {
            throw Memory.EntryError.notFound(id)
        }
        await closeCorrectedVersions(before: current, among: versions, into: &plan)
        return current.kind == EntryMetadata.factKind
            ? try await planFactCorrection(of: MemoryID(document: current), text: text, into: &plan)
            : try await planMemoryCorrection(
                of: current,
                text: text,
                resolvesRelativeDates: resolvesRelativeDates,
                into: &plan
            )
    }

    /// Closes the versions that led to `current` and are still live. A correction from another
    /// device can sync before the close that came with it, and the person must not see the old
    /// text beside the new one until that close arrives.
    private func closeCorrectedVersions(
        before current: FrameMeta,
        among versions: [FrameMeta],
        into plan: inout EntryPlan
    ) async {
        let byID = Dictionary(versions.map { (MemoryID(document: $0), $0) }, uniquingKeysWith: { _, last in last })
        var seen: Set<MemoryID> = [MemoryID(document: current)]
        var next = current
        while let id = next.entry(EntryMetadata.replaces).flatMap(MemoryID.init),
              seen.insert(id).inserted, let older = byID[id] {
            if older.isLive {
                plan.close(
                    id,
                    frameIds: await frames(of: older.id, in: plan),
                    deviceOnly: older.isDeviceOnly,
                    endMs: older.kind == EntryMetadata.factKind ? next.milliseconds(EntryMetadata.validFrom) : nil,
                    replacement: nil
                )
            }
            next = older
        }
    }

    private func planFactCorrection(
        of id: MemoryID,
        text: String,
        into plan: inout EntryPlan
    ) async throws -> MemoryID {
        guard let old = try await facts(for: &plan).first(where: { $0.id == id }) else {
            throw Memory.EntryError.notFound(id)
        }
        guard old.statement != text else { return id }
        var fact = old
        fact.id = mintMemoryID(atMs: plan.nowMs)
        fact.statement = text
        fact.author = .person
        fact.writer = EntryMetadata.appWriter
        fact.learnedAtMs = plan.nowMs
        guard old.isLive else {
            // What was true then is reworded; what is true now stays.
            fact = try await append(fact, correcting: id, to: &plan)
            await close(old, endMs: old.validToMs ?? plan.nowMs, replacement: fact.frameId, in: &plan)
            await close(fact, endMs: old.validToMs ?? plan.nowMs, replacement: nil, in: &plan)
            return fact.id
        }
        // A fact learned with a future start keeps it: it must not end before it began.
        fact.validFromMs = max(plan.nowMs, old.validFromMs)
        fact = try await append(fact, correcting: id, to: &plan)
        await close(old, endMs: fact.validFromMs, replacement: fact.frameId, in: &plan)
        return fact.id
    }

    private func planMemoryCorrection(
        of old: FrameMeta,
        text: String,
        resolvesRelativeDates: Bool,
        into plan: inout EntryPlan
    ) async throws -> MemoryID {
        let oldID = MemoryID(document: old)
        var entries = Self.callerEntries(of: old)
        // The new words are the person's.
        entries[SharedClaim.sourceKey] = nil
        let stored = try await storedText(of: old)
        guard text != stored,
              text != RelativeDateMetadata.originalText(stored, metadata: old.metadata?.entries ?? [:]) else {
            return oldID
        }
        let id = mintMemoryID(atMs: plan.nowMs)
        entries[MemoryID.metadataKey] = id.description
        entries[EntryMetadata.replaces] = oldID.description
        let prepared = resolvesRelativeDates
            ? try RelativeDateMetadata.prepare(text, metadata: entries)
            : (text: text, metadata: entries)
        let frameId = try await appendDocument(
            prepared.text,
            entries: prepared.metadata,
            kind: old.kind,
            timestampMs: old.timestamp,
            to: &plan
        )
        plan.close(
            oldID,
            frameIds: await frames(of: old.id, in: plan),
            deviceOnly: old.isDeviceOnly,
            endMs: nil,
            replacement: frameId
        )

        // Facts a background writer took from the old words alone may be wrong now. It reads
        // the new version again.
        let versions = await currentEntryIndex().versions(of: oldID)
        for fact in try await facts(for: &plan)
        where fact.isLive && fact.author == .model && fact.writer != EntryMetadata.appWriter
            && !fact.sources.isEmpty && fact.sources.allSatisfy({ versions.contains($0.id) }) {
            await close(fact, endMs: plan.nowMs, replacement: nil, in: &plan)
        }
        return id
    }

    /// The metadata a new version of `frame` keeps: everything but what describes the old one.
    package static func callerEntries(of frame: FrameMeta) -> [String: String] {
        var entries = frame.metadata?.entries ?? [:]
        for key in [
            MemoryID.metadataKey, contentHashMetadataKey,
            RelativeDateMetadata.observedDayKey, RelativeDateMetadata.insertionsKey,
            EntryMetadata.replaces, EntryMetadata.redactionsApplied,
        ] {
            entries[key] = nil
        }
        return entries
    }

    // MARK: - Forgetting

    private func planForgetting(_ id: MemoryID, user: String?, into plan: inout EntryPlan) async throws {
        guard let frame = await entryFrame(id, user: user) else {
            // Forgotten on another device before it ever got here.
            if await currentEntryIndex().forgottenIDs.contains(id) { return }
            throw Memory.EntryError.notFound(id)
        }
        let versions = await entryVersions(of: id)
        var sources: [FactSourceReference] = []
        for version in versions {
            await planForgetting(version, into: &plan)
            sources += FactSourceReference.decodeList(version.entry(EntryMetadata.sources))
        }
        await planForgettingMissingVersions(of: id, like: frame, into: &plan)
        if frame.kind == EntryMetadata.factKind {
            try await planCuttingWords(of: sources, into: &plan)
        }
        try await planForgettingFactsWithoutSources(into: &plan)
    }

    /// Forgets the versions this device knows only by ID, because another version names them and
    /// they have not synced yet. Their text would otherwise stay on the other devices.
    private func planForgettingMissingVersions(
        of id: MemoryID,
        like frame: FrameMeta,
        into plan: inout EntryPlan
    ) async {
        let index = await currentEntryIndex()
        for version in index.versions(of: id) where !index.forgottenIDs.contains(version) {
            guard await entryFrame(version) == nil else { continue }
            plan.forget(version, frameIds: [], deviceOnly: frame.isDeviceOnly)
        }
    }

    private func planForgetting(_ frame: FrameMeta, into plan: inout EntryPlan) async {
        plan.forget(
            MemoryID(document: frame),
            frameIds: await frames(of: frame.id, in: plan),
            deviceOnly: frame.isDeviceOnly
        )
    }

    /// Removes a forgotten fact's words from every version of the memories it came from. A
    /// source without quoted words goes as a whole, as does one with no other words.
    private func planCuttingWords(of sources: [FactSourceReference], into plan: inout EntryPlan) async throws {
        var handled: Set<MemoryID> = []
        for source in sources where !handled.contains(source.id) {
            let index = await currentEntryIndex()
            let ids = index.versions(of: source.id)
            handled.formUnion(ids)
            let versions = await entryVersions(of: source.id)
            var words: Set<String> = []
            var forgetsWhole = false
            for reference in sources where ids.contains(reference.id) {
                guard let range = reference.range else {
                    forgetsWhole = true
                    continue
                }
                // Already cut when another fact was forgotten.
                guard !(index.redactedRanges[reference.id] ?? []).contains(where: { $0.contains(range) }),
                      let frame = versions.first(where: { MemoryID(document: $0) == reference.id }),
                      let quote = EntryText.text(in: range, of: try await storedText(of: frame)) else { continue }
                words.insert(quote)
            }

            var rewrites: [(version: FrameMeta, ranges: [Range<Int>], text: String)] = []
            for version in versions where !forgetsWhole {
                let stored = try await storedText(of: version)
                let ranges = words.flatMap { EntryText.occurrences(of: $0, in: stored) }
                guard !ranges.isEmpty else { continue }
                if let text = EntryText.blanking(ranges, in: stored) {
                    rewrites.append((version, ranges, text))
                } else if version.isLive {
                    forgetsWhole = true
                } else {
                    await planForgetting(version, into: &plan)
                }
            }
            if forgetsWhole {
                for version in versions { await planForgetting(version, into: &plan) }
                if let known = versions.first {
                    await planForgettingMissingVersions(of: source.id, like: known, into: &plan)
                }
                continue
            }
            for (version, ranges, text) in rewrites {
                let id = MemoryID(document: version)
                var entries = version.metadata?.entries ?? [:]
                entries[MemoryID.metadataKey] = id.description
                entries[EntryMetadata.redactionsApplied] = ByteRange.encodeList(
                    ((index.redactedRanges[id] ?? []) + ranges).sorted { $0.lowerBound < $1.lowerBound }
                )
                let frameId = try await appendDocument(
                    text,
                    entries: entries,
                    kind: version.kind,
                    timestampMs: version.timestamp,
                    to: &plan
                )
                plan.redact(
                    id,
                    ranges: ranges.sorted { $0.lowerBound < $1.lowerBound },
                    frameIds: await frames(of: version.id, in: plan),
                    rewritten: Array(frameId..<plan.nextFrameId),
                    deviceOnly: version.isDeviceOnly,
                    isLive: version.isLive,
                    hasClosing: index.closings[id] != nil
                )
            }
        }
    }

    /// A fact goes with the last memory it came from. A source this store never had does not
    /// count as forgotten: it may still arrive from another device.
    private func planForgettingFactsWithoutSources(into plan: inout EntryPlan) async throws {
        let index = await currentEntryIndex()
        for fact in try await facts(for: &plan) where !fact.sources.isEmpty {
            var hasSource = false
            var lostSource = false
            for source in fact.sources where !hasSource {
                let versions = index.versions(of: source.id)
                if versions.isDisjoint(with: plan.forgottenIDs) {
                    hasSource = versions.isDisjoint(with: index.forgottenIDs)
                } else {
                    lostSource = true
                    let remaining = await entryVersions(of: source.id).contains { !plan.isDeleted($0.id) }
                    hasSource = remaining || !versions.isDisjoint(with: plan.redactedIDs)
                }
            }
            guard lostSource, !hasSource else { continue }
            plan.forget(
                fact.id,
                frameIds: await frames(of: fact.frameId, in: plan),
                deviceOnly: fact.deviceOnly
            )
        }
    }
}
