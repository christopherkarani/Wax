#if MCPServer
import Foundation
import Testing
@testable import Wax
@testable import WaxBroker
import WaxCore
@testable import wax_mcp
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// What sessions and searches do through a running server and broker.
extension WaxMCPProcessTests {
    @Test(.timeLimit(.minutes(1)))
    func brokerManagedSessionLifecycleScopesRecallAndRejectsEndedHandoff() async throws {
        let harness = try MCPServerProcessHarness()
        try harness.start()
        defer { harness.terminateIfNeeded() }

        _ = try await harness.bootstrap(
            clientName: "wax-mcp-session-test",
            includeToolsList: true
        )

        let sessionStart = try await harness.callTool(id: 3, name: "session_start", arguments: [:], timeout: 20)
        let sessionStartJSON = try parseToolTextJSON(fromResponseLine: sessionStart)
        let sessionID = try requireString(sessionStartJSON, key: "session_id")

        _ = try await harness.callTool(
            id: 4,
            name: "remember",
            arguments: [
                "content": "GLOBAL_ONLY_ABC broker regression anchor",
                "cwd": harness.storeURL.deletingLastPathComponent().path,
            ],
            timeout: 20
        )
        _ = try await harness.callTool(
            id: 5,
            name: "remember",
            arguments: [
                "content": "SESSION_ONLY_XYZ broker regression anchor",
                "session_id": sessionID,
            ],
            timeout: 20
        )

        let recall = try await harness.callTool(
            id: 6,
            name: "recall",
            arguments: [
                "query": "SESSION_ONLY_XYZ",
                "session_id": sessionID,
                "scope": "global",
                "include_working": true,
                "limit": 10,
            ],
            timeout: 20
        )
        #expect(recall.contains("SESSION_ONLY_XYZ"))
        #expect(recall.contains("GLOBAL_") && recall.contains("ABC"))

        _ = try await harness.callTool(
            id: 7,
            name: "session_end",
            arguments: ["session_id": sessionID],
            timeout: 20
        )

        let handoff = try await harness.callTool(
            id: 8,
            name: "handoff",
            arguments: [
                "content": "should fail after session end",
                "session_id": sessionID,
            ],
            timeout: 20
        )
        #expect(handoff.contains("not active") || handoff.contains("has ended") || handoff.contains("resumable=false"))
    }

