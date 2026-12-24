#if MCPServer
import Foundation
import MCP
import Testing
@testable import Wax
@testable import WaxBroker
import WaxCore
@testable import wax_mcp

@Test
func factAssertRejectsMixedTypedObjectKeys() async throws {
    try await withAgentBrokerService { service, _ in
        let result = await WaxMCPTools.handleCall(
            params: .init(
                name: "fact_assert",
                arguments: [
                    "subject": .string("project:wax"),
                    "predicate": .string("status"),
                    "object": .object([
                        "entity": .string("project:wax"),
                        "time_ms": .int(123),
                    ]),
                ]
            ),
            broker: service
        )
        #expect(result.isError == true)
        #expect(firstText(in: result).contains("typed object"))
    }
}

@Test
func factAssertAcceptsPublishedGenericTypedObjects() async throws {
    try await withAgentBrokerService { service, _ in
        let encoded = Data("opaque bytes".utf8).base64EncodedString()
        let cases: [(predicate: String, object: Value, expected: String)] = [
            (
                "owner",
                .object(["type": .string("entity"), "value": .string("agent:codex")]),
                #""entity":"agent:codex""#
            ),
            (
                "seen_at",
                .object(["type": .string("time_ms"), "value": .int(123)]),
                #""time_ms":123"#
            ),
            (
                "payload",
                .object(["type": .string("data_base64"), "value": .string(encoded)]),
                #""data_base64":"\#(encoded)""#
            ),
        ]

        for testCase in cases {
            let result = await WaxMCPTools.handleCall(
                params: .init(
                    name: "fact_assert",
                    arguments: [
                        "subject": .string("project:wax"),
                        "predicate": .string(testCase.predicate),
                        "object": testCase.object,
                    ]
                ),
                broker: service
            )
            #expect(result.isError != true)

            let query = await WaxMCPTools.handleCall(
                params: .init(
                    name: "facts_query",
                    arguments: [
                        "subject": .string("project:wax"),
                        "predicate": .string(testCase.predicate),
                    ]
                ),
                broker: service
            )
            #expect(query.isError != true)
            #expect(firstText(in: query).contains(testCase.expected))
        }
    }
}

@Test
func factAssertAcceptsEvidence() async throws {
    try await withAgentBrokerService { service, _ in
        let asserted = await WaxMCPTools.handleCall(
            params: .init(
                name: "fact_assert",
                arguments: [
                    "subject": .string("project:wax"),
                    "predicate": .string("status"),
                    "object": .string("evidence-backed"),
                    "evidence": .array([
                        .object([
                            "source_frame_id": .int(42),
                            "chunk_index": .int(3),
                            "span_start_utf8": .int(1),
                            "span_end_utf8": .int(7),
                            "extractor_id": .string("mcp-test"),
                            "extractor_version": .string("1"),
                            "confidence": .double(0.75),
                            "asserted_at_ms": .int(123_456),
                        ]),
                    ]),
                ]
            ),
            broker: service
        )
        #expect(asserted.isError != true)

        let queried = await WaxMCPTools.handleCall(
            params: .init(
                name: "facts_query",
                arguments: [
                    "subject": .string("project:wax"),
                    "predicate": .string("status"),
                ]
            ),
            broker: service
        )
        #expect(queried.isError != true)
        let payload = try parseJSONText(in: queried)
        let hits = try #require(payload["hits"] as? [[String: Any]])
        let first = try #require(hits.first)
        #expect(first["evidence_count"] as? Int == 1)
        let evidence = try #require(first["evidence"] as? [[String: Any]])
        #expect(evidence.first?["source_frame_id"] as? Int == 42)
        #expect(evidence.first?["extractor_id"] as? String == "mcp-test")
    }
}

@Test
func factAssertRejectsUnknownEvidenceFields() async throws {
    try await withAgentBrokerService { service, _ in
        let asserted = await WaxMCPTools.handleCall(
            params: .init(
                name: "fact_assert",
                arguments: [
                    "subject": .string("project:wax"),
                    "predicate": .string("status"),
                    "object": .string("evidence-backed"),
                    "evidence": .array([
                        .object([
                            "source_frame_id": .int(42),
                            "extractor_id": .string("mcp-test"),
                            "extractor_version": .string("1"),
                            "asserted_at_ms": .int(123_456),
                            "unsupported": .string("dropped"),
                        ]),
                    ]),
                ]
            ),
            broker: service
        )
        #expect(asserted.isError == true)
    }
}

