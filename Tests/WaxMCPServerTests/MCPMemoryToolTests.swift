#if MCPServer
import Foundation
import MCP
import Testing
@testable import Wax
@testable import WaxBroker
import WaxCore
@testable import wax_mcp

@Test
func toolsRememberRecallSearchFlushStatsHappyPath() async throws {
    try await withAgentBrokerService { service, _ in
        let rememberResult = await WaxMCPTools.handleCall(
            params: .init(
                name: "remember",
                arguments: [
                    "content": "Swift actors isolate mutable state.",
                    "metadata": ["source": "test-suite", "rank": 1],
                ]
            ),
            broker: service
        )
        #expect(rememberResult.isError != true)

        let recallResult = await WaxMCPTools.handleCall(
            params: .init(name: "recall", arguments: ["query": "actors", "limit": 3, "scope": "global"]),
            broker: service
        )
        #expect(recallResult.isError != true)
        let recallJSON = try parseJSONText(in: recallResult)
        #expect((recallJSON["query"] as? String) == "actors")
        #expect((recallJSON["result_count"] as? Int) == 1)

        let searchResult = await WaxMCPTools.handleCall(
            params: .init(
                name: "search",
                arguments: ["query": "actors", "mode": "text", "topK": 5]
            ),
            broker: service
        )
        #expect(searchResult.isError != true)
        #expect(!firstText(in: searchResult).isEmpty)

        let statsResult = await WaxMCPTools.handleCall(
            params: .init(name: "stats", arguments: [:]),
            broker: service
        )
        #expect(statsResult.isError != true)
        #expect(firstText(in: statsResult).contains("\"frameCount\""))
    }
}

@Test
func rememberDefaultAutoCommitMakesDataImmediatelyRecallable() async throws {
    try await withAgentBrokerService { service, _ in
        let seed = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let queryToken = "rememberautoquery\(seed.prefix(8))"
        let marker = "rememberautomarker\(seed.suffix(8))"
        let markerNeedle = String(marker.prefix(14))

        let rememberResult = await WaxMCPTools.handleCall(
            params: .init(
                name: "remember",
                arguments: ["content": .string("\(queryToken) \(marker)")]
            ),
            broker: service
        )
        #expect(rememberResult.isError != true)
        let rememberJSON = try parseJSONText(in: rememberResult)
        #expect((rememberJSON["status"] as? String) == "ok")

        let statsResult = await WaxMCPTools.handleCall(
            params: .init(name: "stats", arguments: [:]),
            broker: service
        )
        #expect(statsResult.isError != true)
        let statsJSON = try parseJSONText(in: statsResult)
        #expect((statsJSON["pendingFrames"] as? Int ?? -1) == 0)

        let recallResult = await WaxMCPTools.handleCall(
            params: .init(name: "recall", arguments: ["query": .string(queryToken), "limit": .int(5), "scope": .string("global")]),
            broker: service
        )
        #expect(recallResult.isError != true)
        #expect(firstText(in: recallResult).contains(markerNeedle))
    }
}

@Test
func rememberRejectsSecretLikeDurableMemory() async throws {
    try await withAgentBrokerService { service, _ in
        let result = await WaxMCPTools.handleCall(
            params: .init(name: "remember", arguments: [
                "content": .string("OPENAI_API_KEY=sk-1234567890abcdefghijklmnop"),
                "memory_type": .string("decision"),
                "durability": .string("durable"),
            ]),
            broker: service
        )
        #expect(result.isError == true)
        #expect(firstText(in: result).contains("secret-like content"))
    }
}

