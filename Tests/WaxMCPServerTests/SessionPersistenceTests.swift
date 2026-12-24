#if MCPServer
import Foundation
import Testing
@testable import Wax
@testable import WaxBroker
import WaxCore
@testable import wax_mcp

@Test
func brokerRetrievalEventsPersistQueryHashWithoutRawQuery() async throws {
    try await withAgentBrokerService { service, sessionRootURL in
        let started = await service.handle(.init(command: "session_start"))
        let startedPayload = try #require(started.payload?.objectValue)
        let sessionIDString = try #require(startedPayload["session_id"]?.stringValue)
        let sessionID = try #require(UUID(uuidString: sessionIDString))
        let query = "QUERY_LOG_PRIVACY_ANCHOR"

        let append = await service.handle(.init(
            command: "memory_append",
            arguments: [
                "content": .string("Remember \(query) without storing raw retrieval queries."),
                "session_id": .string(sessionIDString),
            ]
        ))
        #expect(append.ok == true)

        let search = await service.handle(.init(
            command: "search",
            arguments: [
                "query": .string(query),
                "mode": .string("text"),
                "topK": .int(5),
                "session_id": .string(sessionIDString),
            ]
        ))
        #expect(search.ok == true)

        let manifest = try BrokerSessionPersistence.loadManifest(rootURL: sessionRootURL, sessionID: sessionID)
        let events = try BrokerSessionPersistence.loadEvents(from: URL(fileURLWithPath: manifest.eventLogPath))
        let retrievalEvents = events.filter { $0.kind == .retrievalHit }
        #expect(!retrievalEvents.isEmpty)
        for event in retrievalEvents {
            #expect(event.payload["query"] == nil)
            #expect(event.payload["query_hash"] != nil)
        }
    }
}

@Test
func brokerSessionStartAppendsStartedEventBeforeSavingManifest() throws {
    let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    let source = try String(
        contentsOf: repoRoot.appendingPathComponent("Sources/WaxBroker/VirtualSessionStore.swift"),
        encoding: .utf8
    )
    let start = try #require(source.range(of: "private func mintNewSession("))
    let end = try #require(source[start.upperBound...].range(of: "private func abandonUnusedSessionFile("))
    let body = source[start.lowerBound..<end.lowerBound]

    let appendEvent = try #require(body.range(of: "try writeEvent("))
    let saveManifest = try #require(body.range(of: "try writeManifest(manifest, to: manifestURL)"))
    #expect(appendEvent.lowerBound < saveManifest.lowerBound)
}

@Test
func brokerSessionResumeAppendsResumedEventBeforeSavingLease() throws {
    let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    let source = try String(
        contentsOf: repoRoot.appendingPathComponent("Sources/WaxBroker/VirtualSessionStore.swift"),
        encoding: .utf8
    )
    let start = try #require(source.range(of: "package func resume("))
    let end = try #require(source[start.upperBound...].range(of: "package func end("))
    let body = source[start.lowerBound..<end.lowerBound]

    let appendEvent = try #require(body.range(of: "try writeEvent("))
    let saveManifest = try #require(body.range(of: "try writeManifest(resumedManifest, to: manifestURL)"))
    #expect(appendEvent.lowerBound < saveManifest.lowerBound)
}

@Test
func brokerSessionEndKeepsActiveSessionUntilPersistenceSucceeds() throws {
    let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    let source = try String(
        contentsOf: repoRoot.appendingPathComponent("Sources/WaxBroker/VirtualSessionStore.swift"),
        encoding: .utf8
    )
    let start = try #require(source.range(of: "private func endSerialized("))
    let end = try #require(source[start.upperBound...].range(of: "package func lookup("))
    let body = source[start.lowerBound..<end.lowerBound]

    let flush = try #require(body.range(of: "try await target.state.memory.flush()"))
    // Writes the ended event, then the ended manifest (checked below).
    let writeEnded = try #require(body.range(of: "try writeEndedManifest(target.id, harvest: endHarvest)"))
    let close = try #require(body.range(of: "try await target.state.memory.close()"))
    let remove = try #require(body.range(of: "_live.removeValue(forKey: target.id)"))

    #expect(flush.lowerBound < remove.lowerBound)
    #expect(writeEnded.lowerBound < remove.lowerBound)
    #expect(close.lowerBound < remove.lowerBound)

    let endedStart = try #require(source.range(of: "private func writeEndedManifest("))
    let endedEnd = try #require(source[endedStart.upperBound...].range(of: "package func lookup("))
    let endedBody = source[endedStart.lowerBound..<endedEnd.lowerBound]
    let appendEvent = try #require(endedBody.range(of: "try writeEvent("))
    let saveManifest = try #require(endedBody.range(of: "try writeManifest(state.manifest, to: state.manifestURL)"))
    #expect(appendEvent.lowerBound < saveManifest.lowerBound)
}

