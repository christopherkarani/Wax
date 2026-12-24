#if MCPServer
import Foundation
import Testing
@testable import Wax
@testable import WaxBroker
import WaxCore
@testable import wax_mcp

@Test
func verboseRecallStructuredContentIncludesRawMetadata() async throws {
    try await withAgentBrokerService { service, _ in
        _ = await WaxMCPTools.handleCall(
            params: .init(
                name: "remember",
                arguments: [
                    "content": "Structured recall payload marker",
                    "metadata": ["source": "recall-json"],
                ]
            ),
            broker: service
        )
        let recall = await WaxMCPTools.handleCall(
            params: .init(
                name: "recall",
                arguments: [
                    "query": "payload marker",
                    "limit": 3,
                    "scope": "global",
                    "verbosity": "verbose",
                ]
            ),
            broker: service
        )

        #expect(recall.isError != true)
        guard case .object(let payload) = try #require(recall.structuredContent),
              case .array(let results)? = payload["results"],
              case .object(let first)? = results.first,
              case .string(let text)? = first["text"],
              case .object(let metadata)? = first["metadata"],
              case .string(let source)? = metadata["source"]
        else {
            Issue.record("Expected verbose recall structured content with raw metadata")
            return
        }
        #expect(text.contains("Structured recall payload marker"))
        #expect(source == "recall-json")
    }
}

@Test
func mcpSuccessResultsUseOneDefaultRepresentation() async throws {
    try await withAgentBrokerService { service, _ in
        #expect((await service.handle(.init(
            command: "remember",
            arguments: ["content": .string("DEFAULT_COMPACT_RECALL_MARKER")]
        ))).ok == true)
        for result in [
            await WaxMCPTools.handleCall(
                params: .init(name: "stats", arguments: [:]),
                broker: service
            ),
            await WaxMCPTools.handleCall(
                params: .init(name: "handoff_latest", arguments: [:]),
                broker: service
            ),
            await WaxMCPTools.handleCall(
                params: .init(
                    name: "recall",
                    arguments: [
                        "query": .string("DEFAULT_COMPACT_RECALL_MARKER"),
                        "scope": .string("global"),
                    ]
                ),
                broker: service
            ),
        ] {
            #expect(result.isError != true)
            #expect(result.content.count == 1)
            #expect(result.structuredContent == nil)
            _ = try parseJSONText(in: result)
        }
    }
}

@Test
func compactLifecycleResponsesOmitHostPaths() async throws {
    try await withAgentBrokerService { service, _ in
        for result in [
            await WaxMCPTools.handleCall(
                params: .init(name: "stats", arguments: [:]),
                broker: service
            ),
            await WaxMCPTools.handleCall(
                params: .init(name: "session_start", arguments: [:]),
                broker: service
            ),
        ] {
            let payload = try parseJSONText(in: result)
            #expect(!containsKeyRecursively("storePath", in: payload))
            #expect(!containsKeyRecursively("store_path", in: payload))
            #expect(!containsKeyRecursively("event_log_path", in: payload))
            #expect(!containsKeyRecursively("root_path", in: payload))
            #expect(!containsKeyRecursively("corpus_store_path", in: payload))
            #expect(!containsKeyRecursively("source_store_path", in: payload))
        }

        let corpus = await WaxMCPTools.handleCall(
            params: .init(
                name: "corpus_search",
                arguments: [
                    "query": .string("host-path-omission"),
                    "mode": .string("text"),
                    "topK": .int(1),
                ]
            ),
            broker: service
        )
        #expect(corpus.isError != true)
        let corpusPayload = try parseJSONText(in: corpus)
        #expect(!containsKeyRecursively("root_path", in: corpusPayload))
        #expect(!containsKeyRecursively("corpus_store_path", in: corpusPayload))
        #expect(!containsKeyRecursively("source_store_path", in: corpusPayload))
    }
}