@Test
func brokerFactAssertAcceptsPublishedGenericTypedObjects() async throws {
    try await withAgentBrokerService { service, _ in
        let encoded = Data("opaque bytes".utf8).base64EncodedString()
        let cases: [(predicate: String, object: AgentBrokerValue, expectedKey: String, expectedValue: AgentBrokerValue)] = [
            (
                "owner",
                .object(["type": .string("entity"), "value": .string("agent:codex")]),
                "entity",
                .string("agent:codex")
            ),
            (
                "seen_at",
                .object(["type": .string("time_ms"), "value": .int(123)]),
                "time_ms",
                .int(123)
            ),
            (
                "payload",
                .object(["type": .string("data_base64"), "value": .string(encoded)]),
                "data_base64",
                .string(encoded)
            ),
        ]

        for testCase in cases {
            let asserted = await service.handle(.init(
                command: "fact_assert",
                arguments: [
                    "subject": .string("project:wax"),
                    "predicate": .string(testCase.predicate),
                    "object": testCase.object,
                ]
            ))
            #expect(asserted.ok == true)

            let queried = await service.handle(.init(
                command: "facts_query",
                arguments: [
                    "subject": .string("project:wax"),
                    "predicate": .string(testCase.predicate),
                ]
            ))
            #expect(queried.ok == true)
            let payload = try #require(queried.payload?.objectValue)
            let facts = try #require(payload["hits"]?.arrayValue)
            let firstFact = try #require(facts.first?.objectValue)
            #expect(firstFact["object"]?.objectValue?[testCase.expectedKey] == testCase.expectedValue)
        }
    }
}

@Test
func brokerFactAssertAcceptsEvidence() async throws {
    try await withAgentBrokerService { service, _ in
        let asserted = await service.handle(.init(
            command: "fact_assert",
            arguments: [
                "subject": .string("project:wax"),
                "predicate": .string("status"),
                "object": .string("evidence-backed"),
                "evidence": .array([
                    .object([
                        "source_frame_id": .int(42),
                        "chunk_index": .int(3),
                        "span_start_utf8": .int(1),
                        "span_end_utf8": .int(7),
                        "extractor_id": .string("broker-test"),
                        "extractor_version": .string("1"),
                        "confidence": .double(0.75),
                        "asserted_at_ms": .int(123_456),
                    ]),
                ]),
            ]
        ))
        #expect(asserted.ok == true)

        let queried = await service.handle(.init(
            command: "facts_query",
            arguments: [
                "subject": .string("project:wax"),
                "predicate": .string("status"),
            ]
        ))
        #expect(queried.ok == true)
        let payload = try #require(queried.payload?.objectValue)
        let hits = try #require(payload["hits"]?.arrayValue)
        let first = try #require(hits.first?.objectValue)
        #expect(first["evidence_count"]?.intValue == 1)
        let evidence = try #require(first["evidence"]?.arrayValue)
        let firstEvidence = try #require(evidence.first?.objectValue)
        #expect(firstEvidence["source_frame_id"]?.intValue == 42)
        #expect(firstEvidence["extractor_id"]?.stringValue == "broker-test")
    }
}

@Test
func brokerFactsQuerySupportsSeparateSystemAndValidTime() async throws {
    try await withAgentBrokerService { service, _ in
        let asserted = await service.handle(.init(
            command: "fact_assert",
            arguments: [
                "subject": .string("project:f026"),
                "predicate": .string("status"),
                "object": .string("historical"),
                "valid_from": .int(100),
                "valid_to": .int(200),
            ]
        ))
        #expect(asserted.ok == true)

        let collapsed = await service.handle(.init(
            command: "facts_query",
            arguments: [
                "subject": .string("project:f026"),
                "predicate": .string("status"),
                "as_of": .int(150),
            ]
        ))
        #expect(collapsed.ok == true)
        let collapsedPayload = try #require(collapsed.payload?.objectValue)
        #expect(collapsedPayload["count"]?.intValue == 0)

        let dualAxis = await service.handle(.init(
            command: "facts_query",
            arguments: [
                "subject": .string("project:f026"),
                "predicate": .string("status"),
                "valid_as_of": .int(150),
                "system_as_of": .int(Int64.max),
            ]
        ))
        #expect(dualAxis.ok == true)
        let dualAxisPayload = try #require(dualAxis.payload?.objectValue)
        #expect(dualAxisPayload["count"]?.intValue == 1)
        #expect(dualAxisPayload["valid_as_of"]?.intValue == 150)
        #expect(dualAxisPayload["system_as_of"]?.intValue == Int64.max)
    }
}