@Test
func brokerRememberAppendsSessionEventBeforeFlushingMemory() throws {
    let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    let source = try String(
        contentsOf: repoRoot.appendingPathComponent("Sources/WaxBroker/AgentBrokerService+Remember.swift"),
        encoding: .utf8
    )
    let start = try #require(source.range(of: "func completeRemember("))
    let end = try #require(source[start.upperBound...].range(of: "func flush() async throws"))
    let body = source[start.lowerBound..<end.lowerBound]

    // The remembered event is written with the manifest refresh.
    let appendEvent = try #require(body.range(of: "recording: .remembered"))
    let flush = try #require(body.range(of: "try await memory.flush()"))
    #expect(appendEvent.lowerBound < flush.lowerBound)
}

@Test
func brokerHandoffRecordsEventBeforeCommittingHandoffFrame() throws {
    let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    let source = try String(
        contentsOf: repoRoot.appendingPathComponent("Sources/WaxBroker/AgentBrokerService+HandoffExport.swift"),
        encoding: .utf8
    )
    let start = try #require(source.range(of: "func handoff(_ command: BrokerCommand.Handoff)"))
    let end = try #require(source[start.upperBound...].range(of: "func handoffLatest(_ command: BrokerCommand.HandoffLatest)"))
    let body = source[start.lowerBound..<end.lowerBound]

    #expect(body.contains("commit: false"))
    let recordHandoff = try #require(body.range(of: "recordHandoff(sessionID: sessionID, content: content)"))
    let flush = try #require(body.range(of: "try await longTermMemory.flush()"))
    #expect(recordHandoff.lowerBound < flush.lowerBound)
}

@Test
func brokerHandoffAppendsEventBeforeSavingHandoffManifest() throws {
    let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    let source = try String(
        contentsOf: repoRoot.appendingPathComponent("Sources/WaxBroker/AgentBrokerService+Support.swift"),
        encoding: .utf8
    )
    let start = try #require(source.range(of: "func recordHandoff(sessionID: UUID, content: String)"))
    let end = try #require(source[start.upperBound...].range(of: "func recordCheckpoint(sessionID: UUID, summary: String, compactedText: String)"))
    let body = source[start.lowerBound..<end.lowerBound]

    let appendEvent = try #require(body.range(of: "appendSessionEvent("))
    let persistManifest = try #require(body.range(of: "virtualSessions.updateLive(sessionID)"))
    #expect(appendEvent.lowerBound < persistManifest.lowerBound)
}

@Test
func brokerKnowledgeCaptureStagesMemoryBeforeGraphWrites() throws {
    let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    let source = try String(
        contentsOf: repoRoot.appendingPathComponent("Sources/WaxBroker/AgentBrokerService+Knowledge.swift"),
        encoding: .utf8
    )
    let start = try #require(source.range(of: "func knowledgeCapture(_ command: BrokerCommand.KnowledgeCapture)"))
    let end = try #require(source[start.upperBound...].range(of: "func entityUpsert(_ command: BrokerCommand.EntityUpsert)"))
    let body = source[start.lowerBound..<end.lowerBound]

    let remember = try #require(body.range(of: "try await longTermMemory.remember(command.content, metadata: metadata)"))
    let upsert = try #require(body.range(of: "longTermMemory.upsertEntity("))
    let assertFact = try #require(body.range(of: "longTermMemory.assertFact("))
    let flush = try #require(body.range(of: "try await longTermMemory.flush()"))

    #expect(remember.lowerBound < upsert.lowerBound)
    #expect(remember.lowerBound < assertFact.lowerBound)
    #expect(upsert.lowerBound < flush.lowerBound)
    #expect(assertFact.lowerBound < flush.lowerBound)
    #expect(body.contains("commit: false"))
    #expect(!body.contains("commit: true"))

    // Before the split this window also spanned currentSessionDiskStats(), now in +Stats.
    let statsSource = try String(
        contentsOf: repoRoot.appendingPathComponent("Sources/WaxBroker/AgentBrokerService+Stats.swift"),
        encoding: .utf8
    )
    let diskStart = try #require(statsSource.range(of: "private func currentSessionDiskStats() -> SessionDiskStats"))
    let diskEnd = try #require(statsSource[diskStart.upperBound...].range(of: "func stats(_ command: BrokerCommand.Stats"))
    #expect(!statsSource[diskStart.lowerBound..<diskEnd.lowerBound].contains("commit: true"))
}

