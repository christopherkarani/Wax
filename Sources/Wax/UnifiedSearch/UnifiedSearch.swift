import Foundation
import WaxCore
import WaxTextSearch
import WaxVectorSearch

/// Fused (or single-lane) hit before metadata filtering and preview loading.
struct UnifiedSearchBaseResult {
    let frameId: UInt64
    let score: Float
    let sources: [SearchResponse.Source]
    let rankingDiagnostics: SearchResponse.RankingDiagnostics?
}

package extension Wax {
    func search(_ request: SearchRequest) async throws -> SearchResponse {
        try await search(request, engineOverrides: nil)
    }
}

extension Wax {
    func search(
        _ request: SearchRequest,
        engineOverrides: UnifiedSearchEngineOverrides?
    ) async throws -> SearchResponse {
        let requestedTopK = max(0, request.topK)
        if requestedTopK == 0 {
            return SearchResponse(results: [])
        }

        // Ranking/explanation passes share request.nowMs so semantic adjustments
        // agree within one search. asOfMs is a structured-fact cutoff, not ranking-now.
        let plan = SearchPlan.make(request)
        let filter = request.frameFilter ?? FrameFilter()
        let engines = try await searchEngines(for: request, plan: plan, overrides: engineOverrides)
        let lanes = try await runSearchLanes(request, plan: plan, filter: filter, engines: engines)

        let hits = Self.appendingAllowlistedFrames(
            of: filter,
            to: Self.fuseSearchLanes(lanes, request: request, plan: plan),
            request: request
        )
        let matches = await matchingFrames(
            in: hits,
            request: request,
            filter: filter,
            limit: plan.exactIntentWindow ?? requestedTopK
        )
        var results = try await searchResults(for: matches, snippets: lanes.snippets, request: request)
        results = await rerankSearchResults(results, request: request, plan: plan)
        if results.count > requestedTopK {
            results = Array(results.prefix(requestedTopK))
        }

        if results.isEmpty, request.allowTimelineFallback {
            results = await timelineFallbackResults(request: request, filter: filter, nowMs: request.nowMs)
        }

        return SearchResponse(results: results, vectorSearchTimedOut: lanes.vectorTimedOut)
    }
}