    @Test(.timeLimit(.minutes(1)))
    func brokerBackedStatsReflectActiveSessionState() async throws {
        let harness = try MCPServerProcessHarness()
        try harness.start()
        defer { harness.terminateIfNeeded() }

        _ = try await harness.bootstrap(
            clientName: "wax-mcp-broker-stats-session-test",
            includeToolsList: true
        )

        let sessionStart = try await harness.callTool(id: 81, name: "session_start", arguments: [:], timeout: 20)
        let sessionID = try requireString(try parseToolTextJSON(fromResponseLine: sessionStart), key: "session_id")

        _ = try await harness.callTool(
            id: 82,
            name: "remember",
            arguments: [
                "content": "SESSION_STATS_VISIBLE broker-managed session note",
                "session_id": sessionID,
            ],
            timeout: 20
        )

        let stats = try await harness.callTool(
            id: 83,
            name: "stats",
            arguments: [:],
            timeout: 20
        )
        let statsJSON = try parseToolTextJSON(fromResponseLine: stats)
        let session = try requireObject(statsJSON, key: "session")
        #expect((session["active"] as? Bool) == true)
        #expect((session["session_id"] as? String) == sessionID)
        #expect((session["sessionFrameCount"] as? Int ?? 0) >= 1)
        #expect((session["activeSessionCount"] as? Int) == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func brokerBackedSessionSynthesizePromotesDefaultSessionWrites() async throws {
        let harness = try MCPServerProcessHarness()
        try harness.start()
        defer { harness.terminateIfNeeded() }

        _ = try await harness.bootstrap(
            clientName: "wax-mcp-broker-synthesize-test",
            includeToolsList: true
        )

        let sessionStart = try await harness.callTool(id: 9, name: "session_start", arguments: [:], timeout: 20)
        let sessionID = try requireString(try parseToolTextJSON(fromResponseLine: sessionStart), key: "session_id")

        _ = try await harness.callTool(
            id: 10,
            name: "remember",
            arguments: [
                "content": "Decision: promote default session notes when they clearly encode a decision.",
                "session_id": sessionID,
            ],
            timeout: 20
        )

        let synthesize = try await harness.callTool(
            id: 11,
            name: "session_synthesize",
            arguments: ["session_id": sessionID],
            timeout: 20
        )
        let synthesisJSON = try parseToolResourceJSON(
            fromResponseLine: synthesize,
            uriSuffix: "session-synthesize-summary"
        )
        let candidates = try requireArray(synthesisJSON, key: "durable_candidates")
        #expect(candidates.contains { candidate in
            guard let object = try? requireJSONObject(candidate) else {
                return false
            }
            return object["suggested_type"] as? String == "decision"
        })

        let promote = try await harness.callTool(
            id: 12,
            name: "memory_promote",
            arguments: [
                "session_id": sessionID,
                "approve": true,
            ],
            timeout: 20
        )
        let promoteJSON = try parseToolTextJSON(fromResponseLine: promote)
        let metadata = try requireObject(promoteJSON, key: "metadata")
        #expect(try requireString(metadata, key: "wax.memory_type") == "decision")
    }

    @Test(.timeLimit(.minutes(1)))
    func brokerBackedMemorySearchSignalsInfluenceSynthesis() async throws {
        let harness = try MCPServerProcessHarness()
        try harness.start()
        defer { harness.terminateIfNeeded() }

        _ = try await harness.bootstrap(
            clientName: "wax-mcp-broker-memory-search-signals",
            includeToolsList: true
        )

        let sessionStart = try await harness.callTool(id: 70, name: "session_start", arguments: [:], timeout: 20)
        let sessionID = try requireString(try parseToolTextJSON(fromResponseLine: sessionStart), key: "session_id")

        _ = try await harness.callTool(
            id: 71,
            name: "remember",
            arguments: [
                "content": "Decision: broker memory_search retrieval signals should influence synthesis and promotion.",
                "session_id": sessionID,
            ],
            timeout: 20
        )

        for (id, query) in [(72, "retrieval signals"), (73, "synthesis promotion")] {
            _ = try await harness.callTool(
                id: id,
                name: "memory_search",
                arguments: [
                    "query": query,
                    "session_id": sessionID,
                    "mode": "text",
                    "topK": 5,
                    "include_working": true,
                    "include_episodic": false,
                    "include_durable": false,
                ],
                timeout: 20
            )
        }

        let synthesize = try await harness.callTool(
            id: 74,
            name: "session_synthesize",
            arguments: ["session_id": sessionID],
            timeout: 20
        )
        let synthesisJSON = try parseToolResourceJSON(
            fromResponseLine: synthesize,
            uriSuffix: "session-synthesize-summary"
        )
        let candidates = try requireArray(synthesisJSON, key: "durable_candidates")
        let matching = try #require(candidates.first(where: { candidate in
            guard let object = try? requireJSONObject(candidate) else { return false }
            return ((object["summary"] as? String) ?? "").contains("broker memory_search retrieval signals")
        }))
        let matchingObject = try requireJSONObject(matching)
        #expect((matchingObject["recall_count"] as? Int ?? 0) >= 2)
        #expect((matchingObject["unique_query_count"] as? Int ?? 0) >= 2)
        #expect((matchingObject["average_relevance_score"] as? Double ?? 0) > 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func brokerRecordRetrievalHitsCanonicalizesChunkFrameIDs() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-broker-retrieval-signals-\(UUID().uuidString)", isDirectory: true)
        let storeURL = rootURL.appendingPathComponent("memory.wax")
        let sessionRootURL = rootURL.appendingPathComponent("sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)

        let service = try await AgentBrokerService(
            storePath: storeURL.path,
            sessionRootPath: sessionRootURL.path,
            noEmbedder: true,
            embedderChoice: "auto",
            requireVector: false
        )

        var deferredError: Error?
        do {
            let started = await service.handle(.init(command: "session_start"))
            #expect(started.ok == true)
            let startedPayload = try #require(started.payload?.objectValue)
            let sessionIDString = try #require(startedPayload["session_id"]?.stringValue)
            let sessionID = try #require(UUID(uuidString: sessionIDString))

            let content = Array(
                repeating: "CHUNK_SIGNAL_ANCHOR repeated broker session content to force chunk creation and retrieval accounting coverage.",
                count: 80
            ).joined(separator: " ")
            let append = await service.handle(.init(
                command: "memory_append",
                arguments: [
                    "content": .string(content),
                    "session_id": .string(sessionIDString),
                ]
            ))
            #expect(append.ok == true)

            let search = await service.handle(.init(
                command: "search",
                arguments: [
                    "query": .string("CHUNK_SIGNAL_ANCHOR"),
                    "mode": .string("text"),
                    "topK": .int(10),
                    "session_id": .string(sessionIDString),
                ]
            ))
            #expect(search.ok == true)
            let searchPayload = try #require(search.payload?.objectValue)
            let searchResults = try #require(searchPayload["results"]?.arrayValue)
            let searchFrameIDs = searchResults.compactMap { result -> UInt64? in
                result.objectValue?["frameId"]?.intValue.map(UInt64.init)
            }
            let rawFrameID = try #require(searchFrameIDs.first)

            let memorySearch = await service.handle(.init(
                command: "memory_search",
                arguments: [
                    "query": .string("CHUNK_SIGNAL_ANCHOR"),
                    "mode": .string("text"),
                    "topK": .int(10),
                    "session_id": .string(sessionIDString),
                    "include_working": .bool(true),
                    "include_episodic": .bool(false),
                    "include_durable": .bool(false),
                ]
            ))
            #expect(memorySearch.ok == true)
            let memorySearchPayload = try #require(memorySearch.payload?.objectValue)
            let memorySearchResults = try #require(memorySearchPayload["results"]?.arrayValue)
            let memorySearchFrameIDs = memorySearchResults.compactMap { result -> UInt64? in
                result.objectValue?["frame_id"]?.intValue.map(UInt64.init)
            }
            let canonicalFrameID = try #require(memorySearchFrameIDs.first)
            #expect(canonicalFrameID != rawFrameID)

            let manifest = try BrokerSessionPersistence.loadManifest(rootURL: sessionRootURL, sessionID: sessionID)
            let signals = BrokerSessionPersistence.recallSignals(
                from: try BrokerSessionPersistence.loadEvents(from: URL(fileURLWithPath: manifest.eventLogPath))
            )
            #expect(signals[rawFrameID] == nil)
            let signal = try #require(signals[canonicalFrameID])
            #expect(signal.recallCount == 2)
            #expect(signal.uniqueQueryCount == 1)
            #expect(signal.averageScore > 0)
        } catch {
            deferredError = error
        }

        do {
            try await service.close()
        } catch {
            if deferredError == nil {
                deferredError = error
            }
        }
        try? FileManager.default.removeItem(at: rootURL)
        if let deferredError {
            throw deferredError
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func brokerBackedMemoryPromotePreservesLockedOverride() async throws {
        let harness = try MCPServerProcessHarness()
        try harness.start()
        defer { harness.terminateIfNeeded() }

        _ = try await harness.bootstrap(
            clientName: "wax-mcp-broker-promote-override-test",
            includeToolsList: true
        )

        let sessionStart = try await harness.callTool(id: 13, name: "session_start", arguments: [:], timeout: 20)
        let sessionID = try requireString(try parseToolTextJSON(fromResponseLine: sessionStart), key: "session_id")

        _ = try await harness.callTool(
            id: 14,
            name: "remember",
            arguments: [
                "content": "Decision: preserve promote overrides for locked durable memories.",
                "session_id": sessionID,
            ],
            timeout: 20
        )

        let promote = try await harness.callTool(
            id: 15,
            name: "memory_promote",
            arguments: [
                "session_id": sessionID,
                "approve": true,
                "locked": true,
            ],
            timeout: 20
        )
        let promoteJSON = try parseToolTextJSON(fromResponseLine: promote)
        let metadata = try requireObject(promoteJSON, key: "metadata")
        #expect(try requireString(metadata, key: "wax.durability") == "locked")
        #expect(try requireString(metadata, key: "wax.reviewed") == "true")
    }

    @Test(.timeLimit(.minutes(1)))
    func brokerBackedKnowledgeCaptureDefaultsToDurable() async throws {
        let harness = try MCPServerProcessHarness()
        try harness.start()
        defer { harness.terminateIfNeeded() }

        _ = try await harness.bootstrap(
            clientName: "wax-mcp-broker-knowledge-capture-test",
            includeToolsList: true
        )

        let capture = try await harness.callTool(
            id: 16,
            name: "knowledge_capture",
            arguments: [
                "content": "Wax keeps durable broker knowledge in the long-term store by default.",
            ],
            timeout: 20
        )
        let captureJSON = try parseToolTextJSON(fromResponseLine: capture)
        #expect(try requireString(captureJSON, key: "durability") == "durable")
    }

    @Test(.timeLimit(.minutes(1)))
    func brokerBackedMemorySearchAndGetExposeStableMemoryIDs() async throws {
        let harness = try MCPServerProcessHarness()
        try harness.start()
        defer { harness.terminateIfNeeded() }

        _ = try await harness.bootstrap(
            clientName: "wax-mcp-broker-memory-search-get-test",
            includeToolsList: true
        )

        let sessionStart = try await harness.callTool(
            id: 17,
            name: "session_start",
            arguments: ["agent_id": "openclaw-agent", "run_id": "run-001"],
            timeout: 20
        )
        let sessionID = try requireString(try parseToolTextJSON(fromResponseLine: sessionStart), key: "session_id")

        _ = try await harness.callTool(
            id: 18,
            name: "remember",
            arguments: [
                "content": "Durable memory anchor: Wax is the long-term source of truth.",
                "memory_type": "decision",
                "durability": "durable",
            ],
            timeout: 20
        )
        _ = try await harness.callTool(
            id: 19,
            name: "memory_append",
            arguments: [
                "content": "Working memory anchor: current task is OpenClaw adapter implementation.",
                "session_id": sessionID,
            ],
            timeout: 20
        )

        let search = try await harness.callTool(
            id: 20,
            name: "memory_search",
            arguments: [
                "query": "anchor",
                "session_id": sessionID,
                "topK": 6,
                "mode": "text",
            ],
            timeout: 20
        )
        let searchJSON = try parseToolResourceJSON(fromResponseLine: search, uriSuffix: "memory-search-summary")
        let results = try requireArray(searchJSON, key: "results")
        #expect(results.contains { result in
            guard let object = try? requireJSONObject(result) else { return false }
            return (object["horizon"] as? String) == "working"
        })
        #expect(results.contains { result in
            guard let object = try? requireJSONObject(result) else { return false }
            return (object["horizon"] as? String) == "durable"
        })

        let pattern = #"working:[0-9A-F-]+:[0-9]+"#
        let regex = try NSRegularExpression(pattern: pattern)
        let searchRange = NSRange(search.startIndex..<search.endIndex, in: search)
        let match = try #require(regex.firstMatch(in: search, range: searchRange))
        let workingRange = try #require(Range(match.range, in: search))
        let workingID = String(search[workingRange])

        let get = try await harness.callTool(
            id: 21,
            name: "memory_get",
            arguments: ["memory_id": workingID],
            timeout: 20
        )
        #expect(get.contains("OpenClaw adapter implementation"))
    }

    @Test(.timeLimit(.minutes(1)))
    func brokerBackedSessionMemorySurvivesRestartButEndedSessionDoesNotResume() async throws {
        // New contract: stdio EOF is transport teardown, which checkpoints (closes)
        // the bound session. The closed session cannot be resumed by id, but its
        // memory is harvested at close and stays searchable from the next process.
        let sharedStoreURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-mcp-session-resume-\(UUID().uuidString)")
            .appendingPathExtension("wax")

        let first = try MCPServerProcessHarness(storeURL: sharedStoreURL)
        try first.start()
        _ = try await first.bootstrap(clientName: "wax-mcp-session-resume-first", includeToolsList: true)

        let started = try await first.callTool(
            id: 31,
            name: "session_start",
            arguments: ["agent_id": "openclaw-agent", "run_id": "resume-run"],
            timeout: 20
        )
        let startedJSON = try parseToolTextJSON(fromResponseLine: started)
        let sessionID = try requireString(startedJSON, key: "session_id")

        _ = try await first.callTool(
            id: 32,
            name: "memory_append",
            arguments: [
                "content": "Resume anchor: persisted session memory survives broker restart.",
                "session_id": sessionID,
            ],
            timeout: 20
        )
        first.terminateIfNeeded()

        let second = try MCPServerProcessHarness(storeURL: sharedStoreURL)
        try second.start()
        defer { second.terminateIfNeeded() }
        _ = try await second.bootstrap(clientName: "wax-mcp-session-resume-second", includeToolsList: true)

        let resumed = try await second.callTool(
            id: 33,
            name: "session_resume",
            arguments: ["session_id": sessionID],
            timeout: 20
        )
        let resumedJSON = try parseToolTextJSON(fromResponseLine: resumed)
        #expect((resumedJSON["resumed"] as? Bool) == nil)
        #expect((resumedJSON["message"] as? String)?.contains("ended") == true)

        let search = try await second.callTool(
            id: 34,
            name: "memory_search",
            arguments: [
                "query": "resume anchor",
                "mode": "text",
            ],
            timeout: 20
        )
        let searchJSON = try parseToolResourceJSON(fromResponseLine: search, uriSuffix: "memory-search-summary")
        let results = try requireArray(searchJSON, key: "results")
        #expect(results.contains { result in
            guard let object = try? requireJSONObject(result) else { return false }
            return (object["preview"] as? String)?.contains("persisted session memory survives broker restart") == true
        })
    }

    @Test(.timeLimit(.minutes(1)))
    func brokerBackedCompactContextDoesNotLoseSessionMemoryAcrossRepeatedCheckpoints() async throws {
        let harness = try MCPServerProcessHarness()
        try harness.start()
        defer { harness.terminateIfNeeded() }

        _ = try await harness.bootstrap(
            clientName: "wax-mcp-compact-context-test",
            includeToolsList: true
        )

        let started = try await harness.callTool(id: 41, name: "session_start", arguments: [:], timeout: 20)
        let sessionID = try requireString(try parseToolTextJSON(fromResponseLine: started), key: "session_id")

        _ = try await harness.callTool(
            id: 42,
            name: "memory_append",
            arguments: [
                "content": "Checkpoint anchor: do not lose session memory after repeated compact_context calls.",
                "session_id": sessionID,
            ],
            timeout: 20
        )
        _ = try await harness.callTool(
            id: 43,
            name: "memory_append",
            arguments: [
                "content": "Context budget anchor: preserve session notes while compacting.",
                "session_id": sessionID,
            ],
            timeout: 20
        )

        let compactA = try await harness.callTool(
            id: 44,
            name: "compact_context",
            arguments: [
                "query": "checkpoint anchor",
                "session_id": sessionID,
                "token_budget": 512,
                "mode": "text",
            ],
            timeout: 20
        )
        let compactAJSON = try parseToolResourceJSON(fromResponseLine: compactA, uriSuffix: "compact-context-summary")
        #expect(try requireString(compactAJSON, key: "compacted_text").contains("Checkpoint anchor"))

        _ = try await harness.callTool(
            id: 45,
            name: "compact_context",
            arguments: [
                "query": "context budget anchor",
                "session_id": sessionID,
                "token_budget": 512,
                "mode": "text",
            ],
            timeout: 20
        )

        let search = try await harness.callTool(
            id: 46,
            name: "memory_search",
            arguments: [
                "query": "checkpoint anchor",
                "session_id": sessionID,
                "mode": "text",
            ],
            timeout: 20
        )
        let searchJSON = try parseToolResourceJSON(fromResponseLine: search, uriSuffix: "memory-search-summary")
        let results = try requireArray(searchJSON, key: "results")
        #expect(results.contains { result in
            guard let object = try? requireJSONObject(result) else { return false }
            return (object["preview"] as? String)?.contains("do not lose session memory") == true
        })
    }

    @Test(.timeLimit(.minutes(1)))
    func brokerBackedMemorySearchDoesNotLeakAcrossSessions() async throws {
        let harness = try MCPServerProcessHarness()
        try harness.start()
        defer { harness.terminateIfNeeded() }

        _ = try await harness.bootstrap(
            clientName: "wax-mcp-cross-session-isolation-test",
            includeToolsList: true
        )

        let startedA = try await harness.callTool(id: 47, name: "session_start", arguments: [:], timeout: 20)
        let sessionA = try requireString(try parseToolTextJSON(fromResponseLine: startedA), key: "session_id")
        let startedB = try await harness.callTool(id: 48, name: "session_start", arguments: [:], timeout: 20)
        let sessionB = try requireString(try parseToolTextJSON(fromResponseLine: startedB), key: "session_id")

        _ = try await harness.callTool(
            id: 49,
            name: "memory_append",
            arguments: [
                "content": "SESSION_A_PRIVATE_ANCHOR do not leak this note into other session searches.",
                "session_id": sessionA,
            ],
            timeout: 20
        )
        _ = try await harness.callTool(
            id: 50,
            name: "memory_append",
            arguments: [
                "content": "SESSION_B_PRIVATE_ANCHOR this note belongs only to session B.",
                "session_id": sessionB,
            ],
            timeout: 20
        )

        let isolated = try await harness.callTool(
            id: 51,
            name: "memory_search",
            arguments: [
                "query": "SESSION_B_PRIVATE_ANCHOR",
                "session_id": sessionA,
                "mode": "text",
                "topK": 5,
            ],
            timeout: 20
        )
        let isolatedJSON = try parseToolResourceJSON(fromResponseLine: isolated, uriSuffix: "memory-search-summary")
        let isolatedResults = try requireArray(isolatedJSON, key: "results")
        #expect(!isolatedResults.contains { result in
            guard let object = try? requireJSONObject(result) else { return false }
            return (object["preview"] as? String)?.contains("SESSION_B_PRIVATE_ANCHOR") == true
        })

        let visible = try await harness.callTool(
            id: 52,
            name: "memory_search",
            arguments: [
                "query": "SESSION_A_PRIVATE_ANCHOR",
                "session_id": sessionA,
                "mode": "text",
                "topK": 5,
            ],
            timeout: 20
        )
        let visibleJSON = try parseToolResourceJSON(fromResponseLine: visible, uriSuffix: "memory-search-summary")
        let visibleResults = try requireArray(visibleJSON, key: "results")
        #expect(!visibleResults.isEmpty)
        #expect(visibleResults.contains { result in
            guard let object = try? requireJSONObject(result) else { return false }
            return (object["session_id"] as? String) == sessionA && (object["horizon"] as? String) == "working"
        })
    }

    @Test(.timeLimit(.minutes(2)))
    func brokerBackedHighVolumeWorkingMemoryRemainsSearchable() async throws {
        let harness = try MCPServerProcessHarness()
        try harness.start()
        defer { harness.terminateIfNeeded() }

        _ = try await harness.bootstrap(
            clientName: "wax-mcp-high-volume-session-test",
            includeToolsList: true
        )

        let started = try await harness.callTool(id: 53, name: "session_start", arguments: [:], timeout: 20)
        let sessionID = try requireString(try parseToolTextJSON(fromResponseLine: started), key: "session_id")

        for index in 0..<8 {
            _ = try await harness.callTool(
                id: 100 + index,
                name: "memory_append",
                arguments: [
                    "content": "HIGH_VOLUME_ANCHOR_\(index) broker session memory event \(index) for endurance coverage.",
                    "session_id": sessionID,
                ],
                timeout: 20
            )
        }

        _ = try await harness.callTool(
            id: 180,
            name: "compact_context",
            arguments: [
                "query": "HIGH_VOLUME_ANCHOR_5",
                "session_id": sessionID,
                "token_budget": 768,
                "mode": "text",
            ],
            timeout: 20
        )

        let search = try await harness.callTool(
            id: 181,
            name: "memory_search",
            arguments: [
                "query": "HIGH_VOLUME_ANCHOR_5",
                "session_id": sessionID,
                "mode": "text",
                "topK": 8,
            ],
            timeout: 20
        )
        let searchJSON = try parseToolResourceJSON(fromResponseLine: search, uriSuffix: "memory-search-summary")
        let results = try requireArray(searchJSON, key: "results")
        #expect(!results.isEmpty)
        #expect(search.contains("HIGH_VOLUME_ANCHOR_5"))
    }
}
#endif
