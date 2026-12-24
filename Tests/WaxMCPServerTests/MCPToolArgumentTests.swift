#if MCPServer
import Foundation
import MCP
import Testing
@testable import Wax
@testable import WaxBroker
import WaxCore
@testable import wax_mcp

@Test
func toolsRejectUnknownTopLevelArguments() async throws {
    try await withAgentBrokerService { service, _ in
        let result = await WaxMCPTools.handleCall(
            params: .init(
                name: "recall",
                arguments: [
                    "query": .string("actors"),
                    "limit": .int(3),
                    "unexpected": .string("boom"),
                ]
            ),
            broker: service
        )
        #expect(result.isError == true)
        #expect(firstText(in: result).contains("unsupported argument"))
    }
}

@Test
func toolsMigrateLegacyFlatFilterKeysIntoFilters() async throws {
    try await withAgentBrokerService { service, _ in
        let result = await WaxMCPTools.handleCall(
            params: .init(
                name: "recall",
                arguments: [
                    "query": .string("legacy filters"),
                    "limit": .int(3),
                    "include_deleted": .bool(true),
                    "labels": .array([.string("a")]),
                ]
            ),
            broker: service
        )
        #expect(result.isError == false)
    }
}

@Test
func toolsLegacyFilterHintNamesFiltersPath() async throws {
    try await withAgentBrokerService { service, _ in
        // `unexpected` is not a legacy filter key, so the hint must not fire;
        // legacy keys are migrated before validation instead.
        let result = await WaxMCPTools.handleCall(
            params: .init(
                name: "recall",
                arguments: [
                    "query": .string("actors"),
                    "time_after_ms": .int(123),
                ]
            ),
            broker: service
        )
        #expect(result.isError == false)
    }
}

@Test
func toolsPreserveFiltersTypeErrorWhenLegacyKeysPresent() async throws {
    try await withAgentBrokerService { service, _ in
        let result = await WaxMCPTools.handleCall(
            params: .init(
                name: "recall",
                arguments: [
                    "query": .string("actors"),
                    "filters": .string("oops"),
                    "time_after_ms": .int(123),
                ]
            ),
            broker: service
        )
        #expect(result.isError == true)
        #expect(firstText(in: result).contains("filters"))
    }
}

@Test
func toolsIgnoreNullLegacyFilterKeys() async throws {
    try await withAgentBrokerService { service, _ in
        let result = await WaxMCPTools.handleCall(
            params: .init(
                name: "recall",
                arguments: [
                    "query": .string("actors"),
                    "labels": .null,
                    "include_deleted": .null,
                ]
            ),
            broker: service
        )
        #expect(result.isError == false)
    }
}

@Test
func toolsExplicitFiltersWinOverLegacyTopLevel() async throws {
    try await withAgentBrokerService { service, _ in
        let result = await WaxMCPTools.handleCall(
            params: .init(
                name: "recall",
                arguments: [
                    "query": .string("actors"),
                    "filters": .object(["labels": .array([.string("b")])]),
                    "labels": .array([.string("a")]),
                ]
            ),
            broker: service
        )
        #expect(result.isError == false)
    }
}

@Test
func brokerRejectsUnknownTopLevelArguments() async throws {
    try await withAgentBrokerService { service, _ in
        let response = await service.handle(
            AgentBrokerRequest(
                command: "recall",
                arguments: [
                    "query": .string("actors"),
                    "limit": .int(3),
                    "unexpected": .string("boom"),
                ]
            )
        )

        #expect(response.ok == false)
        #expect(response.error?.contains("unsupported argument") == true)
        #expect(response.error?.contains("unexpected") == true)
    }
}

@Test
func compatibilityPathRejectsRenamedToolAliases() async throws {
    try await withAgentBrokerService { service, _ in
        let result = await WaxMCPTools.handleCall(
            params: .init(
                name: "wax_remember",
                arguments: ["content": .string("legacy alias should not execute")]
            ),
            broker: service
        )

        #expect(result.isError == true)
        #expect(firstText(in: result).contains("has been renamed to 'remember'"))
        let payload = try parseJSONResource(in: result, uriSuffix: "tool_renamed")
        #expect(payload["code"] as? String == "tool_renamed")
    }
}