@Test
func brokerFactsQueryRejectsRoundedOutOfRangeTimestampDoubles() async throws {
    try await withAgentBrokerService { service, _ in
        let result = await service.handle(.init(
            command: "facts_query",
            arguments: [
                "subject": .string("project:f026"),
                "valid_as_of": .double(Double(Int64.max)),
            ]
        ))
        #expect(result.ok == false)
        #expect(result.error?.contains("valid_as_of is out of range") == true)
    }
}

@Test
func brokerFactAssertRejectsUnknownEvidenceFields() async throws {
    try await withAgentBrokerService { service, _ in
        let asserted = await service.handle(.init(
            command: "fact_assert",
            arguments: [
                "subject": .string("project:wax"),
                "predicate": .string("status"),
                "object": .string("evidence-backed"),
                "evidence": .array([
                    .object([
                        "source_frame_id": .int(42),
                        "extractor_id": .string("broker-test"),
                        "extractor_version": .string("1"),
                        "asserted_at_ms": .int(123_456),
                        "unsupported": .string("dropped"),
                    ]),
                ]),
            ]
        ))
        #expect(asserted.ok == false)
    }
}

@Test
func mcpFactsQuerySupportsSeparateSystemAndValidTime() async throws {
    try await withAgentBrokerService { service, _ in
        let asserted = await WaxMCPTools.handleCall(
            params: .init(
                name: "fact_assert",
                arguments: [
                    "subject": .string("project:f026-mcp"),
                    "predicate": .string("status"),
                    "object": .string("historical"),
                    "valid_from": .int(100),
                    "valid_to": .int(200),
                ]
            ),
            broker: service
        )
        #expect(asserted.isError != true)

        let collapsed = await WaxMCPTools.handleCall(
            params: .init(
                name: "facts_query",
                arguments: [
                    "subject": .string("project:f026-mcp"),
                    "predicate": .string("status"),
                    "as_of": .int(150),
                ]
            ),
            broker: service
        )
        #expect(collapsed.isError != true)
        let collapsedJSON = try parseJSONText(in: collapsed)
        #expect(collapsedJSON["count"] as? Int == 0)

        let dualAxis = await WaxMCPTools.handleCall(
            params: .init(
                name: "facts_query",
                arguments: [
                    "subject": .string("project:f026-mcp"),
                    "predicate": .string("status"),
                    "valid_as_of": .int(150),
                    "system_as_of": .int(Int(Int64.max)),
                ]
            ),
            broker: service
        )
        #expect(dualAxis.isError != true)
        let dualAxisJSON = try parseJSONText(in: dualAxis)
        #expect(dualAxisJSON["count"] as? Int == 1)
        #expect(dualAxisJSON["valid_as_of"] as? Int == 150)
        #expect((dualAxisJSON["system_as_of"] as? NSNumber)?.int64Value == Int64.max)
        #expect(firstText(in: dualAxis).contains("historical"))
    }
}

@Test
func mcpFactsQueryRejectsRoundedOutOfRangeTimestampDoubles() async throws {
    try await withAgentBrokerService { service, _ in
        let result = await WaxMCPTools.handleCall(
            params: .init(
                name: "facts_query",
                arguments: [
                    "subject": .string("project:f026"),
                    "valid_as_of": .double(Double(Int64.max)),
                ]
            ),
            broker: service
        )
        #expect(result.isError == true)
        #expect(firstText(in: result).contains("valid_as_of is out of range"))
    }
}