@Test
func rememberSearchAndRecallExposeTypedExplainableMemory() async throws {
    try await withAgentBrokerService { service, _ in
        let remember = await WaxMCPTools.handleCall(
            params: .init(name: "remember", arguments: [
                "content": .string("Chris prefers concise summaries for release notes."),
                "memory_type": .string("user_preference"),
                "durability": .string("durable"),
                "project": .string("Wax"),
                "repo": .string("Wax"),
                "reviewed": .bool(true),
            ]),
            broker: service
        )
        #expect(remember.isError != true)

        let search = await WaxMCPTools.handleCall(
            params: .init(name: "search", arguments: [
                "query": .string("concise summaries"),
                "mode": .string("text"),
            ]),
            broker: service
        )
        #expect(search.isError != true)
        let searchJSON = try parseJSONResource(in: search, uriSuffix: "search-summary")
        let first = ((searchJSON["results"] as? [[String: Any]]) ?? []).first
        let explanations = first?["explanations"] as? [String] ?? []
        let metadata = first?["metadata"] as? [String: Any] ?? [:]
        #expect(metadata["wax.memory_type"] as? String == "user_preference")
        #expect(explanations.contains("keyword match"))
        #expect(explanations.contains("user preference"))

        let recall = await WaxMCPTools.handleCall(
            params: .init(name: "recall", arguments: [
                "query": .string("release notes preference"),
                "limit": .int(3),
                "scope": .string("global"),
                "verbosity": .string("verbose"),
            ]),
            broker: service
        )
        #expect(recall.isError != true)
        guard case .object(let recallJSON) = try #require(recall.structuredContent) else {
            Issue.record("Expected verbose recall structured content")
            return
        }
        guard case .array(let results)? = recallJSON["results"] else {
            Issue.record("Expected verbose recall results array")
            return
        }
        let recallFirst = results.compactMap { value -> [String: Value]? in
            if case .object(let object) = value { return object }
            return nil
        }.first
        let recallExplanations: [String] = {
            guard case .array(let values)? = recallFirst?["explanations"] else { return [] }
            return values.compactMap { value in
                if case .string(let text) = value { return text }
                return nil
            }
        }()
        #expect(recallExplanations.contains("user preference"))
    }
}

@Test
func brokerRememberPreservesContentWhitespace() async throws {
    try await withAgentBrokerService { service, _ in
        let content = "  WHITESPACE_KEEP_TOKEN\n"
        let append = await service.handle(.init(
            command: "memory_append",
            arguments: ["content": .string(content)]
        ))
        #expect(append.ok == true)

        let search = await service.handle(.init(
            command: "memory_search",
            arguments: [
                "query": .string("WHITESPACE_KEEP_TOKEN"),
                "mode": .string("text"),
                "topK": .int(1),
            ]
        ))
        #expect(search.ok == true)
        let searchPayload = try #require(search.payload?.objectValue)
        let results = try #require(searchPayload["results"]?.arrayValue)
        let first = try #require(results.first?.objectValue)
        let memoryID = try #require(first["memory_id"]?.stringValue)

        let get = await service.handle(.init(
            command: "memory_get",
            arguments: ["memory_id": .string(memoryID)]
        ))
        #expect(get.ok == true)
        let getPayload = try #require(get.payload?.objectValue)
        #expect(getPayload["text"]?.stringValue == content)

        let handoffContent = "  HANDOFF_KEEP_TOKEN\n"
        let handoff = await service.handle(.init(
            command: "handoff",
            arguments: [
                "content": .string(handoffContent),
                "project": .string("whitespace-project"),
            ]
        ))
        #expect(handoff.ok == true)

        let latest = await service.handle(.init(
            command: "handoff_latest",
            arguments: ["project": .string("whitespace-project")]
        ))
        #expect(latest.ok == true)
        let latestPayload = try #require(latest.payload?.objectValue)
        #expect(latestPayload["content"]?.stringValue == handoffContent)
    }
}

