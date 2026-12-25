import Foundation
import WaxCore
import WaxVectorSearch

extension MemoryOrchestrator {
    /// Documents an import plans, embeds and writes at a time.
    static let importWindowSize = 1_024

    /// How many times an import flushes and retries when writes that were already in flight
    /// keep landing between its flush and the start of the import.
    private static let importOpenAttempts = 8

    /// A document an import writes.
    struct ImportDocument: Sendable {
        /// What a frame keeps from the device that first saved it. A document with an origin is
        /// written as given: never matched to a stored duplicate or stamped with this session.
        struct Origin: Sendable {
            var savedAtMs: Int64
            var kind: String?
            var role: FrameRole = .document
        }

        var text: String
        var metadata: [String: String]
        var origin: Origin?
    }

    /// A frame an import writes, before its embedding (if any) is known.
    /// Internal only because of the file split.
    struct ImportFrame {
        let content: Data
        var options: FrameMetaSubset
        /// Text the frame is indexed under; `nil` for frames that are not searchable.
        let searchText: String?
        /// Whether the frame's text is embedded, and its vector identity stamped on it.
        let embedsWithIdentity: Bool
        /// The frame's save time; `nil` for now.
        var timestampMs: Int64?
    }

    /// Everything an import adds, gathered across its windows.
    /// Internal only because of the file split.
    struct ImportAdditions {
        /// Text of the new searchable frames: indexed window by window, then enriched.
        var texts: [(frameId: UInt64, text: String)] = []
        /// Text of stored documents the import indexes because their index entry is missing.
        var repairTexts: [(frameId: UInt64, text: String)] = []
        var hasVectors = false
        var wroteTextOnly = false
    }

    /// What the dedup probe compares: content hash and comparable metadata.
    private struct ImportKey: Hashable {
        let contentHash: String
        let metadata: [String: String]

        init(contentHash: String, docMeta: Metadata) {
            self.contentHash = contentHash
            self.metadata = RememberDedup.comparableMetadata(docMeta.entries)
        }
    }

    /// Writes `documents` as ``remember(batch:)`` would, but as one atomic commit outside the
    /// WAL: nothing is visible or durable until it returns, and on a throw the store is as it
    /// was. Flushes pending writes first. Flushes and other writes wait for it; reads do not.
    @discardableResult
    package func importDocuments(_ documents: [(text: String, metadata: [String: String])]) async throws -> [UInt64] {
        guard !documents.isEmpty else { return [] }
        try beginWrite()
        defer { endWrite() }
        return try await importDocumentsAdmitted(documents.map {
            ImportDocument(text: $0.text, metadata: $0.metadata)
        })
    }

    /// ``importDocuments(_:)`` for a caller that already holds a write admission.
    /// Internal only because of the file split.
    func importDocumentsAdmitted(_ documents: [ImportDocument]) async throws -> [UInt64] {
        try await flushMutex.withLock { [self] in
            try await importDocumentsSerialized(documents)
        }
    }

    private func importDocumentsSerialized(
        _ documents: [ImportDocument]
    ) async throws -> [UInt64] {
        lastWriteActivityAt = .now
        try await openFrameImport()
        var additions = ImportAdditions()
        let ids: [UInt64]
        do {
            ids = try await writeImport(documents, additions: &additions)
            // The new frames' text was indexed as the windows were written.
            try await commitImport(texts: additions.repairTexts, additions: additions)
        } catch {
            await session.abandonImportTextIndexing()
            await wax.abandonFrameImport()
            throw error
        }
        await didCommitImport(additions)
        lastWriteActivityAt = .now
        return ids
    }

    /// Commits the open import. `texts` are indexed now, on top of any indexed before.
    /// Internal only because of the file split.
    func commitImport(
        texts: [(frameId: UInt64, text: String)],
        additions: ImportAdditions,
        deletedFrameIds: [UInt64] = []
    ) async throws {
        var binding: MemoryBinding?
        if additions.hasVectors, let embedder = readyEmbedderSnapshot {
            try await session.ensureVectorEngine(
                dimensions: embedder.dimensions,
                metric: VectorMetric(embedder.similarity)
            )
            // The binding is replaced only after every live frame is re-embedded.
            if supersededVectorsReason == nil {
                binding = embedder.identity.map { MemoryBindingCompatibility.binding(from: $0) }
            }
        }
        try await session.commitFrameImport(
            texts: texts,
            hasVectors: additions.hasVectors,
            memoryBinding: binding,
            deletedFrameIds: deletedFrameIds
        )
        if let binding, !binding.isEmpty {
            markMemoryBindingEnsured()
        }
    }

