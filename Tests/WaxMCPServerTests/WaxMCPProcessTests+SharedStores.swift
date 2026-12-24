#if MCPServer
import Foundation
import Testing
@testable import Wax
@testable import WaxBroker
import WaxCore
@testable import wax_mcp

// Several clients, brokers and files sharing one store.
extension WaxMCPProcessTests {
    @Test(.timeLimit(.minutes(1)))
    func brokerBackedMarkdownExportProjectsCompatibilityFiles() async throws {
        let harness = try MCPServerProcessHarness()
        try harness.start()
        defer { harness.terminateIfNeeded() }

        _ = try await harness.bootstrap(
            clientName: "wax-mcp-markdown-export-test",
            includeToolsList: true
        )

        let started = try await harness.callTool(id: 51, name: "session_start", arguments: [:], timeout: 20)
        let sessionID = try requireString(try parseToolTextJSON(fromResponseLine: started), key: "session_id")

        _ = try await harness.callTool(
            id: 52,
            name: "remember",
            arguments: [
                "content": "Markdown export anchor: durable facts should project into MEMORY.md.",
                "memory_type": "fact",
                "durability": "durable",
            ],
            timeout: 20
        )
        _ = try await harness.callTool(
            id: 53,
            name: "remember",
            arguments: [
                "content": "Decision: use Markdown approvals to promote durable OpenClaw learnings.",
                "session_id": sessionID,
            ],
            timeout: 20
        )
        _ = try await harness.callTool(
            id: 54,
            name: "handoff",
            arguments: [
                "content": "Markdown export handoff anchor.",
                "session_id": sessionID,
            ],
            timeout: 20
        )

        let outputDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-markdown-export-\(UUID().uuidString)", isDirectory: true)

        let export = try await harness.callTool(
            id: 55,
            name: "markdown_export",
            arguments: [
                "output_dir": outputDir.path,
                "session_id": sessionID,
            ],
            timeout: 20
        )
        let exportJSON = try parseToolTextJSON(fromResponseLine: export)
        let memoryPath = try requireString(exportJSON, key: "memory_md_path")
        let memoryText = try String(contentsOfFile: memoryPath, encoding: .utf8)
        #expect(memoryText.contains("Markdown export anchor"))

        let handoffPath = try #require(exportJSON["handoff_summary_path"] as? String)
        let handoffText = try String(contentsOfFile: handoffPath, encoding: .utf8)
        #expect(handoffText.contains("Markdown export handoff anchor"))

        let dreamsPath = try #require(exportJSON["dreams_path"] as? String)
        let dreamsText = try String(contentsOfFile: dreamsPath, encoding: .utf8)
        #expect(dreamsText.contains("Markdown approvals"))
        #expect(dreamsText.contains("- [ ]"))
    }

