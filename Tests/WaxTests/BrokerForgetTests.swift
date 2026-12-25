import Foundation
import Testing
@testable import Wax
@testable import WaxBroker
import WaxCore

/// `forget` and `remember(supersedes:)`: an agent retires a durable memory it
/// knows is wrong, so the other agents sharing the store stop recalling it.
private func withForgetBroker<T>(
    _ body: (AgentBrokerService) async throws -> T
) async throws -> T {
    let rootURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("wax-forget-\(UUID().uuidString)", isDirectory: true)
    let storeURL = rootURL.appendingPathComponent("memory.wax")
    let sessionRootURL = rootURL.appendingPathComponent("sessions", isDirectory: true)
    try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: rootURL) }

    var config = OrchestratorConfig.default
    config.enableVectorSearch = false
    config.enableTextSearch = true
    config.rag.searchMode = .hybrid(alpha: 0.5)
    config.liveSetRewriteSchedule = .disabled

    let service = try await AgentBrokerService(
        storePath: storeURL.path,
        sessionRootPath: sessionRootURL.path,
        noEmbedder: true,
        embedderChoice: "auto",
        requireVector: false,
        orchestratorConfig: config
    )
    do {
        let result = try await body(service)
        try await service.close()
        return result
    } catch {
        try? await service.close()
        throw error
    }
}

private func rememberArguments(
    _ content: String,
    project: String,
    memoryType: String = "decision",
    locked: Bool = false,
    supersedes: String? = nil
) -> [String: AgentBrokerValue] {
    var arguments: [String: AgentBrokerValue] = [
        "content": .string(content),
        "memory_type": .string(memoryType),
        "durability": .string(locked ? "locked" : "durable"),
        "project": .string(project),
        "repo": .string(project),
    ]
    if locked {
        arguments["locked"] = .bool(true)
    }
    if let supersedes {
        arguments["supersedes"] = .string(supersedes)
    }
    return arguments
}

private func rememberDurable(
    _ service: AgentBrokerService,
    _ content: String,
    project: String,
    locked: Bool = false,
    supersedes: String? = nil
) async throws -> [String: AgentBrokerValue] {
    let response = await service.handle(.init(
        command: "remember",
        arguments: rememberArguments(content, project: project, locked: locked, supersedes: supersedes)
    ))
    #expect(response.ok == true, "remember failed: \(response.error ?? "nil")")
    return try #require(response.payload?.objectValue)
}

private func memoryID(_ payload: [String: AgentBrokerValue]) throws -> String {
    try #require(payload["memory_id"]?.stringValue)
}

