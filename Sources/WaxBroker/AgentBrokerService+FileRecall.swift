import Foundation
import Wax
import WaxCore

/// `recall(ids:)` and `recall(file:)`: the two recall forms that do not search.
extension AgentBrokerService {
    /// Full text for memory IDs taken from an earlier recall. IDs that no
    /// longer resolve (forgotten, ended session gone) are listed under
    /// `missing` instead of failing the whole call. A superseded memory still
    /// comes back, marked `superseded_by`, as `include_superseded` returns it.
    func recallByIDs(_ command: BrokerCommand.RecallByIDs) async throws -> AgentBrokerValue {
        let nowMs = BrokerClock.nowMs()
        let durableByID = try await durableDocumentsForFetch(command.ids)
        var results: [AgentBrokerValue] = []
        var missing = command.unknown.map(AgentBrokerValue.string)
        var supersededBy: [UInt64: UInt64] = [:]
        for id in command.ids {
            let hit: LayeredRecall.Hit?
            switch id {
            case .durable(let frameID):
                if let document = durableByID[frameID] {
                    await longTermMemory.recordAccess(frameId: frameID)
                    hit = LayeredRecall.Hit(
                        id: id,
                        score: 0,
                        text: document.text,
                        preview: "",
                        metadata: document.metadata,
                        explanations: [],
                        timestampMs: document.timestampMs
                    )
                    supersededBy[frameID] = document.supersededBy
                } else {
                    hit = nil
                }
            case .working, .episodic:
                hit = try? await layeredMemoryGet(reference: id)
            }
            guard let hit else {
                missing.append(.string(id.wire))
                continue
            }
            var object = RecallPresent.compactHitObject(
                id: hit.reference,
                text: hit.text,
                preview: nil,
                metadata: hit.metadata,
                score: hit.score,
                createdAtMs: hit.timestampMs,
                nowMs: nowMs
            )
            object.removeValue(forKey: "score")
            if hit.horizon != .durable {
                object["horizon"] = .string(hit.horizon.rawValue)
            }
            if case .durable(let frameID) = id, let newer = supersededBy[frameID] {
                object["superseded_by"] = .string(BrokerMemoryID.durable(frameID: newer).wire)
            }
            results.append(.object(object))
        }

        var payload: [String: AgentBrokerValue] = [
            "result_count": .from(results.count),
            "results": .array(results),
        ]
        if !missing.isEmpty {
            payload["missing"] = .array(missing)
        }
        return .object(payload)
    }

    /// A fetched durable document: its text, and the memory that superseded it, if any.
    struct FetchedDurableDocument: Sendable {
        var text: String
        var metadata: [String: String]
        var timestampMs: Int64
        var supersededBy: UInt64?
    }