    @Test(.timeLimit(.minutes(2)))
    func brokerBackedMarkdownSyncReconcilesManagedFilesAndApprovesDreams() async throws {
        let harness = try MCPServerProcessHarness()
        try harness.start()
        defer { harness.terminateIfNeeded() }

        _ = try await harness.bootstrap(
            clientName: "wax-mcp-markdown-sync-test",
            includeToolsList: true
        )

        let started = try await harness.callTool(id: 61, name: "session_start", arguments: [:], timeout: 20)
        let sessionID = try requireString(try parseToolTextJSON(fromResponseLine: started), key: "session_id")

        _ = try await harness.callTool(
            id: 62,
            name: "remember",
            arguments: [
                "content": "Original markdown-managed fact anchor.",
                "memory_type": "fact",
                "durability": "durable",
            ],
            timeout: 20
        )
        _ = try await harness.callTool(
            id: 63,
            name: "remember",
            arguments: [
                "content": "Decision: promote DREAMS approvals into durable memory.",
                "session_id": sessionID,
            ],
            timeout: 20
        )

        let outputDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-markdown-sync-\(UUID().uuidString)", isDirectory: true)
        let export = try await harness.callTool(
            id: 64,
            name: "markdown_export",
            arguments: [
                "output_dir": outputDir.path,
                "session_id": sessionID,
            ],
            timeout: 20
        )
        let exportJSON = try parseToolTextJSON(fromResponseLine: export)
        let memoryPath = try requireString(exportJSON, key: "memory_md_path")
        let dreamsPath = try #require(exportJSON["dreams_path"] as? String)
        let dailyPaths = try requireArray(exportJSON, key: "daily_note_paths")
        let dailyPath = try #require(dailyPaths.first as? String)

        var memoryText = try String(contentsOfFile: memoryPath, encoding: .utf8)
        memoryText = memoryText.replacingOccurrences(
            of: "Original markdown-managed fact anchor.",
            with: "Updated markdown-managed fact anchor."
        )
        try memoryText.write(toFile: memoryPath, atomically: true, encoding: .utf8)

        let importedDailyText = "Imported daily note anchor."
        let dailyDateKey = URL(fileURLWithPath: dailyPath).deletingPathExtension().lastPathComponent
        let dailyMarker = MarkdownProjectionMarker(
            sourceKind: MarkdownProjectionKind.dailyNote.rawValue,
            hash: AgentBrokerService.stableHash(importedDailyText),
            memoryType: MemoryType.note.rawValue,
            durability: MemoryDurability.working.rawValue,
            dateKey: dailyDateKey
        )
        var dailyText = try String(contentsOfFile: dailyPath, encoding: .utf8)
        dailyText.append("\n- \(importedDailyText) \(BrokerMarkdownSync.markerComment(dailyMarker))\n")
        try dailyText.write(toFile: dailyPath, atomically: true, encoding: .utf8)

        var dreamsText = try String(contentsOfFile: dreamsPath, encoding: .utf8)
        dreamsText = dreamsText.replacingOccurrences(of: "- [ ]", with: "- [x]", options: [], range: dreamsText.range(of: "- [ ]"))
        try dreamsText.write(toFile: dreamsPath, atomically: true, encoding: .utf8)

        let sync = try await harness.callTool(
            id: 65,
            name: "markdown_sync",
            arguments: [
                "root_dir": outputDir.path,
            ],
            timeout: 60
        )
        let syncJSON = try parseToolTextJSON(fromResponseLine: sync)
        let counts = try requireObject(syncJSON, key: "counts")
        #expect((counts["updated"] as? Int ?? 0) >= 1)
        #expect((counts["created"] as? Int ?? 0) >= 1)
        #expect((counts["approved_dreams"] as? Int ?? 0) >= 1)

        let updatedFact = try await harness.callTool(
            id: 66,
            name: "search",
            arguments: [
                "query": "Updated markdown-managed fact anchor",
                "topK": 5,
            ],
            timeout: 20
        )
        #expect(updatedFact.contains("Updated markdown-managed fact anchor"))

        let importedDaily = try await harness.callTool(
            id: 67,
            name: "search",
            arguments: [
                "query": "Imported daily note anchor",
                "topK": 5,
            ],
            timeout: 20
        )
        #expect(importedDaily.contains("Imported daily note anchor"))

        let approvedDream = try await harness.callTool(
            id: 68,
            name: "search",
            arguments: [
                "query": "promote DREAMS approvals into durable memory",
                "topK": 5,
            ],
            timeout: 20
        )
        #expect(approvedDream.contains("DREAMS approvals"))
    }

