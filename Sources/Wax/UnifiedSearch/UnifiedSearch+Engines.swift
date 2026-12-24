import Foundation
import WaxCore
import WaxTextSearch
import WaxVectorSearch

package struct UnifiedSearchEngineOverrides {
    var textEngine: FTS5SearchEngine? = nil
    /// Test injection. Production search uses `loadedVectorEngine` or the cache enum.
    var vectorEngine: (any VectorSearchEngine)? = nil
    var loadedVectorEngine: LoadedVectorSearchEngine? = nil
    var structuredEngine: FTS5SearchEngine? = nil
}

/// The engines one search runs on. A lane whose engine is missing finds nothing.
struct UnifiedSearchEngines: Sendable {
    enum Vector: Sendable {
        case loaded(LoadedVectorSearchEngine)
        case override(any VectorSearchEngine)

        func search(vector: [Float], topK: Int) async throws -> [(frameId: UInt64, score: Float)] {
            switch self {
            case .loaded(let engine):
                return try await engine.search(vector: vector, topK: topK)
            case .override(let engine):
                return try await engine.search(vector: vector, topK: topK)
            }
        }
    }

    let text: FTS5SearchEngine?
    let vector: Vector?
    let structured: FTS5SearchEngine?
}

extension Wax {
    func searchEngines(
        for request: SearchRequest,
        plan: SearchPlan,
        overrides: UnifiedSearchEngineOverrides?
    ) async throws -> UnifiedSearchEngines {
        let cache = UnifiedSearchEngineCache.shared
        let text: FTS5SearchEngine? = if plan.includeText {
            if let override = overrides?.textEngine {
                override
            } else {
                try await cache.textEngine(for: self)
            }
        } else {
            nil
        }

        let vector: UnifiedSearchEngines.Vector? = if plan.includeVector,
            let embedding = request.lane.embedding, !embedding.isEmpty {
            if let override = overrides?.vectorEngine {
                .override(override)
            } else if let loaded = overrides?.loadedVectorEngine {
                .loaded(loaded)
            } else if let loaded = try await cache.vectorEngine(
                for: self,
                queryEmbeddingDimensions: embedding.count,
                preference: request.vectorEnginePreference
            ) {
                .loaded(loaded)
            } else {
                nil
            }
        } else {
            nil
        }

        let structured: FTS5SearchEngine?
        if let trimmedQuery = plan.trimmedQuery, !trimmedQuery.isEmpty {
            if let override = overrides?.structuredEngine {
                structured = override
            } else if let text {
                structured = text
            } else {
                structured = try await cache.textEngine(for: self)
            }
        } else {
            structured = nil
        }

        return UnifiedSearchEngines(text: text, vector: vector, structured: structured)
    }
}
