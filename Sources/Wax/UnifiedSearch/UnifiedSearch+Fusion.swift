import Foundation
import WaxCore
import WaxTextSearch
import WaxVectorSearch

extension Wax {
    /// Ranks what the lanes found into one list.
    static func fuseSearchLanes(
        _ lanes: UnifiedSearchLanes,
        request: SearchRequest,
        plan: SearchPlan
    ) -> [UnifiedSearchBaseResult] {
        switch request.lane {
        case .textOnly:
            fuseWithStructured(
                lanes.text.map { (frameId: $0.frameId, score: Float($0.score)) },
                source: .text,
                weight: plan.weights.bm25,
                structured: lanes.structured,
                request: request
            )
        case .vectorOnly:
            fuseWithStructured(
                lanes.vector,
                source: .vector,
                weight: plan.weights.vector,
                structured: lanes.structured,
                request: request
            )
        case .hybrid(let alpha, _):
            fuseHybrid(lanes, alpha: alpha, request: request, plan: plan)
        }
    }

    /// One lane plus the structured evidence. Without evidence the lane keeps its own scores.
    private static func fuseWithStructured(
        _ hits: [(frameId: UInt64, score: Float)],
        source: SearchResponse.Source,
        weight: Float,
        structured: [UInt64],
        request: SearchRequest
    ) -> [UnifiedSearchBaseResult] {
        let structuredWeight = max(0, request.structuredMemory.weight)
        let diagnosticsTopK = max(1, request.rankingDiagnosticsTopK)
        guard !structured.isEmpty, structuredWeight > 0 else {
            return singleLaneBaseResults(
                hits,
                source: source,
                weight: 1,
                diagnosticsEnabled: request.enableRankingDiagnostics,
                diagnosticsTopK: diagnosticsTopK
            )
        }

        let (ids, idSet) = frameIDsAndSet(from: hits.lazy.map(\.frameId))
        let fused = HybridSearch.rrfFusionResults(
            lists: [
                (source: source, weight: weight, frameIds: ids),
                (source: .structured, weight: structuredWeight, frameIds: structured),
            ],
            k: request.rrfK,
            includeDiagnostics: request.enableRankingDiagnostics,
            diagnosticsTopK: diagnosticsTopK
        )
        return fused.map { entry in
            let sources = entry.sources.isEmpty
                ? (idSet.contains(entry.frameId) ? [source] : [.structured])
                : entry.sources
            return UnifiedSearchBaseResult(
                frameId: entry.frameId,
                score: entry.score,
                sources: sources,
                rankingDiagnostics: entry.diagnostics
            )
        }
    }

    private static func fuseHybrid(
        _ lanes: UnifiedSearchLanes,
        alpha: Float,
        request: SearchRequest,
        plan: SearchPlan
    ) -> [UnifiedSearchBaseResult] {
        let clampedAlpha = min(1, max(0, alpha))
        let vectorWeight = plan.weights.vector * (1 - clampedAlpha)
        let diagnosticsTopK = max(1, request.rankingDiagnosticsTopK)

        let (textIds, textSet) = frameIDsAndSet(from: lanes.text.lazy.map(\.frameId))
        let (vectorIds, vectorSet) = frameIDsAndSet(from: lanes.vector.lazy.map(\.frameId))
        // Recency only reorders frames that matched the query. Ranking every
        // recent frame pushes unrelated notes above the relevant ones.
        let timelineIds = lanes.timeline.filter { textSet.contains($0) || vectorSet.contains($0) }

        let candidates: [(source: SearchResponse.Source, weight: Float, frameIds: [UInt64])] = [
            (source: .text, weight: plan.weights.bm25 * clampedAlpha, frameIds: textIds),
            (source: .vector, weight: vectorWeight, frameIds: vectorIds),
            (source: .timeline, weight: plan.weights.temporal, frameIds: timelineIds),
            (source: .structured, weight: max(0, request.structuredMemory.weight), frameIds: lanes.structured),
        ]
        let lists = candidates.filter { $0.weight > 0 && !$0.frameIds.isEmpty }

        if lists.count == 1, lists[0].source == .vector {
            // Hybrid with only the vector lane must keep engine similarity.
            // Rank-only RRF collapses 0.95 and 0.20 to the same published 1.0.
            return singleLaneBaseResults(
                lanes.vector,
                source: .vector,
                weight: vectorWeight,
                diagnosticsEnabled: request.enableRankingDiagnostics,
                diagnosticsTopK: diagnosticsTopK
            )
        }

        let fused = HybridSearch.rrfFusionResults(
            lists: lists,
            k: request.rrfK,
            includeDiagnostics: request.enableRankingDiagnostics,
            diagnosticsTopK: diagnosticsTopK
        )

        // Factual identifier path only: exclusive FTS rank-1 must not lose
        // to an exclusive vector neighbor. Skip OR-fallback-only rank-1 even
        // on factual. Semantic/exploratory keep AdaptiveFusion.
        var published = fused.map { ($0.frameId, $0.score) }
        HybridSearch.applyExclusiveTextRank1Floor(
            merged: &published,
            textFrameIds: textIds,
            vectorFrameIds: vectorIds,
            applyFloor: plan.queryType == .factual,
            textRank1IsORFallbackOnly: lanes.textIsORFallbackOnly
        )
        HybridSearch.publishNormalizedRRFScores(
            &published,
            k: request.rrfK,
            totalWeight: lists.reduce(Float(0)) { $0 + max(0, $1.weight) }
        )

        let fusedById = Dictionary(uniqueKeysWithValues: fused.map { ($0.frameId, $0) })
        let laneSets: [(source: SearchResponse.Source, frameIds: Set<UInt64>)] = [
            (source: .text, frameIds: textSet),
            (source: .vector, frameIds: vectorSet),
            (source: .timeline, frameIds: Set(timelineIds)),
            (source: .structured, frameIds: Set(lanes.structured)),
        ]
        return published.compactMap { frameId, score in
            guard let entry = fusedById[frameId] else { return nil }
            let sources = entry.sources.isEmpty
                ? laneSets.filter { $0.frameIds.contains(frameId) }.map(\.source)
                : entry.sources
            return UnifiedSearchBaseResult(
                frameId: frameId,
                score: score,
                sources: sources,
                rankingDiagnostics: entry.diagnostics
            )
        }
    }

    /// For a lexical/vector query, `filters.frame_ids` is an allowlist of
    /// frames to consider, not only a post-filter on FTS hits. Deleted rows
    /// drop out of the text index after a durable reopen; still surface
    /// those IDs so include_deleted / include_superseded can return them.
    /// Constraint-only queries (no text) already rank via timeline — do not
    /// reinsert the allowlist in ID order and scramble that ranking.
    static func appendingAllowlistedFrames(
        of filter: FrameFilter,
        to hits: [UnifiedSearchBaseResult],
        request: SearchRequest
    ) -> [UnifiedSearchBaseResult] {
        let hasLexicalOrVectorQuery = (request.query?.isEmpty == false) || request.lane.hasNonEmptyEmbedding
        guard hasLexicalOrVectorQuery, let allowlist = filter.frameIds, !allowlist.isEmpty else { return hits }
        let seen = Set(hits.map(\.frameId))
        return hits + allowlist.sorted().filter { !seen.contains($0) }.map {
            UnifiedSearchBaseResult(frameId: $0, score: 0, sources: [], rankingDiagnostics: nil)
        }
    }
}