    @Test(.timeLimit(.minutes(1)))
    func brokerAutoStartHandlesConcurrentFirstAccess() async throws {
        let sharedStoreURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-mcp-concurrent-start-\(UUID().uuidString)")
            .appendingPathExtension("wax")

        let first = try MCPServerProcessHarness(storeURL: sharedStoreURL)
        let second = try MCPServerProcessHarness(storeURL: sharedStoreURL)
        try first.start()
        try second.start()
        defer {
            first.terminateIfNeeded()
            second.terminateIfNeeded()
        }

        async let firstBootstrap: MCPServerProcessHarness.BootstrapResult = first.bootstrap(
            clientName: "wax-mcp-concurrent-first",
            initializeID: 11,
            includeToolsList: true,
            toolsListID: 12,
            initializeTimeout: 30,
            toolsListTimeout: 20
        )
        async let secondBootstrap: MCPServerProcessHarness.BootstrapResult = second.bootstrap(
            clientName: "wax-mcp-concurrent-second",
            initializeID: 21,
            includeToolsList: true,
            toolsListID: 22,
            initializeTimeout: 30,
            toolsListTimeout: 20
        )
        let firstResult = try await firstBootstrap
        let secondResult = try await secondBootstrap

        #expect(firstResult.initialize.contains(#""protocolVersion":"2024-11-05""#))
        #expect(firstResult.toolsList?.contains(#""name":"remember""#) == true)
        #expect(secondResult.initialize.contains(#""protocolVersion":"2024-11-05""#))
        #expect(secondResult.toolsList?.contains(#""name":"remember""#) == true)
    }

    @Test(
        .timeLimit(.minutes(3)),
        .disabled(
            if: ProcessInfo.processInfo.environment["WAX_TEST_MINILM"] != "1",
            "Set WAX_TEST_MINILM=1 to run MiniLM embedder inference tests"
        )
    )
    func waxMCPProcessRememberWithRealCoreMLEmbedder() async throws {
        let harness = try MCPServerProcessHarness(useRealEmbedder: true)
        try harness.start()
        defer { harness.terminateIfNeeded() }

        let initStart = Date()
        let bootstrap = try await harness.bootstrap(
            clientName: "wax-mcp-coreml-test",
            includeToolsList: true,
            toolsListID: 99,
            initializeTimeout: 20,
            toolsListTimeout: 5
        )
        let initElapsed = Date().timeIntervalSince(initStart)
        #expect(bootstrap.initialize.contains(#""protocolVersion":"2024-11-05""#))
        #expect(initElapsed < 10)

        // 200+ word content → forces 256-token bucket (NOT prewarmed)
        let longContent = """
        The architecture of modern distributed systems requires careful consideration \
        of consistency models, partition tolerance, and availability guarantees as \
        described by the CAP theorem. When designing microservices that communicate \
        via message queues and event-driven architectures, developers must account for \
        eventual consistency, idempotent message processing, and proper dead-letter \
        queue handling. The Swift programming language provides excellent support for \
        building concurrent applications through its actor model, which isolates \
        mutable state and prevents data races at compile time. Combined with async/await \
        syntax and structured concurrency via task groups, Swift enables developers to \
        write safe, performant server-side applications. Core ML on Apple platforms \
        offers on-device machine learning inference with support for neural engine \
        acceleration, but careful attention must be paid to model compilation, \
        sequence length bucketing, and thread pool management to avoid performance \
        bottlenecks. The MiniLM model produces 384-dimensional dense embeddings \
        suitable for semantic search and retrieval-augmented generation workflows.
        """

        var rememberResp = try await harness.callTool(
            id: 2,
            name: "remember",
            arguments: [
                "content": longContent,
                "cwd": harness.storeURL.deletingLastPathComponent().path,
            ],
            timeout: 120
        )
        let rememberJSON: [String: Any]
        do {
            rememberJSON = try parseToolTextJSON(fromResponseLine: rememberResp)
        } catch {
            // One retry: CoreML compile/load can lose a race under `swift test --parallel`.
            rememberResp = try await harness.callTool(
                id: 22,
                name: "remember",
                arguments: [
                    "content": longContent,
                    "cwd": harness.storeURL.deletingLastPathComponent().path,
                ],
                timeout: 120
            )
            rememberJSON = try parseToolTextJSON(fromResponseLine: rememberResp)
        }
        #expect((rememberJSON["status"] as? String) == "ok")

        let recallResp = try await harness.callTool(
            id: 3,
            name: "recall",
            arguments: ["query": "Swift concurrency", "limit": 3, "scope": "global"],
            timeout: 30
        )
        #expect(recallResp.contains("result"))

        try harness.closeInput()
        #expect(try await harness.waitForExit(timeout: 10) == EXIT_SUCCESS)
        let stderr = harness.stderrSnapshot()
        #expect(stderr.contains("wax-mcp v\(WaxMCPServerMetadata.version) starting"))
    }

