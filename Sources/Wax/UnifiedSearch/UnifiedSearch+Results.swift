import Foundation
import WaxCore
import WaxTextSearch
import WaxVectorSearch

/// A hit whose frame passed the filter.
struct UnifiedSearchMatch {
    let hit: UnifiedSearchBaseResult
    let metadata: [String: String]
}

extension Wax {
    /// The first `limit` hits whose frames pass the filter and haven't expired.
    func matchingFrames(
        in hits: [UnifiedSearchBaseResult],
        request: SearchRequest,
        filter: FrameFilter,
        limit: Int
    ) async -> [UnifiedSearchMatch] {
        // Building a dictionary costs more than single lookups for a few hits.
        let prefetched: [UInt64: FrameMeta]? = if hits.count >= max(1, request.metadataLoadingThreshold) {
            await frameMetasIncludingPending(frameIds: hits.map(\.frameId))
        } else {
            nil
        }

        var matches: [UnifiedSearchMatch] = []
        matches.reserveCapacity(min(limit, hits.count))
        for hit in hits {
            let found = if let prefetched {
                prefetched[hit.frameId]
            } else {
                await searchedFrameMeta(hit.frameId)
            }
            guard let meta = found else { continue }
            guard Self.passesFrameFilter(
                meta: meta,
                frameId: hit.frameId,
                score: hit.score,
                request: request,
                filter: filter
            ) else { continue }
            // Expired memories are dropped by semantic rerank; skip them
            // here so they do not consume topK slots.
            guard !Self.isExpiredMemory(meta: meta, nowMs: request.nowMs) else { continue }

            matches.append(UnifiedSearchMatch(hit: hit, metadata: meta.metadata?.entries ?? [:]))
            if matches.count >= limit { break }
        }
        return matches
    }

    private func searchedFrameMeta(_ frameId: UInt64) async -> FrameMeta? {
        do {
            return try await frameMetaIncludingPending(frameId: frameId)
        } catch {
            WaxDiagnostics.logSwallowed(
                error,
                context: "unified search frame metadata lookup",
                fallback: "skip result without metadata"
            )
            return nil
        }
    }

    /// Results with their text: the snippet that matched, or else the frame's opening.
    func searchResults(
        for matches: [UnifiedSearchMatch],
        snippets: [UInt64: String],
        request: SearchRequest
    ) async throws -> [SearchResponse.Result] {
        let previews = try await framePreviews(
            frameIds: matches.map(\.hit.frameId).filter { snippets[$0] == nil },
            maxBytes: request.previewMaxBytes
        )
        let diagnosticsTopK = request.enableRankingDiagnostics ? max(1, request.rankingDiagnosticsTopK) : 0

        return matches.enumerated().map { index, match in
            let hit = match.hit
            let rankingDiagnostics = index < diagnosticsTopK ? hit.rankingDiagnostics : nil
            return SearchResponse.Result(
                frameId: hit.frameId,
                score: hit.score,
                previewText: snippets[hit.frameId]
                    ?? previews[hit.frameId].flatMap { String(data: $0, encoding: .utf8) },
                sources: hit.sources,
                rankingDiagnostics: rankingDiagnostics,
                metadata: match.metadata,
                explanations: Self.baseExplanations(
                    sources: hit.sources,
                    rankingDiagnostics: rankingDiagnostics,
                    metadata: match.metadata,
                    scopeContext: request.scopeContext,
                    nowMs: request.nowMs
                )
            )
        }
    }

    func rerankSearchResults(
        _ results: [SearchResponse.Result],
        request: SearchRequest,
        plan: SearchPlan
    ) async -> [SearchResponse.Result] {
        let query = plan.trimmedQuery.flatMap { $0.isEmpty ? nil : $0 }
        let window = min(max(SearchPlan.boundedMultiply(request.topK, by: 3), 12), 48)
        var reranked = results

        if let query {
            reranked = UnifiedRanking.intentAwareRerank(
                results: reranked,
                query: query,
                maxWindow: min(max(SearchPlan.boundedMultiply(request.topK, by: 2), 10), 32)
            )
        }
        reranked = UnifiedRanking.semanticMemoryRerank(
            results: reranked,
            scopeContext: request.scopeContext,
            nowMs: request.nowMs,
            maxWindow: window
        )
        if let query {
            let salientTerms = MatchPlan.salientTerms(in: query)
            if !salientTerms.isEmpty {
                let texts = await salientTermTexts(for: Array(reranked.prefix(window)))
                reranked = UnifiedRanking.salientTermRerank(
                    results: reranked,
                    salientTerms: salientTerms,
                    texts: texts,
                    maxWindow: window
                )
            }
            reranked = UnifiedRanking.distinctiveTokenRerank(
                results: reranked,
                query: query,
                nowMs: request.nowMs,
                maxWindow: window
            )
        }
        if let exactIntentWindow = plan.exactIntentWindow, let trimmedQuery = plan.trimmedQuery {
            reranked = UnifiedRanking.identifierExactMatchRerank(
                results: reranked,
                query: trimmedQuery,
                maxWindow: exactIntentWindow
            )
        }
        return reranked
    }
}
