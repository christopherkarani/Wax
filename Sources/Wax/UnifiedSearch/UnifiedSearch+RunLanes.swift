import Foundation
import WaxCore
import WaxTextSearch
import WaxVectorSearch

/// What each lane found, best first.
struct UnifiedSearchLanes {
    let text: [TextSearchResult]
    /// No frame matched the whole query, so the text hits hold only some of its words.
    let textIsORFallbackOnly: Bool
    let vector: [(frameId: UInt64, score: Float)]
    let vectorTimedOut: Bool
    let structured: [UInt64]
    let timeline: [UInt64]

    var snippets: [UInt64: String] {
        text.reduce(into: [:]) { snippets, result in
            guard let snippet = result.snippet, !snippet.isEmpty else { return }
            snippets[result.frameId] = snippet
        }
    }
}

extension Wax {
    /// Runs the text, vector and structured lanes side by side, then the timeline.
    func runSearchLanes(
        _ request: SearchRequest,
        plan: SearchPlan,
        filter: FrameFilter,
        engines: UnifiedSearchEngines
    ) async throws -> UnifiedSearchLanes {
        async let textLane = Self.runTextLane(plan: plan, engine: engines.text)
        async let vectorLane = Self.runVectorLane(request, plan: plan, engine: engines.vector)
        async let structuredLane = Self.runStructuredLane(request, plan: plan, engine: engines.structured)

        let text = try await textLane
        let vector = try await vectorLane
        let structured = try await structuredLane
        return UnifiedSearchLanes(
            text: text.results,
            textIsORFallbackOnly: text.isORFallbackOnly,
            vector: vector.results.sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.frameId < rhs.frameId
            },
            vectorTimedOut: vector.timedOut,
            structured: structured,
            timeline: await runTimelineLane(request, plan: plan, filter: filter)
        )
    }

    private static func runTextLane(
        plan: SearchPlan,
        engine: FTS5SearchEngine?
    ) async throws -> (results: [TextSearchResult], isORFallbackOnly: Bool) {
        guard plan.includeText, let engine, let trimmedQuery = plan.trimmedQuery, !trimmedQuery.isEmpty else {
            return ([], false)
        }
        // Empty MATCH plans (stopwords / operators only) must not fall back to
        // the raw user string — FTS5 would interpret AND/OR/NOT/NEAR as syntax.
        guard let matchPlan = plan.matchPlan else {
            return ([], false)
        }
        let limit = plan.candidateLimit
        let queryTokenCount = matchPlan.tokenCount

        do {
            let base = try await engine.search(matchQuery: matchPlan.primaryMatch, topK: limit)
            guard let fallbackQuery = matchPlan.fallbackMatch else {
                return (Array(base.prefix(limit)), false)
            }
            let fallback = try await engine.search(matchQuery: fallbackQuery, topK: limit)
            if base.isEmpty {
                return (
                    scoredAsORFallbackOnly(Array(fallback.prefix(limit)), tokenCount: queryTokenCount),
                    true
                )
            }
            return (
                appendingORFallback(fallback, to: base, limit: limit, tokenCount: queryTokenCount),
                false
            )
        } catch {
            guard let fallbackQuery = matchPlan.fallbackMatch else {
                throw error
            }
            let fallback = try await engine.search(matchQuery: fallbackQuery, topK: limit)
            return (scoredAsORFallbackOnly(fallback, tokenCount: queryTokenCount), true)
        }
    }

    /// Fills `base` up to `limit` with the fallback hits it doesn't hold yet.
    private static func appendingORFallback(
        _ fallback: [TextSearchResult],
        to base: [TextSearchResult],
        limit: Int,
        tokenCount: Int
    ) -> [TextSearchResult] {
        if base.count >= limit { return Array(base.prefix(limit)) }

        var seen = Set(base.map(\.frameId))
        var combined = base
        combined.reserveCapacity(limit)
        for candidate in fallback {
            guard seen.insert(candidate.frameId).inserted else { continue }
            combined.append(scoredAsORFallbackOnly(candidate, tokenCount: tokenCount))
            if combined.count >= limit { break }
        }
        return combined
    }

    private static func runVectorLane(
        _ request: SearchRequest,
        plan: SearchPlan,
        engine: UnifiedSearchEngines.Vector?
    ) async throws -> (results: [(frameId: UInt64, score: Float)], timedOut: Bool) {
        guard plan.includeVector, let engine, let embedding = request.lane.embedding, !embedding.isEmpty else {
            return ([], false)
        }
        let limit = plan.candidateLimit
        guard let timeout = request.vectorSearchTimeout else {
            return (try await engine.search(vector: embedding, topK: limit), false)
        }
        do {
            let results = try await AsyncTimeout.run(timeout: timeout, operation: "vector search") {
                try await engine.search(vector: embedding, topK: limit)
            }
            return (results, false)
        } catch let error as AsyncTimeout.TimeoutError {
            // Hybrid/text modes can degrade to non-vector lanes; vectorOnly should fail hard.
            if case .vectorOnly = request.lane {
                throw error
            }
            WaxDiagnostics.logSwallowed(
                error,
                context: "unified search vector lane timeout",
                fallback: "fall back to non-vector lanes"
            )
            return ([], true)
        }
    }

    private static func runStructuredLane(
        _ request: SearchRequest,
        plan: SearchPlan,
        engine: FTS5SearchEngine?
    ) async throws -> [UInt64] {
        guard let trimmedQuery = plan.trimmedQuery, !trimmedQuery.isEmpty else { return [] }
        let options = request.structuredMemory
        guard options.weight > 0,
              options.maxEntityCandidates > 0,
              options.maxFacts > 0,
              options.maxEvidenceFrames > 0,
              let engine
        else { return [] }

        // Without any entity alias no candidate can resolve; skip the per-token queries.
        guard try await engine.hasEntityAliases() else { return [] }
        let candidates = try await structuredEntityCandidates(
            query: trimmedQuery,
            engine: engine,
            maxCandidates: options.maxEntityCandidates
        )
        guard !candidates.isEmpty else { return [] }

        return try await engine.evidenceFrameIds(
            subjectKeys: candidates,
            asOf: StructuredMemoryAsOf(asOfMs: request.asOfMs),
            maxFacts: options.maxFacts,
            maxFrames: options.maxEvidenceFrames,
            requireEvidenceSpan: options.requireEvidenceSpan
        )
    }

    /// Only hybrid fusion reads the recency lane, and the timeline walks every frame, so
    /// single-lane searches skip it.
    private func runTimelineLane(
        _ request: SearchRequest,
        plan: SearchPlan,
        filter: FrameFilter
    ) async -> [UInt64] {
        guard case .hybrid = request.lane, plan.queryType == .temporal, plan.weights.temporal > 0 else {
            return []
        }
        let query = TimelineQuery(
            limit: max(plan.candidateLimit, request.timelineFallbackLimit),
            order: .reverseChronological,
            after: request.timeRange?.after,
            before: request.timeRange?.before,
            includeDeleted: filter.includeDeleted,
            includeSuperseded: filter.includeSuperseded
        )
        return await timeline(query)
            .filter { filter.includeSurrogates || FrameKind(rawKind: $0.kind) != .surrogate }
            .map(\.id)
    }
}