    /// Reads only the requested durable documents, not the whole corpus. Forgotten
    /// frames, chunks and empty payloads are left out; superseded ones are kept.
    func durableDocumentsForFetch(_ ids: [BrokerMemoryID]) async throws -> [UInt64: FetchedDurableDocument] {
        let frameIDs = ids.compactMap { id -> UInt64? in
            if case .durable(let frameID) = id { return frameID }
            return nil
        }
        guard !frameIDs.isEmpty else { return [:] }
        let metas = await longTermMemory.wax.frameMetasIncludingPending(frameIds: frameIDs)
        let readable = metas.values.filter { meta in
            meta.status == .active && meta.role == .document
                && (meta.payloadLength > 0 || meta.supersededBy != nil)
        }
        let contents = try await longTermMemory.wax.frameContents(frameIds: readable.map(\.id))
        var documents: [UInt64: FetchedDurableDocument] = [:]
        for meta in readable {
            // Compaction in 0.1.54 and earlier emptied superseded memories. A short one still
            // has its text here.
            let text = meta.payloadLength > 0
                ? contents[meta.id].flatMap { String(data: $0, encoding: .utf8) }
                : meta.searchText
            guard let text,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                continue
            }
            documents[meta.id] = FetchedDurableDocument(
                text: text,
                metadata: meta.metadata?.entries ?? [:],
                timestampMs: meta.timestamp,
                supersededBy: meta.supersededBy
            )
        }
        return documents
    }

    /// Memories tagged with a file path (`remember(files:)`), newest first.
    ///
    /// Reads durable memory plus live session working lanes, fenced to the
    /// resolved project like default recall. This is a metadata scan, not a
    /// search, so it finds a memory whose text never names the file.
    func recallByFile(_ command: BrokerCommand.RecallByFile) async throws -> AgentBrokerValue {
        let nowMs = BrokerClock.nowMs()
        let context = command.clientCWD.map {
            MemorySemantics.inferScopeContext(currentDirectoryPath: $0)
        } ?? MemoryScopeContext()
        guard let path = MemoryFileTags.normalize(command.path, repoRoot: context.repoRootPath) else {
            throw BrokerValidationError.invalid("file must name a file path")
        }
        let global = command.scope == .global
        let identity = global
            ? LayeredRecall.Identity()
            : LayeredRecall.resolveIdentity(
                explicitProject: command.explicitProject,
                explicitRepo: command.explicitRepo,
                sessionProject: nil,
                sessionRepo: nil,
                inferred: LayeredRecall.Identity(project: context.projectName, repo: context.repoName)
            )

        let taskState = MemoryType.taskState.rawValue
        let include: @Sendable ([String: String]) -> Bool = { metadata in
            guard MemoryFileTags.metadata(metadata, mentions: path) else { return false }
            if metadata[MemoryMetadataKeys.type] == taskState { return false }
            if MemorySemantics.parse(metadata: metadata, nowMs: nowMs).isExpired { return false }
            if global { return true }
            return BrokerRecall.allowsDurableSearchHit(metadata: metadata, identity: identity)
        }

        var hits: [LayeredRecall.Hit] = []
        for document in try await longTermMemory.corpusSourceDocuments(matchingMetadata: include) {
            hits.append(LayeredRecall.Hit(
                id: .durable(frameID: document.frameId),
                score: 0,
                text: document.text,
                preview: "",
                metadata: document.metadata,
                explanations: ["tagged \(path)"],
                timestampMs: document.timestampMs
            ))
        }
        let liveSessions = virtualSessions.live
        for (sessionID, state) in liveSessions {
            let documents: [MemoryOrchestrator.CorpusSourceDocument]
            do {
                documents = try await state.memory.corpusSourceDocuments(matchingMetadata: include)
            } catch {
                WaxDiagnostics.logSwallowed(
                    error,
                    context: "recall(file:) session lane scan",
                    fallback: "that session's tagged notes are left out"
                )
                continue
            }
            for document in documents {
                hits.append(LayeredRecall.Hit(
                    id: .working(sessionID: sessionID, frameID: document.frameId),
                    agentID: state.manifest.agentID,
                    score: 0,
                    text: document.text,
                    preview: "",
                    metadata: document.metadata,
                    explanations: ["tagged \(path)"],
                    timestampMs: document.timestampMs
                ))
            }
        }
        hits.sort { lhs, rhs in
            lhs.timestampMs != rhs.timestampMs ? lhs.timestampMs > rhs.timestampMs : lhs.frameID > rhs.frameID
        }
        let total = hits.count
        hits = Array(hits.prefix(command.limit))
        await longTermMemory.recordImpressions(
            frameIds: hits.filter { $0.horizon == .durable }.map(\.frameID)
        )

        let staleFlags = RecallPresent.staleHints(for: hits)
        let results: [AgentBrokerValue] = hits.enumerated().map { index, hit in
            switch command.format {
            case .index:
                return RecallPresent.renderIndexHit(hit, nowMs: nowMs, staleHint: staleFlags[index])
            case .full:
                return RecallPresent.renderRecallHit(
                    hit,
                    rank: index + 1,
                    verbose: false,
                    nowMs: nowMs,
                    staleHint: staleFlags[index]
                )
            }
        }
        var payload: [String: AgentBrokerValue] = [
            "file": .string(path),
            "result_count": .from(results.count),
            "total_matches": .from(total),
            "limit": .from(command.limit),
            "scope": .string(command.scope.rawValue),
            "project": .from(identity.project),
            "repo": .from(identity.repo),
            "results": .array(results),
        ]
        if command.format == .index {
            payload["format"] = .string(RecallFormat.index.rawValue)
            if !results.isEmpty {
                payload["next_action"] = .string(RecallPresent.indexNextAction)
            }
        }
        return .object(payload)
    }
}
