import Foundation
import WaxCore

// The names that remember, recall, correct and forget replaced. They keep working until 1.0.

extension Memory {
    @available(*, deprecated, renamed: "RecallOptions")
    public typealias SearchOptions = RecallOptions

    // MARK: Saving

    /// Persist text into memory.
    ///
    /// - Returns: The saved document's frame ID; pass it to ``delete(frameID:)``.
    ///   Saving identical text and metadata again returns the existing ID. Text
    ///   longer than one chunk is also indexed as chunk frames, whose IDs appear
    ///   in search results.
    @available(*, deprecated, renamed: "remember(_:metadata:keepOnDevice:)", message: "Returns a MemoryID, which correct and forget take")
    @discardableResult
    public func save(_ text: String, metadata: [String: String] = [:]) async throws -> UInt64 {
        let prepared = try prepareForSave(text, metadata: metadata)
        return try await updatingSharedFolder {
            try await $0.remember(prepared.text, metadata: prepared.metadata).frameId
        }
    }

    /// Persist many texts that share one metadata dictionary, embedding and writing
    /// them in batches.
    ///
    /// - Returns: One frame ID per text, in input order: what calling
    ///   ``save(_:metadata:)`` for each text in turn would return, including the
    ///   existing ID for a text already stored, or repeated earlier in `texts`.
    ///
    /// Not atomic: if a save throws, texts before it may already be saved. An invalid
    /// `wax.observed_at` in `metadata` throws before anything is written.
    @available(*, deprecated, renamed: "remember(contentsOf:metadata:keepOnDevice:)", message: "Returns a MemoryID, which correct and forget take")
    @discardableResult
    public func save(
        contentsOf texts: some Sequence<String>,
        metadata: [String: String] = [:]
    ) async throws -> [UInt64] {
        try await save(contentsOf: texts.map { (text: $0, metadata: metadata) })
    }

    /// Persist many texts, each with its own metadata, embedding and writing them
    /// in batches.
    ///
    /// - Returns: One frame ID per document, in input order: what calling
    ///   ``save(_:metadata:)`` for each document in turn would return, including the
    ///   existing ID for a document already stored, or repeated earlier in `documents`.
    ///
    /// Not atomic: if a save throws, documents before it may already be saved. An invalid
    /// `wax.observed_at` in any document's metadata throws before anything is written.
    @available(*, deprecated, renamed: "remember(contentsOf:keepOnDevice:)", message: "Returns a MemoryID, which correct and forget take")
    @discardableResult
    public func save(
        contentsOf documents: some Sequence<(text: String, metadata: [String: String])>
    ) async throws -> [UInt64] {
        let prepared = try prepareForSave(documents)
        return try await updatingSharedFolder { try await $0.remember(batch: prepared) }
    }

    /// ``remember(importing:keepOnDevice:)``, returning frame IDs.
    @available(*, deprecated, renamed: "remember(importing:keepOnDevice:)", message: "Returns a MemoryID, which correct and forget take")
    @discardableResult
    public func importDocuments(
        _ documents: some Sequence<(text: String, metadata: [String: String])>
    ) async throws -> [UInt64] {
        let prepared = try prepareForSave(documents)
        return try await updatingSharedFolder { try await $0.importDocuments(prepared) }
    }

    /// Persist multiple texts in one call, in order.
    ///
    /// Not atomic: each text is saved separately. If one save throws, the texts
    /// before it stay saved.
    @available(*, deprecated, message: "Use remember(contentsOf:) with an array")
    public func save<each S: StringProtocol>(_ texts: repeat each S) async throws {
        var copies: [String] = []
        repeat copies.append(String(each texts))
        let ordered = try prepareForSave(copies.map { (text: $0, metadata: [:]) })
        try await updatingSharedFolder { orchestrator in
            for document in ordered {
                _ = try await orchestrator.remember(document.text, metadata: document.metadata)
            }
        }
    }

    // MARK: Searching