@Test
func brokerDreamProjectionAwaitsOpenedSessionStoreClose() throws {
    let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    let source = try String(
        contentsOf: repoRoot.appendingPathComponent("Sources/WaxBroker/AgentBrokerService+Markdown+Export.swift"),
        encoding: .utf8
    )
    let start = try #require(source.range(of: "func dreamProjectionLines(sessionID filterSessionID: UUID?, project: String? = nil) async throws -> [String]"))
    let end = try #require(source[start.upperBound...].range(of: "func exportMarkdownProjection("))
    let body = source[start.lowerBound..<end.lowerBound]

    #expect(!body.contains("Task { try? await sessionMemory.close() }"))
    #expect(body.contains("try await sessionMemory.close()"))
}

@Test
func brokerSessionAppendEventThrowsWhenFirstEventFileCannotBeCreated() throws {
    let rootURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("wax-event-create-failure-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: rootURL) }

    let event = BrokerSessionEvent(
        sessionID: UUID(),
        agentID: "agent",
        runID: "run",
        timestampMs: 1,
        kind: .started
    )
    let missingParentEventURL = rootURL
        .appendingPathComponent("missing", isDirectory: true)
        .appendingPathComponent("session.events.jsonl")

    #expect(throws: (any Error).self) {
        try BrokerSessionPersistence.appendEvent(event, to: missingParentEventURL)
    }
}

@Test
func brokerSessionLoadEventsSkipsMalformedJSONLLines() throws {
    let rootURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("wax-event-malformed-line-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: rootURL) }

    let eventLogURL = rootURL.appendingPathComponent("session.events.jsonl")
    let first = BrokerSessionEvent(
        sessionID: UUID(),
        agentID: "agent",
        runID: "run",
        timestampMs: 1,
        kind: .started
    )
    let second = BrokerSessionEvent(
        sessionID: first.sessionID,
        agentID: "agent",
        runID: "run",
        timestampMs: 2,
        kind: .resumed
    )

    try BrokerSessionPersistence.appendEvent(first, to: eventLogURL)
    let handle = try FileHandle(forWritingTo: eventLogURL)
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: Data("not-json\n".utf8))
    try BrokerSessionPersistence.appendEvent(second, to: eventLogURL)

    let events = try BrokerSessionPersistence.loadEvents(from: eventLogURL)
    #expect(events.map(\.kind) == [.started, .resumed])
}

@Test
func brokerSessionListManifestsSkipsMalformedStrayJSON() throws {
    let rootURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("wax-manifest-malformed-stray-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: rootURL) }

    let olderID = UUID()
    let newerID = UUID()
    let older = BrokerSessionManifest(
        sessionID: olderID,
        agentID: "agent",
        runID: "older",
        project: nil,
        repo: nil,
        storePath: rootURL.appendingPathComponent("older.wax").path,
        eventLogPath: rootURL.appendingPathComponent("older.events.jsonl").path,
        status: .active,
        brokerLeaseOwnerID: "broker",
        leaseExpiresAtMs: 2,
        createdAtMs: 1,
        updatedAtMs: 1
    )
    let newer = BrokerSessionManifest(
        sessionID: newerID,
        agentID: "agent",
        runID: "newer",
        project: nil,
        repo: nil,
        storePath: rootURL.appendingPathComponent("newer.wax").path,
        eventLogPath: rootURL.appendingPathComponent("newer.events.jsonl").path,
        status: .active,
        brokerLeaseOwnerID: "broker",
        leaseExpiresAtMs: 3,
        createdAtMs: 2,
        updatedAtMs: 2
    )
    try BrokerSessionPersistence.saveManifest(older, to: BrokerSessionPersistence.manifestURL(rootURL: rootURL, sessionID: olderID))
    try BrokerSessionPersistence.saveManifest(newer, to: BrokerSessionPersistence.manifestURL(rootURL: rootURL, sessionID: newerID))
    let corruptManifestURL = rootURL.appendingPathComponent("stray.json")
    try Data("{not valid json".utf8).write(to: corruptManifestURL)

    let manifests = try BrokerSessionPersistence.listManifests(rootURL: rootURL)
    #expect(manifests.map(\.sessionID) == [newerID, olderID])
    #expect(throws: (any Error).self) {
        try BrokerSessionPersistence.loadManifest(at: corruptManifestURL)
    }
}

@Test
func brokerSessionListManifestsPropagatesMalformedSessionManifest() throws {
    let rootURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("wax-manifest-malformed-session-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: rootURL) }

    let sessionID = UUID()
    let corruptManifestURL = BrokerSessionPersistence.manifestURL(rootURL: rootURL, sessionID: sessionID)
    try Data("{not valid json".utf8).write(to: corruptManifestURL)

    #expect(throws: (any Error).self) {
        _ = try BrokerSessionPersistence.listManifests(rootURL: rootURL)
    }
}