@Test
func temporalFactArgumentsAreHonoredByPublishedTools() async throws {
    try await withAgentBrokerService { service, _ in
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let asserted = await WaxMCPTools.handleCall(
            params: .init(
                name: "fact_assert",
                arguments: [
                    "subject": .string("project:wax"),
                    "predicate": .string("status"),
                    "object": .string("temporal"),
                    "valid_from": .int(Int(nowMs)),
                    "valid_to": .int(Int(nowMs + 100)),
                ]
            ),
            broker: service
        )
        #expect(asserted.isError != true)

        let insideValidWindow = await WaxMCPTools.handleCall(
            params: .init(
                name: "facts_query",
                arguments: [
                    "subject": .string("project:wax"),
                    "predicate": .string("status"),
                    "as_of": .int(Int(nowMs + 50)),
                ]
            ),
            broker: service
        )
        #expect(insideValidWindow.isError != true)
        #expect(firstText(in: insideValidWindow).contains("temporal"))

        let outsideValidWindow = await WaxMCPTools.handleCall(
            params: .init(
                name: "facts_query",
                arguments: [
                    "subject": .string("project:wax"),
                    "predicate": .string("status"),
                    "as_of": .int(Int(nowMs + 150)),
                ]
            ),
            broker: service
        )
        #expect(outsideValidWindow.isError != true)
        #expect(!firstText(in: outsideValidWindow).contains("temporal"))

        let historicalValidCurrentSystem = await WaxMCPTools.handleCall(
            params: .init(
                name: "facts_query",
                arguments: [
                    "subject": .string("project:wax"),
                    "predicate": .string("status"),
                    "valid_as_of": .int(Int(nowMs + 50)),
                    "system_as_of": .int(Int(Int64.max)),
                ]
            ),
            broker: service
        )
        #expect(historicalValidCurrentSystem.isError != true)
        #expect(firstText(in: historicalValidCurrentSystem).contains("temporal"))

        // Capture a fresh clock after earlier tool calls. A stale `nowMs` from
        // the start of this test can land `at_ms` before system_from under
        // parallel CI load.
        let retractableFromMs = Int64(Date().timeIntervalSince1970 * 1000)
        let retractable = await WaxMCPTools.handleCall(
            params: .init(
                name: "fact_assert",
                arguments: [
                    "subject": .string("project:wax"),
                    "predicate": .string("retractable"),
                    "object": .string("temporal retraction"),
                    "valid_from": .int(Int(retractableFromMs)),
                ]
            ),
            broker: service
        )
        #expect(retractable.isError != true)
        let retractableJSON = try parseJSONText(in: retractable)
        let factID = try requireInt(retractableJSON, key: "fact_id")

        let retractAtMs = retractableFromMs + 2_000
        let retract = await WaxMCPTools.handleCall(
            params: .init(
                name: "fact_retract",
                arguments: [
                    "fact_id": .int(factID),
                    "at_ms": .int(Int(retractAtMs)),
                ]
            ),
            broker: service
        )
        #expect(retract.isError != true)

        let beforeRetractionTime = await WaxMCPTools.handleCall(
            params: .init(
                name: "facts_query",
                arguments: [
                    "subject": .string("project:wax"),
                    "predicate": .string("retractable"),
                    "as_of": .int(Int(retractableFromMs + 1_000)),
                ]
            ),
            broker: service
        )
        #expect(beforeRetractionTime.isError != true)
        #expect(firstText(in: beforeRetractionTime).contains("temporal retraction"))

        let afterRetractionTime = await WaxMCPTools.handleCall(
            params: .init(
                name: "facts_query",
                arguments: [
                    "subject": .string("project:wax"),
                    "predicate": .string("retractable"),
                    "as_of": .int(Int(retractAtMs + 1_000)),
                ]
            ),
            broker: service
        )
        #expect(afterRetractionTime.isError != true)
        #expect(!firstText(in: afterRetractionTime).contains("temporal retraction"))
    }
}