private func frameID(_ payload: [String: AgentBrokerValue]) throws -> UInt64 {
    UInt64(try #require(payload["frame_id"]?.intValue))
}

private func recallTexts(
    _ service: AgentBrokerService,
    query: String,
    project: String
) async throws -> [String] {
    let response = await service.handle(.init(
        command: "recall",
        arguments: [
            "query": .string(query),
            "mode": .string("text"),
            "scope": .string("project"),
            "project": .string(project),
            "repo": .string(project),
            "limit": .int(8),
        ]
    ))
    #expect(response.ok == true, "recall failed: \(response.error ?? "nil")")
    let payload = try #require(response.payload?.objectValue)
    return (payload["results"]?.arrayValue ?? []).compactMap { $0.objectValue?["text"]?.stringValue }
}

private func forget(_ service: AgentBrokerService, _ memoryID: String) async -> AgentBrokerResponse {
    await service.handle(.init(command: "forget", arguments: ["memory_id": .string(memoryID)]))
}

struct BrokerForgetDecodeTests {
    @Test
    func forgetDecodesDurableMemoryID() throws {
        let command = try BrokerCommand.decode(
            command: "forget",
            arguments: ["memory_id": .string("durable:7")]
        )
        guard case .forget(let forget) = command else {
            Issue.record("expected forget")
            return
        }
        #expect(forget.memoryID == .durable(frameID: 7))
    }

    @Test
    func forgetRejectsSessionMemoryIDs() {
        let session = UUID().uuidString
        for raw in ["working:\(session):3", "episodic:\(session):3"] {
            #expect(throws: BrokerValidationError.self) {
                _ = try BrokerCommand.decode(command: "forget", arguments: ["memory_id": .string(raw)])
            }
        }
    }

    @Test
    func forgetRequiresMemoryID() {
        #expect(throws: BrokerValidationError.self) {
            _ = try BrokerCommand.decode(command: "forget", arguments: [:])
        }
    }

    @Test
    func rememberDecodesSupersedes() throws {
        let command = try BrokerCommand.decode(
            command: "remember",
            arguments: rememberArguments("corrected", project: "p", supersedes: "durable:4")
        )
        guard case .remember(let remember) = command else {
            Issue.record("expected remember")
            return
        }
        #expect(remember.supersedes == .durable(frameID: 4))
    }

    @Test
    func rememberTreatsEmptySupersedesAsAbsent() throws {
        let command = try BrokerCommand.decode(
            command: "remember",
            arguments: rememberArguments("corrected", project: "p", supersedes: "")
        )
        guard case .remember(let remember) = command else {
            Issue.record("expected remember")
            return
        }
        #expect(remember.supersedes == nil)
    }

    @Test
    func rememberRejectsSupersedesOfSessionMemory() {
        let raw = "working:\(UUID().uuidString):3"
        #expect(throws: BrokerValidationError.self) {
            _ = try BrokerCommand.decode(
                command: "remember",
                arguments: rememberArguments("corrected", project: "p", supersedes: raw)
            )
        }
    }

    @Test
    func rememberRejectsSupersedesFromASessionWrite() {
        var arguments = rememberArguments("session note", project: "p", memoryType: "note", supersedes: "durable:4")
        arguments["durability"] = nil
        arguments["scope"] = .string("session")
        arguments["session_id"] = .string(UUID().uuidString)
        #expect(throws: BrokerValidationError.self) {
            _ = try BrokerCommand.decode(command: "remember", arguments: arguments)
        }
    }

    @Test
    func compactRememberPayloadKeepsSupersedeOutcome() {
        let slim = RememberAssembly.slimCompactRememberPayload([
            "status": .string("ok"),
            "superseded": .string("durable:1"),
            "supersede_error": .string("x"),
            "display_text": .string("dropped"),
        ])
        #expect(slim["superseded"] == .string("durable:1"))
        #expect(slim["supersede_error"] == .string("x"))
        #expect(slim["display_text"] == nil)
    }
}

struct BrokerForgetTests {
    @Test
    func forgetRemovesDurableMemoryFromRecall() async throws {
        let project = "wax-forget-recall"
        try await withForgetBroker { service in
            let wrong = try await rememberDurable(
                service, "Deploys run from the staging-blue cluster every Friday.", project: project
            )
            let keep = try await rememberDurable(
                service, "Release notes live in the CHANGELOG Unreleased section.", project: project
            )
            let wrongID = try memoryID(wrong)

            let response = await forget(service, wrongID)
            #expect(response.ok == true, "forget failed: \(response.error ?? "nil")")
            let payload = try #require(response.payload?.objectValue)
            #expect(payload["committed"] == .bool(true))
            #expect(payload["forgotten"] == .bool(true))
            #expect(payload["memory_id"] == .string(wrongID))

            let texts = try await recallTexts(service, query: "staging-blue cluster Friday", project: project)
            #expect(texts.contains(where: { $0.contains("staging-blue") }) == false)
            let kept = try await recallTexts(service, query: "CHANGELOG Unreleased", project: project)
            #expect(kept.contains(where: { $0.contains("CHANGELOG") }))

            let live = Set(try await service.longTermMemory.corpusSourceDocuments().map(\.frameId))
            #expect(live.contains(try frameID(wrong)) == false)
            #expect(live.contains(try frameID(keep)))
        }
    }

    @Test
    func forgetTwiceReportsAlreadyRetired() async throws {
        try await withForgetBroker { service in
            let written = try await rememberDurable(
                service, "The API gateway timeout is 45 seconds.", project: "wax-forget-twice"
            )
            let id = try memoryID(written)
            #expect(await forget(service, id).ok == true)
            let second = await forget(service, id)
            #expect(second.ok == false)
            #expect(second.error?.contains("already retired") == true)
        }
    }

    @Test
    func forgetUnknownMemoryFails() async throws {
        try await withForgetBroker { service in
            let response = await forget(service, "durable:999999")
            #expect(response.ok == false)
            #expect(response.error?.contains("No durable memory found") == true)
        }
    }

