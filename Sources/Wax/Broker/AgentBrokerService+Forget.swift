import Foundation
import WaxCore

/// Explicit retirement of durable memory: `forget` and `remember(supersedes:)`.
///
/// Every agent that shares the store reads durable memory, so a wrong or stale
/// note written by one agent misleads all of them until something retires it.
/// Auto-supersede only catches near-duplicate rewrites; these paths let an agent
/// retire a memory it knows is wrong, by the `memory_id` recall returned.
extension AgentBrokerService {
    func forget(_ command: BrokerCommand.Forget) async throws -> AgentBrokerValue {
        // A superseded memory is still stored, and include_superseded and
        // recall(ids:) can still read it, so forget must reach it too: it is the
        // only way to remove text that leaked a secret before it was corrected.
        let frameID = try await retirableDurableFrameID(command.memoryID, verb: "forget", allowSuperseded: true)
        let olderVersions = await supersededPredecessors(of: frameID)
        try await longTermMemory.delete(frameId: frameID)
        let memoryID = BrokerMemoryID.durable(frameID: frameID).wire
        var display = "Forgot \(memoryID). It no longer appears in recall or search."
        var payload: [String: AgentBrokerValue] = [
            "status": .string("ok"),
            "committed": .bool(true),
            "forgotten": .bool(true),
            "memory_id": .string(memoryID),
            "frame_id": .from(frameID),
        ]
        if !olderVersions.isEmpty {
            // Forgetting a correction does not reach what it corrected; say so,
            // so a caller removing leaked text knows the older copies remain.
            let wires = olderVersions.map { BrokerMemoryID.durable(frameID: $0).wire }
            payload["superseded_versions"] = .array(wires.map(AgentBrokerValue.string))
            display += " It had superseded \(wires.joined(separator: ", ")), which "
                + (wires.count == 1 ? "is" : "are")
                + " still stored (readable with include_superseded); forget "
                + (wires.count == 1 ? "it" : "them")
                + " too to remove that text."
        }
        payload["display_text"] = .string(display)
        return .object(payload)
    }

    /// Live (not forgotten) document frames that `frameID` superseded.
    func supersededPredecessors(of frameID: UInt64) async -> [UInt64] {
        await longTermMemory.wax.frameMetasIncludingPending()
            .filter { $0.supersededBy == frameID && $0.status == .active && $0.role == .document }
            .map(\.id)
            .sorted()
    }

    /// Retires `target` in favour of the memory a remember just wrote. The new
    /// memory is already committed, so a failure here is reported in the payload
    /// instead of failing the remember.
    func applyExplicitSupersede(
        target targetFrameID: UInt64,
        rememberPayload: AgentBrokerValue,
        memory: MemoryOrchestrator
    ) async -> AgentBrokerValue {
        guard var object = rememberPayload.objectValue else { return rememberPayload }
        let targetMemoryID = BrokerMemoryID.durable(frameID: targetFrameID).wire
        guard let rawNewFrameID = object["frame_id"]?.intValue, rawNewFrameID >= 0 else {
            object["supersede_error"] = .string("remember returned no frame_id; \(targetMemoryID) stays active")
            return .object(object)
        }
        let newFrameID = UInt64(rawNewFrameID)
        guard newFrameID != targetFrameID else {
            // Deduplicated onto the memory it meant to correct: nothing changed.
            object["supersede_error"] = .string(
                "content is identical to \(targetMemoryID); nothing was superseded"
            )
            return .object(object)
        }
        do {
            let pending = await memory.wax.frameMetasIncludingPending(frameIds: [targetFrameID])
            if let meta = pending[targetFrameID], meta.supersededBy != nil || meta.status != .active {
                // Auto-supersede already retired it while this remember ran.
                object["superseded"] = .string(targetMemoryID)
                return .object(object)
            }
            try await memory.wax.supersede(supersededId: targetFrameID, supersedingId: newFrameID)
            try await memory.flush()
            object["superseded"] = .string(targetMemoryID)
            if let error = await shareCorrection(of: targetFrameID, by: newFrameID) {
                object["share_error"] = .string(error)
            }
        } catch {
            object["supersede_error"] = .string(
                "remember committed but \(targetMemoryID) stays active: \(error.localizedDescription)"
            )
        }
        return .object(object)
    }

    /// Resolves `memoryID` to a live, unlocked durable document frame, or
    /// throws a validation error naming why it cannot be retired. A superseded
    /// frame is refused unless `allowSuperseded` (forget), since superseding it
    /// again would change nothing.
    func retirableDurableFrameID(
        _ memoryID: BrokerMemoryID,
        verb: String,
        allowSuperseded: Bool = false,
        allowLocked: Bool = false
    ) async throws -> UInt64 {
        guard case .durable(let rawFrameID) = memoryID else {
            throw BrokerValidationError.invalid(
                "\(verb) needs a durable memory_id (durable:<frame>); working and episodic memory ends with its session"
            )
        }
        let meta: FrameMeta
        do {
            let frameID = try await canonicalDocumentFrameID(for: rawFrameID, memory: longTermMemory)
            meta = try await longTermMemory.wax.frameMetaIncludingPending(frameId: frameID)
        } catch {
            throw BrokerValidationError.invalid("No durable memory found for memory_id \(memoryID.wire)")
        }
        let wire = BrokerMemoryID.durable(frameID: meta.id).wire
        guard meta.role == .document else {
            throw BrokerValidationError.invalid("memory_id \(wire) is not a memory document")
        }
        guard meta.status == .active else {
            throw BrokerValidationError.invalid("memory_id \(wire) is already retired: it was forgotten")
        }
        if let supersededBy = meta.supersededBy, !allowSuperseded {
            throw BrokerValidationError.invalid(
                "memory_id \(wire) is already retired: \(BrokerMemoryID.durable(frameID: supersededBy).wire) superseded it"
            )
        }
        let metadata = meta.metadata?.entries ?? [:]
        if !allowLocked, metadata[MemoryMetadataKeys.durability] == MemoryDurability.locked.rawValue {
            throw BrokerValidationError.invalid(
                "memory_id \(wire) is locked; locked memories are protected from \(verb). Ask the user before changing it."
            )
        }
        return meta.id
    }
}