    @available(*, deprecated, renamed: "recall(_:options:)")
    public func search(_ query: String, options: SearchOptions = .default) async throws -> Results {
        try await recall(query, options: options)
    }

    @available(*, deprecated, renamed: "recall(_:configure:)")
    public func search(_ query: String, configure: sending (inout SearchOptions) -> Void) async throws -> Results {
        try await recall(query, configure: configure)
    }

    /// Search with an optional strategy and reranker.
    ///
    /// `strategy` is required at the call site (pass `nil` to skip) so this overload
    /// does not collide with ``search(_:options:)``.
    @available(*, deprecated, message: "Set options in recall(_:configure:), and reorder the items it returns")
    public func search(
        _ query: String,
        strategy: (any SearchStrategy)?,
        reranker: (any ResultReranker)? = nil,
        options: SearchOptions = .default
    ) async throws -> Results {
        var resolved = options
        strategy?.configure(&resolved)
        let results = try await search(query, options: resolved)
        guard let reranker else { return results }
        return try await reranker.rerank(query: query, results: results)
    }

    @available(*, deprecated, message: "Set options in recall(_:configure:), and reorder the items it returns")
    @_disfavoredOverload
    public func search<S: SearchStrategy>(
        _ query: String,
        strategy: S,
        options: SearchOptions = .default
    ) async throws -> Results {
        try await search(query, strategy: strategy as any SearchStrategy, options: options)
    }

    @available(*, deprecated, message: "Set options in recall(_:configure:), and reorder the items it returns")
    @_disfavoredOverload
    public func search<S: SearchStrategy, R: ResultReranker>(
        _ query: String,
        strategy: S,
        options: SearchOptions = .default,
        reranker: R
    ) async throws -> Results {
        try await search(
            query,
            strategy: strategy as any SearchStrategy,
            reranker: reranker as any ResultReranker,
            options: options
        )
    }

    // MARK: Deleting

    /// Soft-delete a memory and remove it from enabled search indexes.
    ///
    /// `frameID` is the ID ``save(_:metadata:)`` returned or the `frameId` of a search
    /// result. A long text is stored as a document split into chunks, and a search result
    /// is one of those chunks. Either ID deletes the whole memory: the document, all its
    /// chunks, and frames derived from them. This holds even when the document was
    /// already deleted.
    ///
    /// Used by forget tooling and callers that need to retract a specific frame ID
    /// returned from ``search(_:options:)``.
    @available(*, deprecated, renamed: "forget(_:)", message: "Takes the memoryID of a result. For a frame ID you stored, see memoryID(forFrameID:)")
    public func delete(frameID: UInt64) async throws {
        try await delete(frameIDs: [frameID])
    }
}

extension Memory.RecallOptions {
    @available(*, deprecated, renamed: "limit")
    public var topK: Int {
        get { limit }
        set { limit = newValue }
    }

    @available(*, deprecated, renamed: "init(limit:includeSurrogates:timeRange:mode:maxContextTokens:inferTimeRange:)")
    public init(
        topK: Int,
        includeSurrogates: Bool = false,
        timeRange: Memory.TimeRange? = nil,
        mode: Memory.RetrievalMode? = nil,
        maxContextTokens: Int? = nil,
        inferTimeRange: Bool = true
    ) {
        self.init(
            limit: topK,
            includeSurrogates: includeSurrogates,
            timeRange: timeRange,
            mode: mode,
            maxContextTokens: maxContextTokens,
            inferTimeRange: inferTimeRange
        )
    }
}

@available(*, deprecated, message: "Set options in Memory.recall(_:configure:)")
public protocol SearchStrategy: Sendable {
    func configure(_ options: inout Memory.SearchOptions)
}

@available(*, deprecated, message: "Reorder the items Memory.recall returns, or set Memory.Config.reranking")
public protocol ResultReranker: Sendable {
    func rerank(query: String, results: Memory.Results) async throws -> Memory.Results
}