    @Test
    func forgetRefusesLockedMemory() async throws {
        let project = "wax-forget-locked"
        try await withForgetBroker { service in
            let locked = try await rememberDurable(
                service, "Never push directly to main without review.", project: project, locked: true
            )
            let response = await forget(service, try memoryID(locked))
            #expect(response.ok == false)
            #expect(response.error?.contains("locked") == true)
            let texts = try await recallTexts(service, query: "push directly main review", project: project)
            #expect(texts.contains(where: { $0.contains("Never push directly") }))
        }
    }

    @Test
    func rememberSupersedesRetiresTheCorrectedMemory() async throws {
        let project = "wax-forget-supersede"
        try await withForgetBroker { service in
            let old = try await rememberDurable(
                service, "The billing service listens on port 8080.", project: project
            )
            let oldID = try memoryID(old)
            let corrected = try await rememberDurable(
                service,
                "Correction: billing moved to port 9090 behind the mesh sidecar.",
                project: project,
                supersedes: oldID
            )
            #expect(corrected["committed"] == .bool(true))
            #expect(corrected["superseded"] == .string(oldID))
            #expect(corrected["supersede_error"] == nil)

            let oldFrame = try frameID(old)
            let newFrame = try frameID(corrected)
            let meta = try #require(await service.longTermMemory.wax.frameMetas().first { $0.id == oldFrame })
            #expect(meta.supersededBy == newFrame)

            let texts = try await recallTexts(service, query: "billing port", project: project)
            #expect(texts.contains(where: { $0.contains("9090") }))
            #expect(texts.contains(where: { $0.contains("8080") }) == false)
        }
    }

    @Test
    func rememberWithBadSupersedesWritesNothing() async throws {
        let project = "wax-forget-bad-supersede"
        try await withForgetBroker { service in
            let before = await service.longTermMemory.runtimeStats().frameCount
            let response = await service.handle(.init(
                command: "remember",
                arguments: rememberArguments(
                    "Queue workers scale on backlog depth.",
                    project: project,
                    supersedes: "durable:424242"
                )
            ))
            #expect(response.ok == false)
            #expect(response.error?.contains("No durable memory found") == true)
            #expect(await service.longTermMemory.runtimeStats().frameCount == before)
        }
    }

    @Test
    func rememberRefusesToSupersedeLockedMemory() async throws {
        let project = "wax-forget-supersede-locked"
        try await withForgetBroker { service in
            let locked = try await rememberDurable(
                service, "Production data never leaves the EU region.", project: project, locked: true
            )
            let response = await service.handle(.init(
                command: "remember",
                arguments: rememberArguments(
                    "Production data may be replicated to us-east for analytics.",
                    project: project,
                    supersedes: try memoryID(locked)
                )
            ))
            #expect(response.ok == false)
            #expect(response.error?.contains("locked") == true)
        }
    }
}

/// A superseded memory is still stored and readable (include_superseded,
/// recall(ids:)), so forget must reach it: it is how a leaked secret that was
/// corrected by a newer memory gets removed.
struct BrokerForgetSupersededTests {
    private func recallIncludingSuperseded(
        _ service: AgentBrokerService,
        query: String,
        project: String
    ) async throws -> [String] {
        let response = await service.handle(.init(
            command: "recall",
            arguments: [
                "query": .string(query),
                "mode": .string("text"),
                "project": .string(project),
                "repo": .string(project),
                "limit": .int(8),
                "filters": .object(["include_superseded": .bool(true)]),
            ]
        ))
        #expect(response.ok == true, "recall failed: \(response.error ?? "nil")")
        let payload = try #require(response.payload?.objectValue)
        return (payload["results"]?.arrayValue ?? []).compactMap { $0.objectValue?["text"]?.stringValue }
    }

    private func openBroker(in root: URL) async throws -> AgentBrokerService {
        var config = OrchestratorConfig.default
        config.enableVectorSearch = false
        return try await AgentBrokerService(
            storePath: root.appendingPathComponent("memory.wax").path,
            sessionRootPath: root.appendingPathComponent("sessions").path,
            noEmbedder: true,
            embedderChoice: "auto",
            requireVector: false,
            orchestratorConfig: config
        )
    }