@Test
func promotionMaxCandidatesAreBounded() async throws {
    #expect(
        BrokerPromotionSettings.fromEnvironment(
            ["WAX_OPENCLAW_PROMOTION_MAX_CANDIDATES": "1000000"]
        ).maxCandidates == 12
    )
    #expect(schemaMaximum(ToolSchemas.waxSessionSynthesize, property: "max_candidates") == 12)
    #expect(schemaMaximum(ToolSchemas.waxMemoryPromote, property: "max_candidates") == 12)

    try await withAgentBrokerService { service, _ in
        let started = await service.handle(.init(command: "session_start"))
        let startedPayload = try #require(started.payload?.objectValue)
        let sessionIDString = try #require(startedPayload["session_id"]?.stringValue)

        for index in 0..<20 {
            let append = await service.handle(.init(
                command: "memory_append",
                arguments: [
                    "content": .string("Decision: bounded promotion candidate \(index) should stay within the server maximum."),
                    "session_id": .string(sessionIDString),
                ]
            ))
            #expect(append.ok == true)
        }

        let synthesize = await service.handle(
            AgentBrokerRequest(
                command: "session_synthesize",
                arguments: [
                    "session_id": .string(sessionIDString),
                    "max_candidates": .int(1_000_000),
                ]
            )
        )
        #expect(synthesize.ok == true)
        let payload = try #require(synthesize.payload?.objectValue)
        let candidates = try #require(payload["durable_candidates"]?.arrayValue)
        #expect(candidates.count <= 12)
    }
}

@Test
func corpusSearchRejectsUnknownTopLevelArguments() async throws {
    try await withAgentBrokerService { service, _ in
        let result = await WaxMCPTools.handleCall(
            params: .init(
                name: "corpus_search",
                arguments: [
                    "query": .string("actors"),
                    "sessionsDir": .string("/tmp/typo"),
                ]
            ),
            broker: service
        )
        #expect(result.isError == true)
        #expect(firstText(in: result).contains("unsupported argument"))
    }
}

@Test
func rememberRejectsLegacyCommitArgument() async throws {
    try await withAgentBrokerService { service, _ in
        let rememberResult = await WaxMCPTools.handleCall(
            params: .init(
                name: "remember",
                arguments: [
                    "content": .string("legacy commit should fail"),
                    "commit": .bool(false),
                ]
            ),
            broker: service
        )
        #expect(rememberResult.isError == true)
        #expect(firstText(in: rememberResult).contains("unsupported argument"))
    }
}

@Test
func handoffRejectsLegacyCommitArgument() async throws {
    try await withAgentBrokerService { service, _ in
        let handoffResult = await WaxMCPTools.handleCall(
            params: .init(
                name: "handoff",
                arguments: [
                    "content": .string("legacy handoff commit should fail"),
                    "commit": false,
                ]
            ),
            broker: service
        )
        #expect(handoffResult.isError == true)
        #expect(firstText(in: handoffResult).contains("unsupported argument"))
    }
}

@Test
func recallValidatesModeAndSearchControls() async throws {
    try await withAgentBrokerService { service, _ in
        let invalidMode = await WaxMCPTools.handleCall(
            params: .init(
                name: "recall",
                arguments: ["query": "mode-validation", "mode": "invalid-mode"]
            ),
            broker: service
        )
        #expect(invalidMode.isError == true)
        #expect(firstText(in: invalidMode).contains("mode"))

        let invalidTopK = await WaxMCPTools.handleCall(
            params: .init(
                name: "recall",
                arguments: ["query": "topk-validation", "search_top_k": 0]
            ),
            broker: service
        )
        #expect(invalidTopK.isError == true)
        #expect(firstText(in: invalidTopK).contains("search_top_k"))
    }
}

@Test
func searchRejectsUnknownFilterKeys() async throws {
    try await withAgentBrokerService { service, _ in
        let result = await WaxMCPTools.handleCall(
            params: .init(
                name: "search",
                arguments: [
                    "query": "unknown filter key",
                    "filters": .object(["unsupported": .bool(true)]),
                ]
            ),
            broker: service
        )

        #expect(result.isError == true)
        #expect(firstText(in: result).contains("filters.unsupported"))
    }
}