@Test
func verboseResultsUseStructuredContentWithoutResourceEcho() async throws {
    try await withAgentBrokerService { service, _ in
        #expect((await service.handle(.init(
            command: "remember",
            arguments: ["content": .string("VERBOSE_SEARCH_MARKER")]
        ))).ok == true)
        let verboseStats = await WaxMCPTools.handleCall(
            params: .init(
                name: "stats",
                arguments: ["verbosity": .string("verbose")]
            ),
            broker: service
        )
        for result in [
            verboseStats,
            await WaxMCPTools.handleCall(
                params: .init(
                    name: "search",
                    arguments: [
                        "query": .string("VERBOSE_SEARCH_MARKER"),
                        "mode": .string("text"),
                        "verbosity": .string("verbose"),
                    ]
                ),
                broker: service
            ),
        ] {
            #expect(result.isError != true)
            #expect(result.content.count == 1)
            #expect(result.structuredContent != nil)
            #expect(result.content.allSatisfy { content in
                if case .resource = content { return false }
                return true
            })
        }
        guard case .object(let statsPayload) = try #require(verboseStats.structuredContent) else {
            Issue.record("Expected verbose stats structured content")
            return
        }
        let expectedStorePath = await service.longTermStoreURL.path
        #expect(statsPayload["storePath"] == .string(expectedStorePath))
    }
}

@Test
func verboseStatsAndSessionOpenKeepJSONInTextContent() async throws {
    try await withAgentBrokerService { service, _ in
        let stats = await WaxMCPTools.handleCall(
            params: .init(
                name: "stats",
                arguments: ["verbosity": .string("verbose")]
            ),
            broker: service
        )
        #expect(stats.isError != true)
        #expect(firstText(in: stats) != "Wax stats completed.")
        let statsJSON = try parseJSONText(in: stats)
        let expectedStorePath = await service.longTermStoreURL.path
        let expectedSessionRoot = await service.sessionRootURL.path
        #expect(statsJSON["embedder"] != nil)
        #expect(statsJSON["queryEmbeddingAvailable"] != nil)
        #expect(statsJSON["storePath"] as? String == expectedStorePath)
        #expect(statsJSON["store_path"] == nil)
        #expect(statsJSON["event_log_path"] == nil)
        #expect((statsJSON["sessions"] as? [String: Any])?["root_path"] as? String == expectedSessionRoot)
        #expect(!containsKeyRecursively("corpus_store_path", in: statsJSON))
        #expect(!containsKeyRecursively("source_store_path", in: statsJSON))
        #expect(stats.structuredContent != nil)
        if case .object(let structured)? = stats.structuredContent {
            #expect(structured["storePath"] == .string(expectedStorePath))
        }

        let opened = await WaxMCPTools.handleCall(
            params: .init(
                name: "session_open",
                arguments: [
                    "agent_id": .string("verbose-dx"),
                    "run_id": .string(UUID().uuidString),
                    "verbosity": .string("verbose"),
                ]
            ),
            broker: service
        )
        #expect(opened.isError != true)
        #expect(firstText(in: opened) != "Wax session_open completed.")
        let openJSON = try parseJSONText(in: opened)
        #expect((openJSON["session_id"] as? String)?.isEmpty == false)
        #expect(openJSON["store_path"] == nil)
        #expect(openJSON["event_log_path"] == nil)
        #expect(!containsKeyRecursively("root_path", in: openJSON))
        #expect(!containsKeyRecursively("corpus_store_path", in: openJSON))
        #expect(!containsKeyRecursively("source_store_path", in: openJSON))
        #expect(opened.structuredContent != nil)
    }
}