    /// A long memory is stored in chunks, and search finds chunks: they must go with it.
    @Test(arguments: ["correct", "supersedes", "an earlier release"])
    func aReplacedLongMemoryLeavesRecall(replacedBy way: String) async throws {
        let project = "wax-replaced-long"
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-replaced-long-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let old = String(repeating: "The Tapir importer reads one partition and checks it at two. ", count: 80)
        let new = String(repeating: "The Tapir importer streams every partition and checks it at four. ", count: 80)

        var service = try await openBroker(in: root)
        let oldID = try memoryID(try await rememberDurable(service, old, project: project))
        let oldFrame = try #require(oldID.split(separator: ":").last.flatMap { UInt64($0) })
        let wax = await service.longTermMemory.wax
        #expect(await wax.frameMetasIncludingPending().contains { $0.parentId == oldFrame && $0.role == .chunk })
        let newID: String
        switch way {
        case "correct":
            newID = try memoryID(try #require(await correct(service, oldID, to: new).payload?.objectValue))
        case "supersedes":
            newID = try memoryID(try await rememberDurable(service, new, project: project, supersedes: oldID))
        default:
            let saved = try await rememberDurable(service, new, project: project)
            newID = try memoryID(saved)
            // Up to 0.1.54 only the document was marked, and its chunks stayed in recall.
            try await wax.supersede(supersededId: oldFrame, supersedingId: try frameID(saved))
            try await service.longTermMemory.flush()
            #expect(try await recallTexts(service, query: "Tapir importer", project: project)
                .contains { $0.contains("at two") })
        }

        for restarted in [false, true] {
            if restarted {
                try await service.close()
                service = try await openBroker(in: root)
            } else if way == "an earlier release" {
                continue
            }
            let texts = try await recallTexts(service, query: "Tapir importer", project: project)
            #expect(texts.contains { $0.contains("at four") }, "\(texts)")
            #expect(!texts.contains { $0.contains("at two") }, "\(texts)")
            let read = await service.handle(.init(command: "recall", arguments: ["ids": .array([.string(oldID)])]))
            let row = read.payload?.objectValue?["results"]?.arrayValue?.first?.objectValue
            #expect(row?["text"]?.stringValue?.contains("at two") == true)
            #expect(row?["superseded_by"]?.stringValue == newID)
        }

        // Forgetting the new version must not bring the old one back.
        #expect(await forget(service, newID).ok == true)
        #expect(try await recallTexts(service, query: "Tapir importer", project: project).isEmpty)
        try await service.close()
    }

    /// The broker compacts its store on close, so a replaced memory must keep its text there.
    @Test(arguments: [
        "The Tapir importer runs every night at two.",
        String(repeating: "The Tapir importer reads one partition, checks it and moves on to the next. ", count: 60),
    ])
    func aSupersededMemoryIsStillReadableAfterTheBrokerRestarts(text: String) async throws {
        let project = "wax-superseded-restart"
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-superseded-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        var service = try await openBroker(in: root)
        let oldID = try memoryID(try await rememberDurable(service, text, project: project))
        _ = try await rememberDurable(
            service, "The Tapir importer now runs at four.", project: project, supersedes: oldID
        )
        try await service.close()

        service = try await openBroker(in: root)
        let response = await service.handle(.init(command: "recall", arguments: ["ids": .array([.string(oldID)])]))
        let rows = response.payload?.objectValue?["results"]?.arrayValue ?? []
        #expect(rows.first?.objectValue?["text"]?.stringValue?.hasPrefix(text.prefix(40)) == true, "\(rows)")
        let frame = try #require(oldID.split(separator: ":").last.flatMap { UInt64($0) })
        let stored = String(decoding: try await service.longTermMemory.wax.frameContent(frameId: frame), as: UTF8.self)
        #expect(stored.trimmingCharacters(in: .whitespaces) == text.trimmingCharacters(in: .whitespaces))
        try await service.close()
    }

    @Test
    func aShortSupersededMemoryEmptiedByAnEarlierReleaseIsStillReadable() async throws {
        try await withForgetBroker { service in
            let wax = await service.longTermMemory.wax
            let emptied = try await wax.put(
                Data(), options: FrameMetaSubset(role: .document, searchText: "The Okapi job runs at two.")
            )
            let replacement = try await wax.put(Data("x".utf8), options: FrameMetaSubset(role: .document))
            try await wax.supersede(supersededId: emptied, supersedingId: replacement)
            try await service.longTermMemory.flush()

            let response = await service.handle(.init(
                command: "recall", arguments: ["ids": .array([.string("durable:\(emptied)")])]
            ))
            let rows = response.payload?.objectValue?["results"]?.arrayValue ?? []
            #expect(rows.first?.objectValue?["text"]?.stringValue?.contains("at two") == true, "\(rows)")
        }
    }