@Test
func factsQueryRendersSpanIdentityAndTemporalBounds() async throws {
    try await withAgentBrokerService { service, _ in
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let first = await WaxMCPTools.handleCall(
            params: .init(
                name: "fact_assert",
                arguments: [
                    "subject": .string("project:f019"),
                    "predicate": .string("status"),
                    "object": .string("active"),
                    "relation": .string("extends"),
                    "valid_from": .int(Int(nowMs)),
                ]
            ),
            broker: service
        )
        #expect(first.isError != true)

        let second = await WaxMCPTools.handleCall(
            params: .init(
                name: "fact_assert",
                arguments: [
                    "subject": .string("project:f019"),
                    "predicate": .string("status"),
                    "object": .string("active"),
                    "relation": .string("extends"),
                    "valid_from": .int(Int(nowMs)),
                ]
            ),
            broker: service
        )
        #expect(second.isError != true)

        let queried = await WaxMCPTools.handleCall(
            params: .init(
                name: "facts_query",
                arguments: [
                    "subject": .string("project:f019"),
                    "predicate": .string("status"),
                    "valid_as_of": .int(Int(nowMs)),
                    "system_as_of": .int(Int.max),
                    "limit": .int(10),
                ]
            ),
            broker: service
        )
        #expect(queried.isError != true)

        let payload = try parseJSONText(in: queried)
        let hits = try #require(payload["hits"] as? [[String: Any]])
        #expect(hits.count == 2)

        let spanIDs = hits.compactMap { $0["span_id"] as? Int }
        #expect(Set(spanIDs).count == 2)
        for hit in hits {
            #expect(hit["relation"] as? String == "extends")
            #expect(hit["valid_from_ms"] as? Int == Int(nowMs))
            #expect(hit["valid_to_ms"] is NSNull)
            #expect(hit["system_from_ms"] as? Int != nil)
            #expect(hit["system_to_ms"] is NSNull)
            #expect(hit["is_open_ended"] as? Bool == true)
        }
    }
}

@Test
func graphToolsRoundTripWorks() async throws {
    try await withAgentBrokerService { service, _ in
        let upsert = await WaxMCPTools.handleCall(
            params: .init(
                name: "entity_upsert",
                arguments: [
                    "key": "agent:codex",
                    "kind": "agent",
                    "aliases": ["codex", "assistant"],
                ]
            ),
            broker: service
        )
        #expect(upsert.isError != true)
        let upsertJSON = try parseJSONText(in: upsert)
        #expect((upsertJSON["entity_id"] as? Int ?? 0) > 0)

        let assert = await WaxMCPTools.handleCall(
            params: .init(
                name: "fact_assert",
                arguments: [
                    "subject": "agent:codex",
                    "predicate": "learned_behavior",
                    "object": "Prefer focused patches",
                ]
            ),
            broker: service
        )
        #expect(assert.isError != true)
        let asserted = try parseJSONText(in: assert)
        let factID = try requireInt(asserted, key: "fact_id")

        let factsBeforeRetract = await WaxMCPTools.handleCall(
            params: .init(
                name: "facts_query",
                arguments: ["subject": "agent:codex", "predicate": "learned_behavior", "limit": 20]
            ),
            broker: service
        )
        #expect(factsBeforeRetract.isError != true)
        #expect(firstText(in: factsBeforeRetract).contains("Prefer focused patches"))

        let retract = await WaxMCPTools.handleCall(
            params: .init(
                name: "fact_retract",
                arguments: ["fact_id": .int(factID)]
            ),
            broker: service
        )
        #expect(retract.isError != true)

        let factsAfterRetract = await WaxMCPTools.handleCall(
            params: .init(
                name: "facts_query",
                arguments: ["subject": "agent:codex", "predicate": "learned_behavior", "limit": 20]
            ),
            broker: service
        )
        #expect(factsAfterRetract.isError != true)
        #expect(!firstText(in: factsAfterRetract).contains("Prefer focused patches"))

        let resolve = await WaxMCPTools.handleCall(
            params: .init(
                name: "entity_resolve",
                arguments: ["alias": "codex", "limit": 5]
            ),
            broker: service
        )
        #expect(resolve.isError != true)
        #expect(firstText(in: resolve).contains("agent:codex"))
    }
}

@Test
func factRetractMissingIdDoesNotReportCommitted() async throws {
    try await withAgentBrokerService { service, _ in
        let retract = await WaxMCPTools.handleCall(
            params: .init(
                name: "fact_retract",
                arguments: ["fact_id": .int(999_999)]
            ),
            broker: service
        )
        #expect(retract.isError == true)
        #expect(firstText(in: retract).contains("fact_id has no open spans"))
        #expect(!firstText(in: retract).contains("\"committed\":true"))
    }

    try await withAgentBrokerService { service, _ in
        let result = await service.handle(.init(
            command: "fact_retract",
            arguments: ["fact_id": .int(999_999)]
        ))
        #expect(result.ok == false)
        #expect(result.payload == nil)
        #expect(result.error?.contains("fact_id has no open spans") == true)
    }
}
#endif