@Test
func verboseRecallPreservesUserDisplayTextMetadataWhileCompactStaysSlim() async throws {
    try await withAgentBrokerService { service, _ in
        let marker = "USER_DISPLAY_TEXT_MARKER_\(UUID().uuidString)"
        #expect((await service.handle(.init(
            command: "remember",
            arguments: [
                "content": .string(marker),
                "metadata": .object(["display_text": .string("user-authored value")]),
            ]
        ))).ok == true)

        let result = await WaxMCPTools.handleCall(
            params: .init(
                name: "recall",
                arguments: [
                    "query": .string(marker),
                    "scope": .string("global"),
                    "verbosity": .string("verbose"),
                ]
            ),
            broker: service
        )
        guard case .object(let payload) = try #require(result.structuredContent),
              case .array(let results)? = payload["results"],
              case .object(let first)? = results.first,
              case .object(let metadata)? = first["metadata"],
              case .string(let displayText)? = metadata["display_text"]
        else {
            Issue.record("Expected verbose recall to preserve user metadata")
            return
        }
        #expect(displayText == "user-authored value")

        let compact = await WaxMCPTools.handleCall(
            params: .init(
                name: "recall",
                arguments: [
                    "query": .string(marker),
                    "scope": .string("global"),
                ]
            ),
            broker: service
        )
        #expect(compact.isError != true)
        #expect(compact.content.count == 1)
        #expect(compact.structuredContent == nil)
        let compactPayload = try parseJSONText(in: compact)
        let compactResults = try #require(compactPayload["results"] as? [[String: Any]])
        let compactHit = try #require(compactResults.first)
        #expect(compactHit["metadata"] == nil)
        #expect(compactHit["explanations"] == nil)
        #expect(containsKeyRecursively("display_text", in: compactPayload) == false)
    }
}

@Test
func compactRecallKeepsIdTextScopeTypeAgeAndProvenance() async throws {
    try await withAgentBrokerService { service, _ in
        let project = "u3-compact-\(UUID().uuidString.prefix(8))"
        let token = "WAXU3COMPACT-\(UUID().uuidString.prefix(8))"
        #expect((await service.handle(.init(
            command: "remember",
            arguments: [
                "content": .string("Decision: keep \(token) readable in compact MCP recall."),
                "memory_type": .string("decision"),
                "project": .string(project),
                "repo": .string(project),
            ]
        ))).ok == true)

        let result = await WaxMCPTools.handleCall(
            params: .init(
                name: "recall",
                arguments: [
                    "query": .string(token),
                    "project": .string(project),
                    "repo": .string(project),
                    "mode": .string("text"),
                    "limit": .int(5),
                ]
            ),
            broker: service
        )
        #expect(result.isError != true)
        #expect(result.content.count == 1)
        #expect(result.structuredContent == nil)
        let payload = try parseJSONText(in: result)
        #expect(payload["scope"] as? String == "project")
        #expect(payload["project_miss"] as? Bool == false)
        let results = try #require(payload["results"] as? [[String: Any]])
        let hit = try #require(results.first { row in
            (row["text"] as? String)?.contains(token) == true
        })
        #expect((hit["id"] as? String)?.hasPrefix("durable:") == true)
        #expect((hit["text"] as? String)?.contains(token) == true)
        #expect(hit["memory_type"] as? String == "decision")
        #expect(jsonInt64(hit["age_days"]) == 0)
        #expect((jsonInt64(hit["created_at_ms"]) ?? 0) > 0)
        #expect(hit["explanations"] == nil)
        #expect(hit["metadata"] == nil)
        #expect(containsKeyRecursively("display_text", in: payload) == false)
        #expect(containsKeyRecursively("store_path", in: payload) == false)
        #expect(containsKeyRecursively("event_log_path", in: payload) == false)
    }
}