@Test
func brokerImplicitMemoryPromotePreservesResolvedSessionProvenance() async throws {
    try await withAgentBrokerService { service, sessionRootURL in
        let started = await service.handle(.init(command: "session_start"))
        let startedPayload = try #require(started.payload?.objectValue)
        let sessionIDString = try #require(startedPayload["session_id"]?.stringValue)
        let sessionID = try #require(UUID(uuidString: sessionIDString))

        let append = await service.handle(.init(
            command: "memory_append",
            arguments: [
                "content": .string("Decision: implicit promotion must preserve session provenance."),
                "session_id": .string(sessionIDString),
            ]
        ))
        #expect(append.ok == true)

        let promote = await service.handle(.init(
            command: "memory_promote",
            arguments: ["approve": .bool(true)]
        ))
        #expect(promote.ok == true)
        let promotePayload = try #require(promote.payload?.objectValue)
        #expect(promotePayload["written"]?.boolValue == true)
        let metadata = try #require(promotePayload["metadata"]?.objectValue)
        #expect(metadata[MemoryMetadataKeys.promotedFromSession]?.stringValue == sessionIDString)
        #expect(metadata["session_id"] == nil)

        let manifest = try BrokerSessionPersistence.loadManifest(rootURL: sessionRootURL, sessionID: sessionID)
        let events = try BrokerSessionPersistence.loadEvents(from: URL(fileURLWithPath: manifest.eventLogPath))
        #expect(events.contains { $0.kind == .promotionWritten })
    }
}

@Test
func brokerMemoryPromoteRejectsStaleSessionBeforeDurableWrite() async throws {
    try await withAgentBrokerService { service, _ in
        let started = await service.handle(.init(command: "session_start"))
        let startedPayload = try #require(started.payload?.objectValue)
        let sessionIDString = try #require(startedPayload["session_id"]?.stringValue)

        let ended = await service.handle(.init(
            command: "session_end",
            arguments: ["session_id": .string(sessionIDString)]
        ))
        #expect(ended.ok == true)
        let beforeStats = await service.handle(.init(command: "stats"))
        let beforeFrameCount = try #require(beforeStats.payload?.objectValue?["frameCount"]?.intValue)
        let token = "F179_PROMOTION_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        let content = "Decision: Adopt \(token) as the durable release policy."
        let proposal = await service.handle(.init(
            command: "memory_promote",
            arguments: [
                "content": .string(content),
                "memory_type": .string("decision"),
            ]
        ))
        #expect(proposal.ok == true)
        let proposalPayload = try #require(proposal.payload?.objectValue)
        let proposalObject = try #require(proposalPayload["proposal"]?.objectValue)
        #expect(proposalObject["should_write"]?.boolValue == true)

        let promote = await service.handle(.init(
            command: "memory_promote",
            arguments: [
                "session_id": .string(sessionIDString),
                "content": .string(content),
                "memory_type": .string("decision"),
                "approve": .bool(true),
            ]
        ))
        #expect(promote.ok == false)
        let afterStats = await service.handle(.init(command: "stats"))
        let afterFrameCount = try #require(afterStats.payload?.objectValue?["frameCount"]?.intValue)
        #expect(afterFrameCount == beforeFrameCount)

        let search = await service.handle(.init(
            command: "memory_search",
            arguments: [
                "query": .string(token),
                "mode": .string("text"),
                "include_working": .bool(false),
                "include_episodic": .bool(false),
                "include_durable": .bool(true),
                "topK": .int(5),
            ]
        ))
        #expect(search.ok == true)
        let searchPayload = try #require(search.payload?.objectValue)
        let results = try #require(searchPayload["results"]?.arrayValue)
        #expect(results.isEmpty)
    }
}