    /// Internal only because of the file split.
    func didCommitImport(_ additions: ImportAdditions) async {
        if additions.wroteTextOnly {
            switch embedderLifecycle {
            case .loading:
                embedderLifecycle = .loading(wroteTextOnly: true)
            case .ready(let attached, _):
                // Attached during the import, so its coverage scan missed these frames.
                embedderLifecycle = .ready(
                    attached: attached,
                    degradedReason: supersededVectorsReason ?? Self.missingVectorsReason
                )
                scheduleAutomaticEmbeddingBackfillIfReady()
            case .disabled, .unavailable:
                break
            }
        }
        if let enrichmentPipeline {
            do {
                for item in additions.texts {
                    try await enrichmentPipeline.enqueue(EnrichmentTask(frameId: item.frameId, text: item.text))
                }
            } catch {
                // The import is committed; enrichment is best-effort metadata on top of it.
                WaxDiagnostics.logSwallowed(
                    error,
                    context: "import enrichment enqueue",
                    fallback: "imported frames stay searchable without enrichment frames"
                )
            }
        }
    }

    /// Commits pending writes, then opens the store's frame import.
    /// Internal only because of the file split.
    func openFrameImport() async throws {
        for _ in 0..<Self.importOpenAttempts {
            try await flushSerialized()
            if try await wax.beginFrameImport() { return }
        }
        throw WaxError.io("import could not start: writes kept landing after each flush")
    }

    /// Plans, embeds and writes the documents window by window into the open import, and
    /// returns one frame ID per document.
    ///
    /// Each window's text is indexed, in order, while the next window is planned and
    /// written: at 100k documents that indexing took about a second of the commit. Text
    /// searches wait from the first window's indexing to the end of the commit.
    private func writeImport(
        _ documents: [ImportDocument],
        additions: inout ImportAdditions
    ) async throws -> [UInt64] {
        let (windowTexts, indexing) = AsyncStream.makeStream(of: [(frameId: UInt64, text: String)].self)
        let session = self.session
        return try await withThrowingTaskGroup(of: Int.self) { (group: inout ThrowingTaskGroup<Int, any Error>) -> [UInt64] in
            group.addTask {
                var indexed = 0
                for await batch in windowTexts {
                    try await session.indexImportTexts(
                        frameIds: batch.map(\.frameId),
                        texts: batch.map(\.text)
                    )
                    indexed += batch.count
                }
                return indexed
            }
            // On a throw the indexing task ends after its current batch, which
            // `abandonImportTextIndexing` then removes with the rest.
            defer { indexing.finish() }
            let ids = try await writeImportWindows(documents, additions: &additions, indexing: indexing)
            indexing.finish()
            let indexed = try await group.next() ?? 0
            // A cancelled task stops reading the stream without an error; committing then
            // would publish frames whose text is not indexed.
            guard indexed == additions.texts.count else { throw CancellationError() }
            return ids
        }
    }

    private func writeImportWindows(
        _ documents: [ImportDocument],
        additions: inout ImportAdditions,
        indexing: AsyncStream<[(frameId: UInt64, text: String)]>.Continuation
    ) async throws -> [UInt64] {
        let attached = await embedderSnapshotForWrite()
        let embedder = config.enableVectorSearch ? attached : nil
        var nextFrameId = await wax.stats().frameCount
        var seen: [ImportKey: UInt64] = [:]
        var ids: [UInt64] = []
        ids.reserveCapacity(documents.count)

        for start in stride(from: 0, to: documents.count, by: Self.importWindowSize) {
            let window = documents[start..<min(start + Self.importWindowSize, documents.count)]
            var frames: [ImportFrame] = []
            var repairEmbeddings: [(frameId: UInt64, text: String)] = []
            let windowChunks = await ingestChunks(forEach: window.map(\.text))
            for (document, chunks) in zip(window, windowChunks) {
                let id = try await planImport(
                    document,
                    chunks: chunks,
                    firstFrameId: nextFrameId + UInt64(frames.count),
                    attached: attached,
                    seen: &seen,
                    frames: &frames,
                    repairEmbeddings: &repairEmbeddings,
                    additions: &additions
                )
                ids.append(id)
            }
            let indexedBefore = additions.texts.count
            try await writeImportWindow(
                frames,
                firstFrameId: nextFrameId,
                repairEmbeddings: repairEmbeddings,
                embedder: embedder,
                additions: &additions
            )
            indexing.yield(Array(additions.texts[indexedBefore...]))
            nextFrameId += UInt64(frames.count)
        }
        return ids
    }