@Test
func verboseRecallKeepsExplanationsWithoutDuplicatePayloads() async throws {
    try await withAgentBrokerService { service, _ in
        let project = "u3-verbose-\(UUID().uuidString.prefix(8))"
        let token = "WAXU3VERBOSE-\(UUID().uuidString.prefix(8))"
        #expect((await service.handle(.init(
            command: "remember",
            arguments: [
                "content": .string("Decision: \(token) keeps explanations when verbose."),
                "memory_type": .string("decision"),
                "project": .string(project),
                "repo": .string(project),
            ]
        ))).ok == true)

        let result = await WaxMCPTools.handleCall(
            params: .init(
                name: "recall",
                arguments: [
                    "query": .string(token),
                    "project": .string(project),
                    "mode": .string("text"),
                    "limit": .int(5),
                    "verbosity": .string("verbose"),
                ]
            ),
            broker: service
        )
        #expect(result.isError != true)
        #expect(result.content.count == 1)
        #expect(result.structuredContent != nil)
        #expect(result.content.allSatisfy { content in
            if case .resource = content { return false }
            return true
        })
        let narrative = firstText(in: result)
        let textJSON = try #require(decodeJSONObject(narrative))
        #expect(textJSON["results"] != nil)
        guard case .object(let payload) = try #require(result.structuredContent),
              case .array(let results)? = payload["results"],
              case .object(let hit)? = results.first(where: { value in
                  if case .object(let object) = value,
                     case .string(let text)? = object["text"] {
                      return text.contains(token)
                  }
                  return false
              }),
              case .array(let explanations)? = hit["explanations"]
        else {
            Issue.record("Expected verbose recall structured content with explanations")
            return
        }
        #expect(explanations.isEmpty == false)
        #expect(hit["id"] != nil)
        #expect(hit["text"] != nil)
        #expect(hit["memory_type"] != nil)
    }
}

@Test
func compactRecallProjectMissOffersContentFreeExplicitGlobalRetry() async throws {
    try await withAgentBrokerService { service, _ in
        let token = "WAXU3MISS-\(UUID().uuidString.prefix(8))"
        let foreign = "Foreign-\(UUID().uuidString.prefix(8))"
        let empty = "Empty-\(UUID().uuidString.prefix(8))"
        #expect((await service.handle(.init(
            command: "remember",
            arguments: [
                "content": .string("Foreign private text \(token) must not leak in a scoped miss."),
                "memory_type": .string("fact"),
                "project": .string(foreign),
                "repo": .string(foreign),
            ]
        ))).ok == true)

        let miss = await WaxMCPTools.handleCall(
            params: .init(
                name: "recall",
                arguments: [
                    "query": .string(token),
                    "project": .string(empty),
                    "scope": .string("project"),
                    "mode": .string("text"),
                    "limit": .int(5),
                ]
            ),
            broker: service
        )
        #expect(miss.isError != true)
        let payload = try parseJSONText(in: miss)
        #expect(payload["scope"] as? String == "project")
        #expect(payload["project_miss"] as? Bool == true)
        #expect(payload["next_action"] as? String == RecallPresent.projectMissNextAction)
        #expect(payload["cross_project_matches_available"] == nil)
        #expect(payload["cross_project_match_count"] == nil)
        #expect(payload["scope_dropped"] == nil)
        let results = payload["results"] as? [[String: Any]] ?? []
        #expect(results.isEmpty)
        #expect(results.contains { row in
            (row["text"] as? String)?.contains(token) == true
                || (row["preview"] as? String)?.contains(token) == true
        } == false)
        #expect((payload["scope_miss_message"] as? String)?.contains(token) != true)
        #expect(containsKeyRecursively("preview", in: payload) == false)

        let global = await WaxMCPTools.handleCall(
            params: .init(
                name: "recall",
                arguments: [
                    "query": .string(token),
                    "scope": .string("global"),
                    "mode": .string("text"),
                    "limit": .int(5),
                ]
            ),
            broker: service
        )
        #expect(global.isError != true)
        let globalPayload = try parseJSONText(in: global)
        #expect(globalPayload["scope"] as? String == "global")
        let globalResults = try #require(globalPayload["results"] as? [[String: Any]])
        #expect(globalResults.contains { row in
            (row["text"] as? String)?.contains(token) == true
        })
    }
}

private func jsonInt64(_ value: Any?) -> Int64? {
    switch value {
    case let number as Int64:
        return number
    case let number as Int:
        return Int64(number)
    case let number as NSNumber:
        return number.int64Value
    default:
        return nil
    }
}
#endif