@Test
func searchRejectsNonArrayLabelsFilter() async throws {
    try await withAgentBrokerService { service, _ in
        let result = await WaxMCPTools.handleCall(
            params: .init(
                name: "search",
                arguments: [
                    "query": "bad labels filter",
                    "filters": .object(["labels": .string("not-an-array")]),
                ]
            ),
            broker: service
        )

        #expect(result.isError == true)
        #expect(firstText(in: result).contains("filters.labels must be an array of strings"))
    }
}

@Test
func searchRejectsNonIntegerTimeFilters() async throws {
    try await withAgentBrokerService { service, _ in
        let result = await WaxMCPTools.handleCall(
            params: .init(
                name: "search",
                arguments: [
                    "query": "bad time filter",
                    "filters": .object(["time_after_ms": .string("not-an-int")]),
                ]
            ),
            broker: service
        )

        #expect(result.isError == true)
        #expect(firstText(in: result).contains("filters.time_after_ms must be an integer"))
    }
}

@Test
func searchRejectsInvalidLifecycleAndFrameIDFilters() async throws {
    try await withAgentBrokerService { service, _ in
        let invalidDeleted = await WaxMCPTools.handleCall(
            params: .init(
                name: "search",
                arguments: [
                    "query": "bad lifecycle filter",
                    "filters": .object(["include_deleted": .string("yes")]),
                ]
            ),
            broker: service
        )
        #expect(invalidDeleted.isError == true)
        #expect(firstText(in: invalidDeleted).contains("filters.include_deleted must be a boolean"))

        let invalidFrameIDs = await WaxMCPTools.handleCall(
            params: .init(
                name: "search",
                arguments: [
                    "query": "bad frame id filter",
                    "filters": .object(["frame_ids": .array([.int(-1)])]),
                ]
            ),
            broker: service
        )
        #expect(invalidFrameIDs.isError == true)
        #expect(firstText(in: invalidFrameIDs).contains("filters.frame_ids must contain only non-negative integers"))
    }
}

@Test
func toolsReturnValidationErrorForMissingArguments() async throws {
    try await withAgentBrokerService { service, _ in
        let result = await WaxMCPTools.handleCall(
            params: .init(name: "remember", arguments: [:]),
            broker: service
        )
        #expect(result.isError == true)
        #expect(firstText(in: result).contains("Missing required argument"))
    }
}

@Test
func toolsRejectNonIntegralAndOutOfRangeNumericArguments() async throws {
    try await withAgentBrokerService { service, _ in
        let fractional = await WaxMCPTools.handleCall(
            params: .init(
                name: "search",
                arguments: ["query": "actors", "topK": 1.9]
            ),
            broker: service
        )
        #expect(fractional.isError == true)
        #expect(firstText(in: fractional).contains("topK must be an integer"))

        let outOfRange = await WaxMCPTools.handleCall(
            params: .init(
                name: "search",
                arguments: ["query": "actors", "topK": 1e100]
            ),
            broker: service
        )
        #expect(outOfRange.isError == true)
        #expect(firstText(in: outOfRange).contains("topK is out of range"))
    }
}

@Test
func toolsRejectRecallLimitOutOfRange() async throws {
    try await withAgentBrokerService { service, _ in
        let zero = await WaxMCPTools.handleCall(
            params: .init(
                name: "recall",
                arguments: ["query": "actors", "limit": 0]
            ),
            broker: service,
            structuredMemoryEnabled: true
        )
        #expect(zero.isError == true)
        #expect(firstText(in: zero).contains("limit must be between 1 and"))

        let tooHigh = await WaxMCPTools.handleCall(
            params: .init(
                name: "recall",
                arguments: ["query": "actors", "limit": 101]
            ),
            broker: service,
            structuredMemoryEnabled: true
        )
        #expect(tooHigh.isError == true)
        #expect(firstText(in: tooHigh).contains("limit must be between 1 and"))
    }
}

@Test
func toolsBlockStructuredMemoryOnlyToolsWhenDisabled() async throws {
    try await withAgentBrokerService { service, _ in
        let result = await WaxMCPTools.handleCall(
            params: .init(
                name: "facts_query",
                arguments: ["subject": "agent:codex", "limit": 10]
            ),
            broker: service,
            structuredMemoryEnabled: false
        )
        #expect(result.isError == true)
        #expect(firstText(in: result).contains("structured memory"))

        let knowledgeCapture = await WaxMCPTools.handleCall(
            params: .init(
                name: "knowledge_capture",
                arguments: [
                    "content": "Codex prefers focused regressions.",
                    "subject": "agent:codex",
                    "kind": "agent",
                    "predicate": "prefers",
                    "object": "focused regressions",
                ]
            ),
            broker: service,
            structuredMemoryEnabled: false
        )
        #expect(knowledgeCapture.isError == true)
        #expect(firstText(in: knowledgeCapture).contains("structured memory"))
    }
}

