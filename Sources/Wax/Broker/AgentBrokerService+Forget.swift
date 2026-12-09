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
        let frameID = try await retirableDurableFrameID(command.memoryID, verb: "forget")
        try await longTermMemory.delete(frameId: frameID)
        let memoryID = MemoryID.durable(frameID: frameID).wire
        return .object([
            "status": .string("ok"),
            "committed": .bool(true),
            "forgotten": .bool(true),
            "memory_id": .string(memoryID),
            "frame_id": .from(frameID),
            "display_text": .string("Forgot \(memoryID). It no longer appears in recall or search."),
        ])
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
        let targetMemoryID = MemoryID.durable(frameID: targetFrameID).wire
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
        } catch {
            object["supersede_error"] = .string(
                "remember committed but \(targetMemoryID) stays active: \(error.localizedDescription)"
            )
        }
        return .object(object)
    }

    /// Resolves `memoryID` to an active, unlocked durable document frame, or
    /// throws a validation error naming why it cannot be retired.
    func retirableDurableFrameID(_ memoryID: MemoryID, verb: String) async throws -> UInt64 {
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
        let wire = MemoryID.durable(frameID: meta.id).wire
        guard meta.role == .document else {
            throw BrokerValidationError.invalid("memory_id \(wire) is not a memory document")
        }
        guard meta.status == .active, meta.supersededBy == nil else {
            throw BrokerValidationError.invalid("memory_id \(wire) is already retired")
        }
        let metadata = meta.metadata?.entries ?? [:]
        if metadata[MemoryMetadataKeys.durability] == MemoryDurability.locked.rawValue {
            throw BrokerValidationError.invalid(
                "memory_id \(wire) is locked; locked memories are protected from \(verb). Ask the user before changing it."
            )
        }
        return meta.id
    }
}