    @Test
    func forgetRemovesASupersededMemory() async throws {
        let project = "wax-forget-superseded"
        try await withForgetBroker { service in
            let leaked = try await rememberDurable(
                service, "The staging Albatross token is sk-leaked-4471.", project: project
            )
            let leakedID = try memoryID(leaked)
            let corrected = try await rememberDurable(
                service,
                "The staging Albatross token lives in the vault, never in memory.",
                project: project,
                supersedes: leakedID
            )
            #expect(corrected["superseded"] == .string(leakedID))
            // Superseded text stays readable by id. (This broker is text-only,
            // where an include_superseded query does not surface the row.)
            let before = await service.handle(.init(
                command: "recall",
                arguments: ["ids": .array([.string(leakedID)])]
            ))
            let beforeRows = try #require(before.payload?.objectValue?["results"]?.arrayValue)
            #expect(beforeRows.first?.objectValue?["text"]?.stringValue?.contains("sk-leaked-4471") == true)

            let response = await forget(service, leakedID)
            #expect(response.ok == true, "forget of a superseded memory failed: \(response.error ?? "nil")")
            #expect(response.payload?.objectValue?["forgotten"] == .bool(true))

            let texts = try await recallIncludingSuperseded(service, query: "Albatross token", project: project)
            #expect(!texts.contains { $0.contains("sk-leaked-4471") }, "superseded text still readable: \(texts)")
            #expect(texts.contains { $0.contains("vault") })

            let fetched = await service.handle(.init(
                command: "recall",
                arguments: ["ids": .array([.string(leakedID)])]
            ))
            let fetchedPayload = try #require(fetched.payload?.objectValue)
            #expect(fetchedPayload["result_count"]?.intValue == 0)
            #expect(fetchedPayload["missing"]?.arrayValue?.compactMap(\.stringValue) == [leakedID])

            let again = await forget(service, leakedID)
            #expect(again.ok == false)
            #expect(again.error?.contains("already retired") == true)
        }
    }

    @Test
    func forgettingTheReplacementNamesTheOlderVersionsStillStored() async throws {
        let project = "wax-forget-replacement"
        try await withForgetBroker { service in
            let old = try await rememberDurable(
                service, "The Dugong launch is on March 3.", project: project
            )
            let oldID = try memoryID(old)
            let replacement = try await rememberDurable(
                service, "Correction: the Dugong launch moved to April 14.", project: project, supersedes: oldID
            )
            let response = await forget(service, try memoryID(replacement))
            #expect(response.ok == true, "forget failed: \(response.error ?? "nil")")
            let payload = try #require(response.payload?.objectValue)
            #expect(payload["superseded_versions"]?.arrayValue?.compactMap(\.stringValue) == [oldID])
            #expect(payload["display_text"]?.stringValue?.contains(oldID) == true)

            // The older version is forgettable now that its replacement is gone.
            #expect(await forget(service, oldID).ok == true)
            #expect(try await recallIncludingSuperseded(service, query: "Dugong launch", project: project).isEmpty)
        }
    }

    @Test
    func supersedingAnAlreadySupersededMemoryIsRefused() async throws {
        let project = "wax-forget-resupersede"
        try await withForgetBroker { service in
            let old = try await rememberDurable(service, "Capybara uploads cap at 10 MB.", project: project)
            let oldID = try memoryID(old)
            let newer = try await rememberDurable(
                service, "Capybara uploads cap at 25 MB.", project: project, supersedes: oldID
            )
            let response = await service.handle(.init(
                command: "remember",
                arguments: rememberArguments("Capybara uploads cap at 50 MB.", project: project, supersedes: oldID)
            ))
            #expect(response.ok == false)
            #expect(response.error?.contains("already retired") == true)
            #expect(response.error?.contains(try memoryID(newer)) == true)
        }
    }

    @Test
    func forgetStillRefusesALockedSupersededMemory() async throws {
        let project = "wax-forget-locked-superseded"
        try await withForgetBroker { service in
            let locked = try await rememberDurable(
                service, "Echidna error budget is 0.1 percent.", project: project, locked: true
            )
            let lockedFrame = try frameID(locked)
            let newer = try await rememberDurable(service, "Echidna error budget is 0.5 percent.", project: project)
            // remember(supersedes:) refuses locked targets, so retire it the way auto-supersede would.
            try await service.longTermMemory.wax.supersede(supersededId: lockedFrame, supersedingId: try frameID(newer))
            try await service.longTermMemory.flush()

            let response = await forget(service, try memoryID(locked))
            #expect(response.ok == false)
            #expect(response.error?.contains("locked") == true)
        }
    }
}