    /// Appends the frames `document` adds to `frames` (numbered from `firstFrameId`), and
    /// returns its frame ID: what ``remember(_:metadata:)`` would return for it now.
    /// `chunks` is `ingestChunks(for: document.text)`, chunked with the rest of the window.
    private func planImport(
        _ document: ImportDocument,
        chunks: [String],
        firstFrameId: UInt64,
        attached: (any EmbeddingProvider)?,
        seen: inout [ImportKey: UInt64],
        frames: inout [ImportFrame],
        repairEmbeddings: inout [(frameId: UInt64, text: String)],
        additions: inout ImportAdditions
    ) async throws -> UInt64 {
        let content = Data(document.text.utf8)
        let contentHash = ContentHasher.hash(content).hexString
        if let origin = document.origin {
            return try planImport(
                document,
                origin: origin,
                contentHash: contentHash,
                chunks: chunks,
                firstFrameId: firstFrameId,
                attached: attached,
                frames: &frames,
                additions: &additions
            )
        }
        let docMeta = rememberDocumentMetadata(document.metadata, contentHash: contentHash)
        let key = ImportKey(contentHash: contentHash, docMeta: docMeta)
        if let earlier = seen[key] { return earlier }

        if let existing = await wax.rememberDedupProbe(
            contentHash: contentHash,
            metadata: docMeta.entries,
            expectedChunkCount: chunks.count,
            embeddingIdentity: Self.rememberDedupEmbeddingIdentity(from: attached?.identity)
        ) {
            if existing.isComplete {
                seen[key] = existing.documentId
                return existing.documentId
            }
            if let text = chunks.count == 1 ? chunks[0] : existing.singleChunkText {
                let repair = await singleChunkDocumentRepair(documentId: existing.documentId, text: text)
                if repair.indexText {
                    additions.repairTexts.append((existing.documentId, text))
                }
                if repair.embed {
                    if attached != nil {
                        repairEmbeddings.append((existing.documentId, text))
                    } else {
                        try allowTextOnlyImport()
                        additions.wroteTextOnly = true
                    }
                }
                seen[key] = existing.documentId
                return existing.documentId
            }
        }

        seen[key] = firstFrameId
        frames += try documentFrames(
            content: content,
            chunks: chunks,
            documentMetadata: docMeta,
            callerMetadata: document.metadata,
            firstFrameId: firstFrameId,
            embedderIsAttached: attached != nil,
            additions: &additions
        )
        return firstFrameId
    }

    private func planImport(
        _ document: ImportDocument,
        origin: ImportDocument.Origin,
        contentHash: String,
        chunks: [String],
        firstFrameId: UInt64,
        attached: (any EmbeddingProvider)?,
        frames: inout [ImportFrame],
        additions: inout ImportAdditions
    ) throws -> UInt64 {
        var docMeta = Metadata(document.metadata)
        if origin.role == .document {
            docMeta.entries[Self.contentHashMetadataKey] = contentHash
        }
        frames += try documentFrames(
            content: Data(document.text.utf8),
            chunks: chunks,
            documentMetadata: docMeta,
            callerMetadata: document.metadata,
            kind: origin.kind,
            role: origin.role,
            timestampMs: origin.savedAtMs,
            firstFrameId: firstFrameId,
            embedderIsAttached: attached != nil,
            additions: &additions
        )
        return firstFrameId
    }

    /// Throws when text can't be saved without a vector. An import that began while the
    /// provider was loading stays text-only if it finishes loading partway;
    /// ``didCommitImport(_:)`` then reports the store degraded until they are backfilled.
    private func allowTextOnlyImport() throws {
        if readyEmbedderSnapshot == nil, requiresEmbedderForSave {
            throw WaxError.missingEmbedder
        }
    }