@Test
func knowledgeCaptureAndMemoryHealthWork() async throws {
    try await withAgentBrokerService { service, _ in
        let capture = await WaxMCPTools.handleCall(
            params: .init(name: "knowledge_capture", arguments: [
                "content": .string("Wax uses a broker-owned long-term store."),
                "subject": .string("project:wax"),
                "kind": .string("project"),
                "predicate": .string("architecture"),
                "object": .string("broker-owned"),
            ]),
            broker: service
        )
        #expect(capture.isError != true)
        let captureJSON = try parseJSONText(in: capture)
        #expect(captureJSON["durability"] as? String == "durable")

        let duplicateA = await WaxMCPTools.handleCall(
            params: .init(name: "remember", arguments: [
                "content": .string("Lesson: keep broker-owned long-term store access single-owner."),
                "memory_type": .string("lesson"),
            ]),
            broker: service
        )
        #expect(duplicateA.isError != true)

        let duplicateB = await WaxMCPTools.handleCall(
            params: .init(name: "remember", arguments: [
                "content": .string("Lesson: keep broker-owned long-term store access single owner."),
                "memory_type": .string("lesson"),
            ]),
            broker: service
        )
        #expect(duplicateB.isError != true)

        let conflictingFact = await WaxMCPTools.handleCall(
            params: .init(name: "fact_assert", arguments: [
                "subject": .string("project:wax"),
                "predicate": .string("architecture"),
                "object": .string("direct-store"),
            ]),
            broker: service
        )
        #expect(conflictingFact.isError != true)

        let health = await WaxMCPTools.handleCall(
            params: .init(name: "memory_health", arguments: [:]),
            broker: service
        )
        #expect(health.isError != true)
        let healthJSON = try parseJSONResource(in: health, uriSuffix: "memory-health-summary")
        let duplicates = healthJSON["duplicate_pairs"] as? [[String: Any]] ?? []
        let contradictions = healthJSON["contradictions"] as? [String] ?? []
        #expect(!duplicates.isEmpty)
        #expect(!contradictions.isEmpty)
    }
}

@Test
func rememberReceiptIdentifiesStoredMemoryAndDeduplication() async throws {
    try await withAgentBrokerService { service, _ in
        let content = "RECEIPT_MARKER-\(UUID().uuidString)"
        let compactFirst = await WaxMCPTools.handleCall(
            params: .init(
                name: "remember",
                arguments: [
                    "content": .string(content),
                    "project": .string("Wax"),
                    "memory_type": .string("decision"),
                    "durability": .string("durable"),
                ]
            ),
            broker: service
        )
        let compactJSON = try parseJSONText(in: compactFirst)
        #expect((compactJSON["frame_id"] as? Int ?? -1) >= 0)
        #expect((compactJSON["memory_id"] as? String)?.hasPrefix("durable:") == true)
        #expect(compactJSON["scope"] as? String == "durable")
        #expect(compactJSON["echo"] as? String == content)
        #expect(compactJSON["echo_truncated"] as? Bool == false)
        #expect((compactJSON["content_sha8"] as? String)?.count == 8)
        #expect(compactJSON["content_bytes"] as? Int == content.utf8.count)
        #expect(compactJSON["committed"] as? Bool == true)
        #expect(compactJSON["project"] as? String == "Wax")
        #expect(compactJSON["memory_type"] == nil)
        #expect(compactJSON["deduplicated"] == nil)
        #expect(compactJSON["stored"] == nil)

        let first = await WaxMCPTools.handleCall(
            params: .init(
                name: "remember",
                arguments: [
                    "content": .string(content),
                    "project": .string("Wax"),
                    "memory_type": .string("decision"),
                    "durability": .string("durable"),
                    "verbosity": .string("verbose"),
                ]
            ),
            broker: service
        )
        let firstJSON = try parseJSONText(in: first)
        #expect((firstJSON["frame_id"] as? Int ?? -1) >= 0)
        #expect((firstJSON["memory_id"] as? String)?.hasPrefix("durable:") == true)
        #expect(firstJSON["scope"] as? String == "durable")
        #expect(firstJSON["memory_type"] as? String == "decision")
        #expect(firstJSON["durability"] as? String == "durable")
        #expect(firstJSON["searchable"] as? Bool == true)
        #expect(firstJSON["echo"] as? String == content)
        #expect(firstJSON["stored"] as? String == content)
        #expect(firstJSON["committed"] as? Bool == true)

        let repeated = await WaxMCPTools.handleCall(
            params: .init(
                name: "remember",
                arguments: [
                    "content": .string(content),
                    "project": .string("Wax"),
                    "memory_type": .string("decision"),
                    "durability": .string("durable"),
                    "verbosity": .string("verbose"),
                ]
            ),
            broker: service
        )
        let repeatedJSON = try parseJSONText(in: repeated)
        #expect(repeatedJSON["memory_id"] as? String == firstJSON["memory_id"] as? String)
        #expect(repeatedJSON["deduplicated"] as? Bool == true)
        #expect(repeatedJSON["framesAdded"] as? Int == 0)
    }
}
#endif