private func correct(
    _ service: AgentBrokerService,
    _ memoryID: String,
    to content: String,
    cwd: String? = nil
) async -> AgentBrokerResponse {
    var arguments: [String: AgentBrokerValue] = ["memory_id": .string(memoryID), "content": .string(content)]
    if let cwd { arguments["cwd"] = .string(cwd) }
    return await service.handle(.init(command: "correct", arguments: arguments))
}

struct BrokerCorrectTests {
    @Test
    func correctReplacesTheTextAndKeepsWhatTheMemoryIs() async throws {
        let project = "wax-correct"
        try await withForgetBroker { service in
            var arguments = rememberArguments("The API listens on port 8080.", project: project, memoryType: "note")
            arguments["files"] = .array([.string("Sources/API.swift")])
            arguments["reviewed"] = .bool(true)
            let saved = await service.handle(.init(command: "remember", arguments: arguments))
            let oldID = try memoryID(try #require(saved.payload?.objectValue))

            // From another project's checkout: the memory must not move there.
            let response = await correct(
                service, oldID, to: "The API listens on port 9090.", cwd: FileManager.default.currentDirectoryPath
            )
            #expect(response.ok == true, "correct failed: \(response.error ?? "nil")")
            let payload = try #require(response.payload?.objectValue)
            #expect(payload["superseded"] == .string(oldID))
            #expect(try memoryID(payload) != oldID)

            let texts = try await recallTexts(service, query: "API port", project: project)
            #expect(texts == ["The API listens on port 9090."])

            let newFrame = try frameID(payload)
            let meta = try await service.longTermMemory.wax.frameMetaIncludingPending(frameId: newFrame)
            let entries = try #require(meta.metadata?.entries)
            #expect(entries[MemoryMetadataKeys.type] == "note")
            #expect(entries[MemoryMetadataKeys.durability] == "durable")
            #expect(entries[MemoryMetadataKeys.project] == project)
            #expect(entries[MemoryMetadataKeys.files] == "Sources/API.swift")
            #expect(entries[MemoryMetadataKeys.gitSHA] == nil)
            // Nobody has reviewed the new words.
            #expect(entries[MemoryMetadataKeys.reviewed] == "false")
        }
    }

    @Test
    func correctLeavesAMemoryWithoutAProjectUnscoped() async throws {
        try await withForgetBroker { service in
            let saved = await service.handle(.init(command: "remember", arguments: ["content": .string("Sam likes tea")]))
            let id = try memoryID(try #require(saved.payload?.objectValue))
            let response = await correct(service, id, to: "Sam likes coffee", cwd: FileManager.default.currentDirectoryPath)
            let payload = try #require(response.payload?.objectValue)
            let meta = try await service.longTermMemory.wax.frameMetaIncludingPending(frameId: try frameID(payload))
            #expect(meta.metadata?.entries[MemoryMetadataKeys.project] == nil)
        }
    }

    @Test
    func correctRefusesLockedForgottenAndUnknownMemories() async throws {
        try await withForgetBroker { service in
            let locked = try await rememberDurable(service, "Never push to main.", project: "p", locked: true)
            let gone = try await rememberDurable(service, "Lunch is at noon.", project: "p")
            _ = await forget(service, try memoryID(gone))
            let before = await service.longTermMemory.runtimeStats().frameCount
            for (id, reason) in [
                (try memoryID(locked), "locked"),
                (try memoryID(gone), "already retired"),
                ("durable:424242", "No durable memory found"),
            ] {
                let response = await correct(service, id, to: "Something else.")
                #expect(response.ok == false)
                #expect(response.error?.contains(reason) == true, "\(response.error ?? "nil")")
            }
            #expect(await service.longTermMemory.runtimeStats().frameCount == before)
        }
    }

    @Test
    func correctNeedsText() {
        #expect(throws: BrokerValidationError.self) {
            _ = try BrokerCommand.decode(
                command: "correct", arguments: ["memory_id": .string("durable:1"), "content": .string("  ")]
            )
        }
    }
}

/// The UUID that `Memory.remember` returns works wherever the broker takes a `memory_id`.
struct BrokerPortableMemoryIDTests {
    private func portableID(_ service: AgentBrokerService, _ memoryID: String) async throws -> String {
        let response = await service.handle(.init(command: "memory_get", arguments: ["memory_id": .string(memoryID)]))
        return try #require(response.payload?.objectValue?["portable_id"]?.stringValue)
    }