    /// The frames of one new document, numbered from `firstFrameId`: the document, and its
    /// chunks when it has several. Internal only because of the file split.
    func documentFrames(
        content: Data,
        chunks: [String],
        documentMetadata: Metadata,
        callerMetadata: [String: String],
        kind: String? = nil,
        role: FrameRole = .document,
        timestampMs: Int64? = nil,
        firstFrameId: UInt64,
        embedderIsAttached: Bool,
        additions: inout ImportAdditions
    ) throws -> [ImportFrame] {
        var options = FrameMetaSubset(kind: kind, role: role, metadata: documentMetadata)
        if !chunks.isEmpty, config.enableVectorSearch, !embedderIsAttached {
            try allowTextOnlyImport()
            additions.wroteTextOnly = true
        }
        if chunks.count == 1 {
            options.searchText = chunks[0]
        }
        var frames = [ImportFrame(
            content: content,
            options: options,
            searchText: options.searchText,
            embedsWithIdentity: false,
            timestampMs: timestampMs
        )]
        guard chunks.count > 1 else { return frames }
        let sessionId = documentMetadata.entries["session_id"]
        for (index, chunk) in chunks.enumerated() {
            var options = FrameMetaSubset()
            options.role = .chunk
            options.parentId = firstFrameId
            options.chunkIndex = UInt32(index)
            options.chunkCount = UInt32(chunks.count)
            options.searchText = chunk
            var chunkMeta = Metadata(callerMetadata)
            if let sessionId {
                chunkMeta.entries["session_id"] = sessionId
            }
            options.metadata = chunkMeta
            frames.append(ImportFrame(
                content: Data(chunk.utf8),
                options: options,
                searchText: chunk,
                embedsWithIdentity: true,
                timestampMs: timestampMs
            ))
        }
        return frames
    }

    /// Embeds a window's searchable frames (and the stored documents it repairs), then
    /// writes the frames and vectors into the open import.
    /// Internal only because of the file split.
    func writeImportWindow(
        _ frames: [ImportFrame],
        firstFrameId: UInt64,
        repairEmbeddings: [(frameId: UInt64, text: String)],
        embedder: (any EmbeddingProvider)?,
        additions: inout ImportAdditions
    ) async throws {
        var embedFrameIds: [UInt64] = []
        var embedTexts: [String] = []
        for (offset, frame) in frames.enumerated() {
            guard let text = frame.searchText else { continue }
            let frameId = firstFrameId + UInt64(offset)
            additions.texts.append((frameId, text))
            embedFrameIds.append(frameId)
            embedTexts.append(text)
        }
        embedFrameIds += repairEmbeddings.map(\.frameId)
        embedTexts += repairEmbeddings.map(\.text)

        var vectors: [[Float]] = []
        if let embedder, !embedTexts.isEmpty {
            vectors.reserveCapacity(embedTexts.count)
            let batchSize = max(1, config.ingestBatchSize)
            for start in stride(from: 0, to: embedTexts.count, by: batchSize) {
                vectors += try await Self.prepareEmbeddingsBatchOptimized(
                    chunks: Array(embedTexts[start..<min(start + batchSize, embedTexts.count)]),
                    attached: embedder,
                    cache: embeddingCache,
                    timeout: config.ingestEmbeddingTimeout
                )
            }
        }
        let vectorByFrameId: [UInt64: [Float]] = vectors.isEmpty
            ? [:]
            : Dictionary(zip(embedFrameIds, vectors), uniquingKeysWith: { (first: [Float], _: [Float]) -> [Float] in first })

        var options: [FrameMetaSubset] = []
        options.reserveCapacity(frames.count)
        for (offset, frame) in frames.enumerated() {
            guard frame.embedsWithIdentity,
                  let identity = embedder?.identity,
                  let vector = vectorByFrameId[firstFrameId + UInt64(offset)] else {
                options.append(frame.options)
                continue
            }
            options.append(try WaxSession.mergeOptions(frame.options, identity: identity, embeddingCount: vector.count))
        }
        let written = try await wax.importFrames(
            frames.map(\.content),
            options: options,
            timestampsMs: frames.map(\.timestampMs)
        )
        guard written == (0..<frames.count).map({ firstFrameId + UInt64($0) }) else {
            throw WaxError.io("import wrote frames \(written.first.map(String.init) ?? "none")... but planned them from \(firstFrameId)")
        }
        if !vectors.isEmpty {
            try await wax.importEmbeddings(frameIds: embedFrameIds, vectors: vectors)
            additions.hasVectors = true
        }
    }
}