@Test
func memoryAppendRemainsCallableWhenUnlisted() async throws {
    try await withAgentBrokerService { service, _ in
        let daily = Set(ToolSchemas.tools(structuredMemoryEnabled: true, profile: .daily).map(\.name))
        #expect(!daily.contains("memory_append"))
        let result = await WaxMCPTools.handleCall(
            params: .init(
                name: "memory_append",
                arguments: [
                    "content": "ALIAS-CANARY unlisted memory_append still writes",
                ]
            ),
            broker: service
        )
        #expect(result.isError != true)
        let payload = try parseJSONText(in: result)
        #expect(payload["status"] as? String == "ok")
    }
}

@Test
func unknownToolReturnsErrorResult() async throws {
    try await withAgentBrokerService { service, _ in
        let result = await WaxMCPTools.handleCall(
            params: .init(name: "nope", arguments: [:]),
            broker: service
        )
        #expect(result.isError == true)
        #expect(firstText(in: result).contains("Unknown tool"))
    }
}

@Test
func mcpRejectsBrokerControlCommands() async throws {
    try await withAgentBrokerService { service, _ in
        for command in ["shutdown", "exit", "quit"] {
            let result = await WaxMCPTools.handleCall(
                params: .init(name: command, arguments: [:]),
                broker: service
            )
            #expect(result.isError == true)
            #expect(firstText(in: result).contains("Unknown tool"))
        }
    }
}

@Test
func hiddenFlushToolIsRejectedConsistently() async throws {
    try await withAgentBrokerService { service, _ in
        for command in ["flush", "wax_flush"] {
            let result = await WaxMCPTools.handleCall(
                params: .init(name: command, arguments: [:]),
                broker: service
            )
            #expect(result.isError == true)
            #expect(firstText(in: result).contains("Unknown tool"))
        }
    }
}

@Test
func rememberRejectsMetadataSessionID() async throws {
    try await withAgentBrokerService { service, _ in
        let result = await WaxMCPTools.handleCall(
            params: .init(
                name: "remember",
                arguments: [
                    "content": "invalid metadata session id",
                    "metadata": .object(["session_id": .string("not-a-uuid")]),
                ]
            ),
            broker: service
        )
        #expect(result.isError == true)
        #expect(firstText(in: result).contains("metadata.session_id"))
    }
}

@Test
func invalidSessionIDIsRejected() async throws {
    try await withAgentBrokerService { service, _ in
        let result = await WaxMCPTools.handleCall(
            params: .init(
                name: "search",
                arguments: ["query": "x", "mode": "text", "session_id": "not-a-uuid"]
            ),
            broker: service
        )
        #expect(result.isError == true)
        #expect(firstText(in: result).contains("session_id must be a valid UUID"))
    }
}

@Test
func invalidArgumentErrorListsAcceptedArguments() async throws {
    try await withAgentBrokerService { service, _ in
        let result = await WaxMCPTools.handleCall(
            params: .init(
                name: "handoff_latest",
                arguments: ["filePath": .string("handoff.json")]
            ),
            broker: service
        )

        #expect(result.isError == true)
        let message = firstText(in: result)
        #expect(message.contains("unsupported argument(s): filePath"))
        #expect(message.contains("valid argument(s): project, verbosity"))

        let malformedVerbosity = await WaxMCPTools.handleCall(
            params: .init(
                name: "stats",
                arguments: ["verbosity": .int(42)]
            ),
            broker: service
        )
        #expect(malformedVerbosity.isError == true)
        #expect(firstText(in: malformedVerbosity).contains("verbosity must be a string"))
    }
}

private func schemaMaximum(_ schema: Value, property: String) -> Double? {
    guard case .object(let root) = schema,
          case .object(let properties)? = root["properties"],
          case .object(let propertySchema)? = properties[property]
    else {
        return nil
    }
    switch propertySchema["maximum"] {
    case .double(let value):
        return value
    case .int(let value):
        return Double(value)
    default:
        return nil
    }
}
#endif