    @Test(
        .timeLimit(.minutes(3)),
        .disabled(
            if: ProcessInfo.processInfo.environment["WAX_TEST_MINILM"] != "1",
            "Set WAX_TEST_MINILM=1 to run MiniLM semantic retrieval tests"
        )
    )
    func waxMCPProcessFindsParaphraseAcrossWorkingAndDurableMemory() async throws {
        let harness = try MCPServerProcessHarness(useRealEmbedder: true)
        try harness.start()
        defer { harness.terminateIfNeeded() }
        _ = try await harness.bootstrap(clientName: "semantic-paraphrase-test")
        _ = try await harness.callTool(id: 2, name: "session_open", arguments: [
            "project": "semantic-paraphrase-test",
        ])
        let fact = try await harness.callTool(id: 3, name: "remember", arguments: [
            "memory_type": "fact",
            "content": "The automobile needs its worn brake pads replaced before it is safe to drive.",
        ], timeout: 120)
        let factID = try requireString(try parseToolTextJSON(fromResponseLine: fact), key: "memory_id")
        _ = try await harness.callTool(id: 4, name: "remember", arguments: [
            "memory_type": "task_state",
            "content": "The forgotten account password can be recovered by requesting a reset link by email.",
        ], timeout: 120)
        _ = try await harness.callTool(id: 5, name: "remember", arguments: [
            "memory_type": "fact",
            "content": "Roast the vegetables with olive oil until the edges turn golden brown.",
        ], timeout: 120)
        for (offset, mode) in ["vector", "hybrid"].enumerated() {
            let response = try await harness.callTool(id: 6 + offset, name: "recall", arguments: [
                "query": "car stopping mechanism repair", "mode": mode, "limit": 3,
            ], timeout: 30)
            let payload = try parseToolTextJSON(fromResponseLine: response)
            let results = try #require(payload["results"] as? [[String: Any]])
            #expect(results.first?["id"] as? String == factID)
            #expect((results.first?["sources"] as? [String])?.contains("vector") == true)
            #expect((payload["effective_mode"] as? String)?.hasPrefix(mode) == true)
            #expect(payload["query_embedding_state"] as? String == "available")
        }
        _ = try await harness.callTool(id: 8, name: "session_close", arguments: [
            "content": "Verified semantic paraphrase retrieval with connection session defaults.",
        ])
    }

    @Test(.timeLimit(.minutes(1)))
    func waxMCPStartupReusesBrokerForSharedStore() async throws {
        let sharedStoreURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-mcp-startup-lock-\(UUID().uuidString)")
            .appendingPathExtension("wax")

        let first = try MCPServerProcessHarness(storeURL: sharedStoreURL)
        try first.start()
        defer { first.terminateIfNeeded() }

        _ = try await first.bootstrap(
            clientName: "wax-mcp-first-lock-test",
            includeToolsList: true
        )

        let second = try MCPServerProcessHarness(storeURL: sharedStoreURL)
        try second.start()
        defer { second.terminateIfNeeded() }

        let bootstrap = try await second.bootstrap(
            clientName: "wax-mcp-second-lock-test",
            includeToolsList: true,
            initializeTimeout: 10,
            toolsListTimeout: 10
        )
        // Reuse is pinned structurally: a second process that tried to take the
        // store lock itself fails with the "use a unique --store-path" guidance
        // asserted below. A wall-clock bound on process spawn flakes under
        // `swift test --parallel`; this test's one-minute `.timeLimit` catches hangs.
        let stderr = second.stderrSnapshot()
        #expect(bootstrap.initialize.contains(#""protocolVersion":"2024-11-05""#))
        #expect(bootstrap.toolsList?.contains(#""name":"remember""#) == true)
        #expect(!stderr.localizedCaseInsensitiveContains("use a unique --store-path"))
    }

