import Foundation
import Wax

/// Pure hit → `AgentBrokerValue` wire rendering for recall / memory_search / compact.
/// Layered recall I/O and packing stay elsewhere; this only owns presentation keys.
package enum RecallPresent {
    package static func itemKindLabel(_ kind: RAGContext.ItemKind) -> String {
        switch kind {
        case .expanded:
            return "expanded"
        case .surrogate:
            return "surrogate"
        case .snippet:
            return "snippet"
        }
    }

    package static func ageDays(createdAtMs: Int64, nowMs: Int64) -> Int64 {
        guard createdAtMs > 0 else { return 0 }
        return max(0, (nowMs - createdAtMs) / (1000 * 60 * 60 * 24))
    }

    /// Per-hit `stale_hint` flags for a packed result set, in hit order.
    /// See ``StaleHint`` for the rule (same type, same topic, strictly newer).
    package static func staleHints(for hits: [LayeredRecall.Hit]) -> [Bool] {
        StaleHint.flags(for: hits.map { hit in
            StaleHint.Entry(
                memoryType: hit.metadata[MemoryMetadataKeys.type] ?? MemoryType.note.rawValue,
                createdAtMs: hit.timestampMs,
                text: hit.text
            )
        })
    }

    package static func compactHitObject(
        id: String,
        text: String,
        preview: String?,
        metadata: [String: String],
        score: Float,
        createdAtMs: Int64,
        nowMs: Int64
    ) -> [String: AgentBrokerValue] {
        var object: [String: AgentBrokerValue] = [
            "id": .string(id),
            "text": .string(text),
            "score": .double(Double(score)),
        ]
        if createdAtMs > 0 {
            object["created_at_ms"] = .int(createdAtMs)
            object["age_days"] = .int(ageDays(createdAtMs: createdAtMs, nowMs: nowMs))
        }
        if let preview {
            object["preview"] = .string(preview)
        }
        if let project = metadata[MemoryMetadataKeys.project], !project.isEmpty {
            object["project"] = .string(project)
        }
        if let repo = metadata[MemoryMetadataKeys.repo], !repo.isEmpty {
            object["repo"] = .string(repo)
        }
        if let memoryType = metadata[MemoryMetadataKeys.type], !memoryType.isEmpty {
            object["memory_type"] = .string(memoryType)
        }
        if let durability = metadata[MemoryMetadataKeys.durability], !durability.isEmpty {
            object["durability"] = .string(durability)
        }
        if let reviewed = metadata[MemoryMetadataKeys.reviewed] {
            object["reviewed"] = .bool(reviewed.lowercased() == "true")
        }
        if let confidence = metadata[MemoryMetadataKeys.confidence].flatMap(Double.init) {
            object["confidence"] = .double(confidence)
        }
        if let sha = metadata[MemoryMetadataKeys.gitSHA], !sha.isEmpty {
            object["git_sha"] = .string(sha)
        }
        if let branch = metadata[MemoryMetadataKeys.gitBranch], !branch.isEmpty {
            object["git_branch"] = .string(branch)
        }
        if let worktree = metadata[MemoryMetadataKeys.gitWorktree], !worktree.isEmpty {
            object["git_worktree"] = .string(worktree)
        }
        if let status = metadata[MemoryMetadataKeys.checkoutStatus], !status.isEmpty {
            object["checkout_status"] = .string(status)
        }
        if let onThisTree = metadata[MemoryMetadataKeys.onThisTree], !onThisTree.isEmpty {
            object["on_this_tree"] = .string(onThisTree)
        }
        if let host = metadata[MemoryMetadataKeys.host], !host.isEmpty {
            object["host"] = .string(host)
        }
        let files = MemoryFileTags.decode(metadata)
        if !files.isEmpty {
            object["files"] = .array(files.map(AgentBrokerValue.string))
        }
        // How the memory was written without an agent asking (hook, import,
        // llm). Hooks keep machine-written notes out of topic-free slots.
        if let capture = metadata["wax.capture"], !capture.isEmpty {
            object["capture"] = .string(capture)
        }
        return object
    }

    /// Writer and age suffix for recall text, e.g. `3d · claude-code`.
    /// Empty when the hit has neither a timestamp nor a host stamp.
    package static func provenance(metadata: [String: String], createdAtMs: Int64, nowMs: Int64?) -> [String] {
        var parts: [String] = []
        if let nowMs, let age = MemoryHostLabel.age(createdAtMs: createdAtMs, nowMs: nowMs) {
            parts.append(age)
        }
        if let host = metadata[MemoryMetadataKeys.host], !host.isEmpty {
            parts.append(host)
        }
        return parts
    }

    package static func summaryLine(index: Int, hit: LayeredRecall.Hit, nowMs: Int64? = nil) -> String {
        let type = hit.metadata[MemoryMetadataKeys.type] ?? MemoryType.note.rawValue
        let oneLiner = MemorySemantics.summarizeCandidate(hit.text, maxLength: 80)
        var parts = ["\(index). [\(type)] \(oneLiner)"]
        if let sha = hit.metadata[MemoryMetadataKeys.gitSHA], sha.count >= 7 {
            parts.append(String(sha.prefix(7)))
        }
        if let tree = hit.metadata[MemoryMetadataKeys.onThisTree], !tree.isEmpty {
            parts.append(tree)
        }
        parts.append(contentsOf: provenance(metadata: hit.metadata, createdAtMs: hit.timestampMs, nowMs: nowMs))
        return parts.joined(separator: " · ")
    }

    package static func summary(for hits: [LayeredRecall.Hit], nowMs: Int64? = nil) -> String {
        hits.enumerated().map { summaryLine(index: $0.offset + 1, hit: $0.element, nowMs: nowMs) }
            .joined(separator: "\n")
    }

    /// Longest one-line summary in an index line. Keeps a line near 50–100 tokens.
    package static let indexSummaryLength = 140

    /// One index line: `durable:42 · decision · 3d · claude-code · summary`.
    package static func indexLine(_ hit: LayeredRecall.Hit, nowMs: Int64, staleHint: Bool = false) -> String {
        let type = hit.metadata[MemoryMetadataKeys.type] ?? MemoryType.note.rawValue
        var parts = [hit.reference, type]
        parts.append(contentsOf: provenance(metadata: hit.metadata, createdAtMs: hit.timestampMs, nowMs: nowMs))
        if staleHint {
            parts.append("maybe stale")
        }
        parts.append(MemorySemantics.summarizeCandidate(hit.text, maxLength: indexSummaryLength))
        return parts.joined(separator: " · ")
    }

    /// Index-format hit: the id and one line, no body.
    package static func renderIndexHit(
        _ hit: LayeredRecall.Hit,
        nowMs: Int64,
        staleHint: Bool = false
    ) -> AgentBrokerValue {
        .object([
            "id": .string(hit.reference),
            "line": .string(indexLine(hit, nowMs: nowMs, staleHint: staleHint)),
        ])
    }

    /// Hint when this project has no match. The server instructions say never to widen a
    /// recall just because it came back empty, so this must not tell an agent to.
    package static let projectMissNextAction =
        "nothing matched in this project; use scope=global only if the answer may be in another project"

    /// Hint when another project has a stronger match than this one.
    package static let foreignMatchHint =
        "other projects have stronger matches; use scope=global only if the answer may be in one of them"

    /// Follow-up hint on index-format payloads.
    package static let indexNextAction = "recall with ids=[...] for full text of the hits you need"

    package static func renderRecallHit(
        _ hit: LayeredRecall.Hit,
        rank: Int,
        verbose: Bool,
        nowMs: Int64,
        staleHint: Bool = false
    ) -> AgentBrokerValue {
        var object = compactHitObject(
            id: hit.reference,
            text: hit.text,
            preview: nil,
            metadata: hit.metadata,
            score: hit.score,
            createdAtMs: hit.timestampMs,
            nowMs: nowMs
        )
        if staleHint {
            object["stale_hint"] = .bool(true)
        }
        if hit.collapsedCount > 1 {
            object["collapsed_count"] = .from(hit.collapsedCount)
        }
        if hit.horizon == .working {
            object["horizon"] = .string(LayeredRecall.Horizon.working.rawValue)
            if let conversationID = hit.conversationID, !conversationID.isEmpty {
                object["conversation_id"] = .string(conversationID)
            }
        }
        if verbose {
            object["rank"] = .from(rank)
            object["kind"] = .string(itemKindLabel(hit.kind))
            object["frameId"] = .from(hit.frameID)
            object["sources"] = .array(hit.sources.map { .string($0.rawValue) })
            object["metadata"] = .object(hit.metadata.mapValues(AgentBrokerValue.string))
            object["explanations"] = .array(hit.explanations.map(AgentBrokerValue.string))
        }
        return .object(object)
    }

    package static let compactRecallEnvelopeKeysToDrop: Set<String> = [
        "query_embedding_state", "applied_filters", "retrieval_top_k", "search_top_k",
        "total_tokens", "display_text",
    ]

    package static func slimCompactRecallEnvelope(
        _ payload: [String: AgentBrokerValue]
    ) -> [String: AgentBrokerValue] {
        var object = payload
        for key in compactRecallEnvelopeKeysToDrop {
            object.removeValue(forKey: key)
        }
        return object
    }

    package static func renderLayeredMemoryHit(
        _ hit: LayeredRecall.Hit,
        nowMs: Int64
    ) -> AgentBrokerValue {
        var object = compactHitObject(
            id: hit.reference,
            text: hit.text,
            preview: hit.preview,
            metadata: hit.metadata,
            score: hit.score,
            createdAtMs: hit.timestampMs,
            nowMs: nowMs
        )
        object["memory_id"] = .string(hit.reference)
        object["horizon"] = .string(hit.horizon.rawValue)
        object["session_id"] = .from(hit.sessionID?.uuidString)
        object["agent_id"] = .from(hit.agentID)
        object["run_id"] = .from(hit.runID)
        object["frame_id"] = .from(hit.frameID)
        object["explanations"] = .array(hit.explanations.map(AgentBrokerValue.string))
        object["metadata"] = .object(hit.metadata.mapValues(AgentBrokerValue.string))
        return .object(object)
    }

    package static func renderCompactLayeredMemoryHit(
        _ hit: LayeredRecall.Hit,
        nowMs: Int64
    ) -> AgentBrokerValue {
        var object = compactHitObject(
            id: hit.reference,
            text: hit.text,
            preview: hit.preview,
            metadata: hit.metadata,
            score: hit.score,
            createdAtMs: hit.timestampMs,
            nowMs: nowMs
        )
        object["memory_id"] = .string(hit.reference)
        object["frame_id"] = .from(hit.frameID)
        return .object(object)
    }
}