@Test
func brokerSessionLoadManifestMissingUUIDDoesNotLeakPath() throws {
    let rootURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("wax-manifest-missing-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: rootURL) }

    let sessionID = UUID()
    do {
        _ = try BrokerSessionPersistence.loadManifest(rootURL: rootURL, sessionID: sessionID)
        Issue.record("missing manifest should throw")
    } catch let error as BrokerSessionPersistenceError {
        #expect(error == .manifestNotFound(sessionID: sessionID))
        let description = error.localizedDescription
        #expect(description == "No session manifest found for session_id \(sessionID.uuidString)")
        #expect(!description.contains("/Users/"))
        #expect(!description.contains("/home/"))
        #expect(!description.contains("~/.wax"))
        #expect(!description.contains(".json"))
    }
}

@Test
func brokerSessionResumeSelectorSkipsEndedManifests() async throws {
    try await withAgentBrokerService { service, _ in
        let first = await service.handle(.init(
            command: "session_start",
            arguments: [
                "agent_id": .string("selector-agent"),
                "run_id": .string("selector-run"),
            ]
        ))
        #expect(first.ok == true)
        let firstPayload = try #require(first.payload?.objectValue)
        let firstSessionID = try #require(firstPayload["session_id"]?.stringValue)

        let ended = await service.handle(.init(
            command: "session_end",
            arguments: ["session_id": .string(firstSessionID)]
        ))
        #expect(ended.ok == true)

        let second = await service.handle(.init(
            command: "session_start",
            arguments: [
                "agent_id": .string("selector-agent"),
                "run_id": .string("selector-run"),
            ]
        ))
        #expect(second.ok == true)
        let secondPayload = try #require(second.payload?.objectValue)
        let secondSessionID = try #require(secondPayload["session_id"]?.stringValue)
        #expect(secondSessionID != firstSessionID)

        let resumed = await service.handle(.init(
            command: "session_resume",
            arguments: [
                "agent_id": .string("selector-agent"),
                "run_id": .string("selector-run"),
            ]
        ))

        #expect(resumed.ok == true)
        let resumedPayload = try #require(resumed.payload?.objectValue)
        #expect(resumedPayload["session_id"]?.stringValue == secondSessionID)
        #expect(resumedPayload["resumed"]?.boolValue == true)
    }
}

@Test
func brokerSessionResumeSelectorSkipsCorruptStrayManifests() async throws {
    try await withAgentBrokerService { service, sessionRootURL in
        let started = await service.handle(.init(
            command: "session_start",
            arguments: [
                "agent_id": .string("corrupt-selector-agent"),
                "run_id": .string("corrupt-selector-run"),
            ]
        ))
        #expect(started.ok == true)
        let startedPayload = try #require(started.payload?.objectValue)
        let sessionIDString = try #require(startedPayload["session_id"]?.stringValue)

        let corruptManifestURL = sessionRootURL.appendingPathComponent("not-a-session.json")
        try Data("{not valid json".utf8).write(to: corruptManifestURL)

        let resumed = await service.handle(.init(
            command: "session_resume",
            arguments: [
                "agent_id": .string("corrupt-selector-agent"),
                "run_id": .string("corrupt-selector-run"),
            ]
        ))

        #expect(resumed.ok == true)
        let resumedPayload = try #require(resumed.payload?.objectValue)
        #expect(resumedPayload["session_id"]?.stringValue == sessionIDString)
        #expect(resumedPayload["resumed"]?.boolValue == true)
    }
}

@Test
func brokerSessionResumeMissingUUIDDoesNotLeakPath() async throws {
    try await withAgentBrokerService { service, _ in
        let missingSessionID = UUID()
        let resumed = await service.handle(.init(
            command: "session_resume",
            arguments: ["session_id": .string(missingSessionID.uuidString)]
        ))

        #expect(resumed.ok != true)
        let error = resumed.error ?? ""
        #expect(error == "No session manifest found for session_id \(missingSessionID.uuidString)")
        #expect(!error.contains("/Users/"))
        #expect(!error.contains("/home/"))
        #expect(!error.contains("~/.wax"))
        #expect(!error.contains(".json"))
    }
}

@Test
func brokerSessionResumeCorruptUUIDDoesNotReportMissing() async throws {
    try await withAgentBrokerService { service, sessionRootURL in
        let sessionID = UUID()
        let corruptManifestURL = BrokerSessionPersistence.manifestURL(
            rootURL: sessionRootURL,
            sessionID: sessionID
        )
        try Data("{not valid json".utf8).write(to: corruptManifestURL)

        let resumed = await service.handle(.init(
            command: "session_resume",
            arguments: ["session_id": .string(sessionID.uuidString)]
        ))

        #expect(resumed.ok != true)
        let error = resumed.error ?? ""
        #expect(!error.contains("No session manifest found"))
        #expect(!error.contains("/Users/"))
        #expect(!error.contains("/home/"))
        #expect(!error.contains("~/.wax"))
        #expect(!error.contains(".json"))
    }
}
#endif