    @Test(.timeLimit(.minutes(1)))
    func threeMCPClientsAttachToOneBrokerWithoutExclusiveLockTimeout() async throws {
        let sharedStoreURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-mcp-three-clients-\(UUID().uuidString)")
            .appendingPathExtension("wax")

        let first = try MCPServerProcessHarness(storeURL: sharedStoreURL)
        let second = try MCPServerProcessHarness(storeURL: sharedStoreURL)
        let third = try MCPServerProcessHarness(storeURL: sharedStoreURL)
        try first.start()
        try second.start()
        try third.start()
        defer {
            first.terminateIfNeeded()
            second.terminateIfNeeded()
            third.terminateIfNeeded()
        }

        _ = try await first.bootstrap(clientName: "wax-mcp-three-a", includeToolsList: true)
        _ = try await second.bootstrap(clientName: "wax-mcp-three-b", includeToolsList: true)
        _ = try await third.bootstrap(clientName: "wax-mcp-three-c", includeToolsList: true)

        let statsA = try await first.callTool(id: 41, name: "stats", arguments: [:], timeout: 15)
        let statsB = try await second.callTool(id: 42, name: "stats", arguments: [:], timeout: 15)
        let statsC = try await third.callTool(id: 43, name: "stats", arguments: [:], timeout: 15)
        #expect(!statsA.localizedCaseInsensitiveContains("Lock unavailable"))
        #expect(!statsB.localizedCaseInsensitiveContains("Lock unavailable"))
        #expect(!statsC.localizedCaseInsensitiveContains("Lock unavailable"))
        #expect(statsA.contains("frameCount") || statsA.contains("storePath"))
        #expect(first.brokerSocketPath == second.brokerSocketPath)
        #expect(second.brokerSocketPath == third.brokerSocketPath)
    }

