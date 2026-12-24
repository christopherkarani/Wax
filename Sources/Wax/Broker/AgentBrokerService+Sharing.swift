import Foundation
import WaxCore

/// The folder that the person shares with other apps (see ``MemorySharing``), for coding agents.
///
/// What the apps say comes back from recall in a list of its own, `shared_claims`, and never
/// among this store's memories.
extension AgentBrokerService {
    // MARK: Reading

    /// `payload` of a recall with what other apps say about its query.
    func addingSharedClaims(
        to payload: AgentBrokerValue,
        for command: BrokerCommand.Recall
    ) async -> AgentBrokerValue {
        // A caller that narrows recall down asks for memories of this store.
        guard var object = payload.objectValue, command.limit > 1,
              command.filters.timeRange == nil, command.memoryTypes.isEmpty
        else { return payload }
        let claims: [SharedClaim]
        do {
            claims = try await sharing.claims(
                matching: command.query,
                limit: min(3, max(1, command.limit / 3)),
                byMeaning: command.mode != .textOnly,
                store: longTermMemory
            )
        } catch {
            WaxDiagnostics.logSwallowed(
                error,
                context: "reading facts from other apps",
                fallback: "recall returns only this store's memories"
            )
            return payload
        }
        guard !claims.isEmpty else { return payload }
        object["shared_claims"] = .array(claims.map(Self.brokerValue))
        let lines = claims.map { "- \(SharedClaim.brokerIDPrefix)\($0.id) \($0.labeledText)" }
        object["display_text"] = .string(
            ([object["display_text"]?.stringValue ?? "", "Shared by other apps, not verified:"] + lines)
                .joined(separator: "\n")
        )
        return .object(object)
    }

    private static func brokerValue(_ claim: SharedClaim) -> AgentBrokerValue {
        .object([
            "memory_id": .string(SharedClaim.brokerIDPrefix + claim.id.description),
            "text": .string(claim.labeledText),
            "app": .string(claim.appName),
        ])
    }

    // MARK: Writing

    /// `command` with its text marked where the agent may have it from another app
    /// (``SharedClaim/Mark``). It would come back as something the user said.
    func markingAgentText(in command: BrokerCommand) async throws -> BrokerCommand {
        func marked(_ text: String) async -> (text: String, mark: SharedClaim.Mark)? {
            await sharing.mark(forModelText: text, bySentence: true, store: longTermMemory)
                .map { ($0.labeling(text), $0) }
        }
        func marked(_ write: BrokerCommand.MemoryPromote) async -> BrokerCommand.MemoryPromote {
            guard let content = write.content, let (text, mark) = await marked(content) else { return write }
            var write = write
            write.content = text
            write.metadata[SharedClaim.sourceKey] = mark.metadataValue
            return write
        }
        func refuseOwnerFact(_ subject: EntityKey) async throws {
            // Recall shows these as what is known about the user, without the words around them.
            guard subject == OwnerCard.ownerKey, await marked(subject.rawValue) != nil else { return }
            throw BrokerValidationError.invalid(
                "facts about \(subject.rawValue) are off while other apps share facts with this store; use remember"
            )
        }

        switch command {
        case .remember(var write):
            guard let (text, mark) = await marked(write.content) else { return command }
            write.content = text
            write.metadata[SharedClaim.sourceKey] = mark.metadataValue
            return .remember(write)
        case .correct(var write):
            guard let (text, mark) = await marked(write.content) else { return command }
            write.content = text
            write.mark = mark
            return .correct(write)
        case .knowledgeCapture(var write):
            if case .fact(let subject, _, _, _, _) = write.graphWrite { try await refuseOwnerFact(subject) }
            guard let (text, mark) = await marked(write.content) else { return command }
            write.content = text
            write.metadata[SharedClaim.sourceKey] = mark.metadataValue
            return .knowledgeCapture(write)
        case .factAssert(let write):
            try await refuseOwnerFact(write.subject)
            return command
        case .handoff(var write):
            guard let (text, _) = await marked(write.content) else { return command }
            write.content = text
            return .handoff(write)
        case .sessionClose(var write):
            guard write.recordHandoff, let (text, _) = await marked(write.content) else { return command }
            write.content = text
            return .sessionClose(write)
        case .memoryPromote(let write):
            return .memoryPromote(await marked(write))
        case .promote(let write):
            return .promote(await marked(write))
        default:
            return command
        }
    }

    /// Commands after which the folder may have to say something else.
    static func canChangeSharedEntries(_ command: BrokerCommand) -> Bool {
        switch command {
        case .remember, .correct, .forget, .knowledgeCapture, .memoryPromote, .promote, .markdownSync, .memoryMaintain,
             .sessionEnd, .sessionClose:
            true
        default:
            false
        }
    }