    @Test
    func aMemorySavedFromSwiftIsReadCorrectedAndForgottenByItsID() async throws {
        try await withForgetBroker { service in
            let id = MemoryID().description
            _ = try await service.longTermMemory.remember("Sam lives in Oslo", metadata: [MemoryID.metadataKey: id])
            try await service.longTermMemory.flush()
            let read = await service.handle(.init(command: "memory_get", arguments: ["memory_id": .string(id)]))
            #expect(read.payload?.objectValue?["text"] == .string("Sam lives in Oslo"))
            #expect(read.payload?.objectValue?["portable_id"] == .string(id))

            let corrected = await correct(service, id.uppercased(), to: "Sam lives in Bergen")
            #expect(corrected.ok == true, "\(corrected.error ?? "nil")")
            let newID = try await portableID(service, try memoryID(try #require(corrected.payload?.objectValue)))
            #expect(newID != id)
            #expect(await forget(service, newID).ok == true)
        }
    }

    @Test
    func recallReadsPortableIDsAndReportsUnknownOnes() async throws {
        try await withForgetBroker { service in
            let saved = try await rememberDurable(service, "Release on Monday.", project: "p")
            let known = try await portableID(service, try memoryID(saved))
            let unknown = MemoryID().description
            let response = await service.handle(.init(
                command: "recall", arguments: ["ids": .array([.string(known), .string(unknown)])]
            ))
            let payload = try #require(response.payload?.objectValue)
            #expect(payload["result_count"] == .int(1))
            #expect(payload["missing"] == .array([.string(unknown)]))
            #expect(await forget(service, unknown).error?.contains("No durable memory found") == true)
        }
    }
}

struct BrokerSearchMemoryIDTests {
    /// Session and long-term stores both number frames from zero, so a search over both must
    /// say which store each hit is from.
    @Test
    func searchNamesTheMemoryBehindEachHit() async throws {
        try await withForgetBroker { service in
            let session = UUID().uuidString
            let opened = await service.handle(.init(command: "session_start", arguments: [
                "session_id": .string(session), "project": .string("p"), "repo": .string("p"),
            ]))
            #expect(opened.ok == true, "\(opened.error ?? "nil")")
            let long = String(repeating: "The walnut pipeline has many separate steps. ", count: 400)
            let durable = try memoryID(try await rememberDurable(service, long, project: "p"))
            let note = await service.handle(.init(command: "remember", arguments: [
                "content": .string("walnut session note"), "memory_type": .string("note"),
                "scope": .string("session"), "session_id": .string(session),
            ]))
            let working = try memoryID(try #require(note.payload?.objectValue))

            let found = await service.handle(.init(command: "search", arguments: [
                "query": .string("walnut"), "mode": .string("text"), "session_id": .string(session),
            ]))
            let hits = try #require(found.payload?.objectValue?["results"]?.arrayValue)
            let ids = Set(hits.compactMap { $0.objectValue?["memory_id"]?.stringValue })
            #expect(ids == [durable, working])
        }
    }
}

struct BrokerHitLimitTests {
    @Test(arguments: ["search", "memory_search", "corpus_search"])
    func limitAndTopKNameTheSameThing(_ command: String) throws {
        func topK(_ extra: [String: AgentBrokerValue]) throws -> Int {
            let arguments = extra.merging(["query": .string("q")]) { first, _ in first }
            switch try BrokerCommand.decode(command: command, arguments: arguments) {
            case .search(let search): return search.topK
            case .memorySearch(let search): return search.topK
            case .corpusSearch(let search): return search.topK
            default: return -1
            }
        }
        #expect(try topK([:]) == 10)
        #expect(try topK(["limit": .int(3)]) == 3)
        #expect(try topK(["topK": .int(4)]) == 4)
        #expect(throws: BrokerValidationError.self) { try topK(["limit": .int(3), "topK": .int(4)]) }
        #expect(throws: BrokerValidationError.self) { try topK(["limit": .int(0)]) }
    }
}