    @Test(.timeLimit(.minutes(1)))
    func corpusSearchSkipsLockedBrokerManagedSessionStore() async throws {
        let harness = try MCPServerProcessHarness()
        try harness.start()
        defer { harness.terminateIfNeeded() }

        _ = try await harness.bootstrap(
            clientName: "wax-mcp-corpus-locked-session-test",
            includeToolsList: true
        )

        let lockedSessionStart = try await harness.callTool(id: 30, name: "session_start", arguments: [:], timeout: 20)
        let lockedSessionID = try requireString(try parseToolTextJSON(fromResponseLine: lockedSessionStart), key: "session_id")
        _ = try await harness.callTool(
            id: 31,
            name: "remember",
            arguments: [
                "content": "LOCKED_CORPUS_ONLY broker-managed session note",
                "session_id": lockedSessionID,
            ],
            timeout: 20
        )
        _ = try await harness.callTool(
            id: 32,
            name: "session_end",
            arguments: ["session_id": lockedSessionID],
            timeout: 20
        )

        let unlockedSessionStart = try await harness.callTool(id: 33, name: "session_start", arguments: [:], timeout: 20)
        let unlockedSessionID = try requireString(try parseToolTextJSON(fromResponseLine: unlockedSessionStart), key: "session_id")
        _ = try await harness.callTool(
            id: 34,
            name: "remember",
            arguments: [
                "content": "UNLOCKED_CORPUS_MATCH broker-managed session note",
                "session_id": unlockedSessionID,
            ],
            timeout: 20
        )
        _ = try await harness.callTool(
            id: 35,
            name: "session_end",
            arguments: ["session_id": unlockedSessionID],
            timeout: 20
        )

        let lockedStoreURL = harness.brokerSessionRootURL
            .appendingPathComponent("\(lockedSessionID).wax")
        let lockHolder = try await openTextOnlyMemory(at: lockedStoreURL, structuredMemoryEnabled: false)
        defer { Task { try? await lockHolder.close() } }

        let corpusSearch = try await harness.callTool(
            id: 36,
            name: "corpus_search",
            arguments: [
                "query": "UNLOCKED_CORPUS_MATCH",
                "mode": "text",
                "topK": 5,
                "rebuild": true,
            ],
            timeout: 20
        )
        let payload = try parseToolResourceJSON(
            fromResponseLine: corpusSearch,
            uriSuffix: "/corpus-search-summary"
        )
        let build = try requireObject(payload, key: "build")
        #expect(try requireInt(build, key: "stores_discovered") >= 2)
        #expect(try requireInt(build, key: "stores_indexed") >= 1)
        #expect(try requireInt(build, key: "stores_skipped") >= 1)
        let results = try requireArray(payload, key: "results")
        #expect(!results.isEmpty)
        #expect(results.contains { result in
            guard let object = try? requireJSONObject(result) else {
                return false
            }
            let preview = object["preview"] as? String ?? ""
            return preview.contains("UNLOCKED") && preview.contains("MATCH")
        })
    }

    @Test(.timeLimit(.minutes(2)))
    func stdioRememberOversizeKeepsProcessAlive() async throws {
        let harness = try MCPServerProcessHarness()
        try harness.start()
        defer { harness.terminateIfNeeded() }

        _ = try await harness.bootstrap(clientName: "wax-mcp-oversize-remember", includeToolsList: true)
        let pid = harness.processIdentifier
        #expect(harness.isRunning)

        for (id, count) in [(10, 131_073), (11, 1_048_576), (12, 1_100_000)] {
            let response = try await harness.callTool(
                id: id,
                name: "remember",
                arguments: ["content": String(repeating: "a", count: count)],
                timeout: 30
            )
            #expect(harness.isRunning, "wax-mcp died after remember \(count) bytes; pid=\(pid)")
            #expect(response.contains("131072") || response.localizedCaseInsensitiveContains("maxContent"))
            #expect(response.contains("isError") || response.contains("error") || response.contains("content exceeds"))
        }

        #expect(harness.isRunning)
        #expect(harness.processIdentifier == pid)
    }

    @Test(.timeLimit(.minutes(1)))
    func customStorePathDoesNotWriteProductSessionRoot() async throws {
        let productSessions = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/share/waxmcp/sessions", isDirectory: true)
        let before = Set(
            (try? FileManager.default.contentsOfDirectory(atPath: productSessions.path)) ?? []
        )

        let sessionRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-sess-explicit-\(UUID().uuidString)", isDirectory: true)
        let harness = try MCPServerProcessHarness(
            extraArguments: ["--session-root", sessionRoot.path],
            isolateSessionRootEnv: false
        )
        try harness.start()
        defer { harness.terminateIfNeeded() }

        _ = try await harness.bootstrap(clientName: "wax-mcp-session-root-flag", includeToolsList: true)
        let started = try await harness.callTool(
            id: 3,
            name: "session_start",
            arguments: ["verbosity": "verbose"],
            timeout: 20
        )
        #expect(started.contains("store_path"))
        #expect(started.contains(sessionRoot.path))

        let after = Set(
            (try? FileManager.default.contentsOfDirectory(atPath: productSessions.path)) ?? []
        )
        #expect(after.subtracting(before).isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func isolatedCustomStoreDoesNotCreateProductSessionFiles() async throws {
        let productSessions = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/share/waxmcp/sessions", isDirectory: true)
        let before = Set(
            (try? FileManager.default.contentsOfDirectory(atPath: productSessions.path)) ?? []
        )

        let harness = try MCPServerProcessHarness(isolateSessionRootEnv: false)
        try harness.start()
        defer { harness.terminateIfNeeded() }

        _ = try await harness.bootstrap(clientName: "wax-mcp-isolated-store-no-product-sessions")
        let started = try await harness.callTool(
            id: 3,
            name: "session_start",
            arguments: ["verbosity": "verbose"],
            timeout: 20
        )
        #expect(started.contains("store_path"))
        #expect(started.contains("/.local/share/waxmcp/sessions") == false)

        let after = Set(
            (try? FileManager.default.contentsOfDirectory(atPath: productSessions.path)) ?? []
        )
        #expect(after.subtracting(before).isEmpty)
        #expect(harness.storeURL.path.contains(".local/share/waxmcp/sessions") == false)

        let storeParent = harness.storeURL.deletingLastPathComponent()
        let siblingSessions = (try? FileManager.default.contentsOfDirectory(at: storeParent, includingPropertiesForKeys: nil)) ?? []
        #expect(siblingSessions.contains { $0.lastPathComponent.hasPrefix("sessions-") })
    }

    @Test(.timeLimit(.minutes(1)))
    func twoClientsStatsDoNotImpersonateEachOther() async throws {
        let sharedStoreURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-mcp-stats-impersonation-\(UUID().uuidString)")
            .appendingPathExtension("wax")
        let first = try MCPServerProcessHarness(storeURL: sharedStoreURL)
        let second = try MCPServerProcessHarness(storeURL: sharedStoreURL)
        try first.start()
        try second.start()
        defer {
            first.terminateIfNeeded()
            second.terminateIfNeeded()
        }

        _ = try await first.bootstrap(clientName: "wax-mcp-stats-client-a")
        _ = try await second.bootstrap(clientName: "wax-mcp-stats-client-b")

        let startA = try await first.callTool(id: 3, name: "session_start", arguments: [:], timeout: 20)
        let startB = try await second.callTool(id: 3, name: "session_start", arguments: [:], timeout: 20)
        let sessionA = try requireString(try parseToolTextJSON(fromResponseLine: startA), key: "session_id")
        let sessionB = try requireString(try parseToolTextJSON(fromResponseLine: startB), key: "session_id")
        #expect(sessionA != sessionB)

        let statsA = try await first.callTool(id: 4, name: "stats", arguments: [:], timeout: 20)
        let statsB = try await second.callTool(id: 4, name: "stats", arguments: [:], timeout: 20)
        let sessionObjectA = try requireObject(try parseToolTextJSON(fromResponseLine: statsA), key: "session")
        let sessionObjectB = try requireObject(try parseToolTextJSON(fromResponseLine: statsB), key: "session")
        #expect(sessionObjectA["session_id"] as? String == sessionA)
        #expect(sessionObjectB["session_id"] as? String == sessionB)
        #expect(sessionA != sessionB)
    }

    @Test
    func waxMCPAndCLIVersionFlagsExitZero() async throws {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let packageJSON = packageRoot
            .appendingPathComponent("Resources/npm/waxmcp/package.json")
        let packageData = try Data(contentsOf: packageJSON)
        let packageObject = try JSONSerialization.jsonObject(with: packageData) as? [String: Any]
        let expectedVersion = try #require(packageObject?["version"] as? String)

        let mcp = try MCPServerProcessHarness.waxMCPBinaryURLForTests(packageRoot: packageRoot)
        try await expectVersion(executable: mcp, expectedSubstring: expectedVersion)

        let cliCandidates = [
            mcp.deletingLastPathComponent().appendingPathComponent("wax-cli"),
            packageRoot.appendingPathComponent(".build/debug/wax-cli"),
            packageRoot.appendingPathComponent(".build/arm64-apple-macosx/debug/wax-cli"),
        ]
        let cli = try #require(cliCandidates.first { FileManager.default.isExecutableFile(atPath: $0.path) })
        try await expectVersion(executable: cli, expectedSubstring: expectedVersion)
    }
}

private func expectVersion(executable: URL, expectedSubstring: String) async throws {
    let (status, output, err) = try await BlockingWork.run { try runVersion(executable: executable) }
    #expect(status == 0)
    #expect((output + err).contains(expectedSubstring))
}

/// Runs `--version` on a GCD thread, off the cooperative pool.
private func runVersion(executable: URL) throws -> (Int32, String, String) {
    let process = Process()
    process.executableURL = executable
    process.arguments = ["--version"]
    let stdout = Pipe()
    let stderr = Pipe()
    process.standardOutput = stdout
    process.standardError = stderr
    try process.run()
    process.waitUntilExit()
    let output = String(data: stdout.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    let err = String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    return (process.terminationStatus, output, err)
}
#endif