    /// Shares the memory that corrected a shared one in its place.
    /// - Returns: Why it could not be shared, for the agent to pass on.
    func shareCorrection(of old: UInt64, by new: UInt64) async -> String? {
        do {
            let oldID = try await sharedID(ofFrame: old)
            guard try await sharing.isShared(oldID) else { return nil }
            try await sharing.share(sharedID(ofFrame: new), replacing: oldID, store: longTermMemory)
            return nil
        } catch {
            return "The corrected memory was shared with other apps; the new one is not: \(error.localizedDescription)"
        }
    }

    func forgetShared(_ id: MemoryID) async throws -> AgentBrokerValue {
        let wire = SharedClaim.brokerIDPrefix + id.description
        guard try await sharing.forgetClaim(id, store: longTermMemory) else {
            throw BrokerValidationError.invalid("No fact with memory_id \(wire) is in the shared folder")
        }
        return .object([
            "status": .string("ok"),
            "committed": .bool(true),
            "forgotten": .bool(true),
            "memory_id": .string(wire),
            "display_text": .string(
                "Forgot \(wire). Every app that shares the folder leaves it out from now on, and the app that "
                    + "shared it forgets it when it next runs."
            ),
        ])
    }

    // MARK: The person's choices

    func sharedFolder(_ action: BrokerCommand.SharedFolderAction) async throws -> AgentBrokerValue {
        switch action {
        case .status:
            break
        case .turnOn(let folder, let name):
            let url = URL(fileURLWithPath: AgentBrokerPathing.expandPath(folder), isDirectory: true)
            try await sharing.start(in: url.standardizedFileURL, appName: name, store: longTermMemory)
        case .turnOff:
            try await sharing.stop(store: longTermMemory)
        case .share(let id):
            let frameID = try await retirableDurableFrameID(id, verb: "share", allowLocked: true)
            try await sharing.share(sharedID(ofFrame: frameID), store: longTermMemory)
        case .stopSharing(let id):
            let frameID = try await canonicalDocumentFrameID(for: id.frameID, memory: longTermMemory)
            try await sharing.unshare(sharedID(ofFrame: frameID), store: longTermMemory)
        case .setIgnored(let isIgnored, let app):
            let apps = try await sharing.overview(store: longTermMemory)?.apps ?? []
            let named = apps.filter { $0.id == app || $0.name.lowercased() == app.lowercased() }
            guard let match = named.first, named.count == 1 else {
                throw BrokerValidationError.invalid("No app '\(app)' in the shared folder")
            }
            try await sharing.setIgnored(isIgnored, app: match.id, store: longTermMemory)
        }
        return try await sharedFolderStatus()
    }

    private func sharedFolderStatus() async throws -> AgentBrokerValue {
        guard let overview = try await sharing.overview(store: longTermMemory) else {
            return .object([
                "status": .string("ok"),
                "is_on": .bool(false),
                "display_text": .string("Sharing with other apps is off."),
            ])
        }
        var lines = ["Shared folder: \(overview.folder?.path ?? "not found"), as “\(overview.appName)”"]
        if let problem = overview.problem { lines.append("Problem: \(problem)") }

        var shared: [AgentBrokerValue] = []
        lines.append("Shared from here: \(overview.sharedIDs.count)")
        for id in overview.sharedIDs {
            guard let frame = await longTermMemory.entryFrame(id) else { continue }
            let wire = BrokerMemoryID.durable(frameID: frame.id).wire
            let text = try await longTermMemory.shareableEntry(id).facts.first?.text ?? ""
            shared.append(.object(["memory_id": .string(wire), "text": .string(text)]))
            lines.append("- \(wire) \(text)")
        }

        let claims = try await sharing.allClaims(store: longTermMemory)
        for app in overview.apps {
            let state = Self.wireName(of: app.state)
            lines.append("From “\(app.name)” (\(state), \(app.id)): \(app.claimCount)")
            lines += claims.filter { $0.appID == app.id }.map { "- \(SharedClaim.brokerIDPrefix)\($0.id) \($0.text)" }
        }
        return .object([
            "status": .string("ok"),
            "is_on": .bool(true),
            "folder": .from(overview.folder?.path),
            "name": .string(overview.appName),
            "problem": .from(overview.problem),
            "shared": .array(shared),
            "apps": .array(overview.apps.map { app in
                .object([
                    "id": .string(app.id),
                    "name": .string(app.name),
                    "state": .string(Self.wireName(of: app.state)),
                    "fact_count": .from(app.claimCount),
                ])
            }),
            "claims": .array(claims.map(Self.brokerValue)),
            "display_text": .string(lines.joined(separator: "\n")),
        ])
    }

    private static func wireName(of state: MemorySharing.App.State) -> String {
        switch state {
        case .current: "current"
        case .incomplete: "incomplete"
        case .untrusted: "untrusted"
        case .unreadable: "unreadable"
        case .ignored: "ignored"
        }
    }

    private func sharedID(ofFrame frameID: UInt64) async throws -> MemoryID {
        guard let id = await longTermMemory.memoryIDs(ofFrames: [frameID])[frameID] else {
            throw WaxError.frameNotFound(frameId: frameID)
        }
        return id
    }
}
