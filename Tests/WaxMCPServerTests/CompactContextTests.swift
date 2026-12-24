#if MCPServer
import Foundation
import Testing
@testable import Wax
@testable import WaxBroker
import WaxCore
@testable import wax_mcp

@Test
func brokerMemorySearchRequiresSessionIDWhenMultipleActiveSessionsIncludeWorking() async throws {
    try await withAgentBrokerService { service, _ in
        let first = await service.handle(.init(command: "session_start"))
        #expect(first.ok == true)
        let firstID = try #require(first.payload?.objectValue?["session_id"]?.stringValue)

        let second = await service.handle(.init(command: "session_start"))
        #expect(second.ok == true)
        let secondID = try #require(second.payload?.objectValue?["session_id"]?.stringValue)
        let marker = "F034_BROKER_WORKING_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"

        let firstWrite = await service.handle(.init(
            command: "memory_append",
            arguments: [
                "content": .string("\(marker) first session working memory"),
                "session_id": .string(firstID),
            ]
        ))
        #expect(firstWrite.ok == true)
        let secondWrite = await service.handle(.init(
            command: "memory_append",
            arguments: [
                "content": .string("\(marker) second session working memory"),
                "session_id": .string(secondID),
            ]
        ))
        #expect(secondWrite.ok == true)

        let ambiguous = await service.handle(.init(
            command: "memory_search",
            arguments: [
                "query": .string(marker),
                "mode": .string("text"),
                "include_working": .bool(true),
                "include_episodic": .bool(false),
                "include_durable": .bool(false),
            ]
        ))
        #expect(ambiguous.ok == false)
        #expect((ambiguous.error ?? "").contains("session_id is required when more than one"))

        let durableOnly = await service.handle(.init(
            command: "memory_search",
            arguments: [
                "query": .string(marker),
                "mode": .string("text"),
                "include_working": .bool(false),
                "include_episodic": .bool(false),
                "include_durable": .bool(true),
            ]
        ))
        #expect(durableOnly.ok == true)

        let explicit = await service.handle(.init(
            command: "memory_search",
            arguments: [
                "query": .string(marker),
                "session_id": .string(firstID),
                "mode": .string("text"),
                "include_working": .bool(true),
                "include_episodic": .bool(false),
                "include_durable": .bool(false),
            ]
        ))
        #expect(explicit.ok == true)
        let payload = try #require(explicit.payload?.objectValue)
        let results = try #require(payload["results"]?.arrayValue)
        #expect(!results.isEmpty)
        #expect(results.allSatisfy {
            $0.objectValue?["memory_id"]?.stringValue?.contains(firstID) == true
        })
    }
}

@Test
func brokerCompactContextRequiresSessionIDWhenMultipleSessionsAreActive() async throws {
    try await withAgentBrokerService { service, _ in
        let first = await service.handle(.init(command: "session_start"))
        #expect(first.ok == true)
        let firstID = try #require(first.payload?.objectValue?["session_id"]?.stringValue)

        let second = await service.handle(.init(command: "session_start"))
        #expect(second.ok == true)
        _ = try #require(second.payload?.objectValue?["session_id"]?.stringValue)
        let marker = "F034_BROKER_COMPACT_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"

        let write = await service.handle(.init(
            command: "memory_append",
            arguments: [
                "content": .string("\(marker) first session working memory"),
                "session_id": .string(firstID),
            ]
        ))
        #expect(write.ok == true)

        let ambiguous = await service.handle(.init(
            command: "compact_context",
            arguments: [
                "query": .string(marker),
                "mode": .string("text"),
                "token_budget": .int(512),
            ]
        ))
        #expect(ambiguous.ok == false)
        #expect((ambiguous.error ?? "").contains("session_id is required when more than one"))

        let explicit = await service.handle(.init(
            command: "compact_context",
            arguments: [
                "query": .string(marker),
                "session_id": .string(firstID),
                "mode": .string("text"),
                "token_budget": .int(512),
            ]
        ))
        #expect(explicit.ok == true)
        let payload = try #require(explicit.payload?.objectValue)
        let shortContext = try #require(payload["short_context"]?.arrayValue)
        #expect(shortContext.contains {
            $0.objectValue?["preview"]?.stringValue?.contains("first session working memory") == true
        })
    }
}

@Test
func brokerBackedF152CompactContextScopesToRequestedSession() async throws {
    try await withAgentBrokerService { service, _ in
        let startA = await service.handle(.init(command: "session_start"))
        #expect(startA.ok == true)
        let sessionA = try #require(startA.payload?.objectValue?["session_id"]?.stringValue)

        let startB = await service.handle(.init(command: "session_start"))
        #expect(startB.ok == true)
        let sessionB = try #require(startB.payload?.objectValue?["session_id"]?.stringValue)

        let durable = await service.handle(.init(
            command: "remember",
            arguments: [
                "content": .string("BROKER_F152_COMPACT_SCOPE durable memory can appear only as long context."),
                "durability": .string("durable"),
            ]
        ))
        #expect(durable.ok == true)

        let sessionAWrite = await service.handle(.init(
            command: "memory_append",
            arguments: [
                "content": .string("BROKER_F152_COMPACT_SCOPE session A working memory should compact for session A."),
                "session_id": .string(sessionA),
            ]
        ))
        #expect(sessionAWrite.ok == true)

        let sessionBWrite = await service.handle(.init(
            command: "memory_append",
            arguments: [
                "content": .string("BROKER_F152_COMPACT_SCOPE session B working memory must not leak into session A short context."),
                "session_id": .string(sessionB),
            ]
        ))
        #expect(sessionBWrite.ok == true)

        let compact = await service.handle(.init(
            command: "compact_context",
            arguments: [
                "query": .string("BROKER_F152_COMPACT_SCOPE"),
                "session_id": .string(sessionA),
                "mode": .string("text"),
                "max_items": .int(6),
                "token_budget": .int(512),
            ]
        ))
        #expect(compact.ok == true)
        let compactPayload = try #require(compact.payload?.objectValue)
        let shortContext = try #require(compactPayload["short_context"]?.arrayValue)
        #expect(shortContext.contains { entry in
            guard let object = entry.objectValue else { return false }
            return object["preview"]?.stringValue?.contains("session A working memory should compact") == true
        })
        #expect(!shortContext.contains { entry in
            guard let object = entry.objectValue else { return false }
            return object["preview"]?.stringValue?.contains("session B working memory must not leak") == true
        })
        #expect(shortContext.allSatisfy { entry in
            guard let object = entry.objectValue,
                  let memoryID = object["memory_id"]?.stringValue else { return false }
            return memoryID.hasPrefix("working:\(sessionA):")
        })
        let shortMemoryIDs = shortContext.compactMap { $0.objectValue?["memory_id"]?.stringValue }
        #expect(shortMemoryIDs.count == Set(shortMemoryIDs).count)

        let longContext = try #require(compactPayload["long_context"]?.arrayValue)
        #expect(longContext.contains { entry in
            guard let object = entry.objectValue else { return false }
            return object["preview"]?.stringValue?.contains("durable memory can appear only as long context") == true
        })
        let longMemoryIDs = longContext.compactMap { $0.objectValue?["memory_id"]?.stringValue }
        #expect(longMemoryIDs.count == Set(longMemoryIDs).count)

        let firstItem = try #require(shortContext.compactMap(\.objectValue).first)
        let memoryID = try #require(firstItem["memory_id"]?.stringValue)
        let get = await service.handle(.init(
            command: "memory_get",
            arguments: ["memory_id": .string(memoryID)]
        ))
        #expect(get.ok == true)
        let getPayload = try #require(get.payload?.objectValue)
        #expect(getPayload["text"]?.stringValue?.contains("session A working memory should compact") == true)

        let firstLongItem = try #require(longContext.compactMap(\.objectValue).first)
        let longMemoryID = try #require(firstLongItem["memory_id"]?.stringValue)
        let getLong = await service.handle(.init(
            command: "memory_get",
            arguments: ["memory_id": .string(longMemoryID)]
        ))
        #expect(getLong.ok == true)
        let getLongPayload = try #require(getLong.payload?.objectValue)
        #expect(getLongPayload["text"]?.stringValue?.contains("durable memory can appear only as long context") == true)
    }
}

@Test
func brokerCompactContextEmitsCanonicalDocumentMemoryIDsForChunkHits() async throws {
    try await withAgentBrokerService { service, _ in
        let started = await service.handle(.init(command: "session_start"))
        #expect(started.ok == true)
        let sessionIDString = try #require(started.payload?.objectValue?["session_id"]?.stringValue)
        let sessionID = try #require(UUID(uuidString: sessionIDString))
        let state = try #require(await service.activeSessions[sessionID])

        let anchor = "F194_CHUNK_CANONICAL_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        let content = Array(
            repeating: "\(anchor) compact context must return document memory ids instead of chunk frame ids.",
            count: 90
        ).joined(separator: " ")
        let append = await service.handle(.init(
            command: "memory_append",
            arguments: [
                "content": .string(content),
                "session_id": .string(sessionIDString),
            ]
        ))
        #expect(append.ok == true)

        let rawSearch = await service.handle(.init(
            command: "search",
            arguments: [
                "query": .string(anchor),
                "session_id": .string(sessionIDString),
                "mode": .string("text"),
                "topK": .int(12),
            ]
        ))
        #expect(rawSearch.ok == true)
        let rawResults = try #require(rawSearch.payload?.objectValue?["results"]?.arrayValue)
        var rawChunkFrameIDs = Set<UInt64>()
        for result in rawResults {
            guard let rawID = result.objectValue?["frameId"]?.intValue.map(UInt64.init) else { continue }
            let meta = try await state.memory.wax.frameMetaIncludingPending(frameId: rawID)
            if meta.role == .chunk {
                rawChunkFrameIDs.insert(rawID)
            }
        }
        #expect(!rawChunkFrameIDs.isEmpty)

        let compact = await service.handle(.init(
            command: "compact_context",
            arguments: [
                "query": .string(anchor),
                "session_id": .string(sessionIDString),
                "mode": .string("text"),
                "max_items": .int(6),
                "token_budget": .int(512),
            ]
        ))
        #expect(compact.ok == true)
        let compactPayload = try #require(compact.payload?.objectValue)
        let shortContext = try #require(compactPayload["short_context"]?.arrayValue)
        #expect(!shortContext.isEmpty)

        for item in shortContext {
            let object = try #require(item.objectValue)
            let memoryID = try #require(object["memory_id"]?.stringValue)
            let frameID = try #require(object["frame_id"]?.intValue.map(UInt64.init))
            #expect(!rawChunkFrameIDs.contains(frameID))
            let meta = try await state.memory.wax.frameMetaIncludingPending(frameId: frameID)
            #expect(meta.role != .chunk)

            let get = await service.handle(.init(
                command: "memory_get",
                arguments: ["memory_id": .string(memoryID)]
            ))
            #expect(get.ok == true)
            #expect(get.payload?.objectValue?["text"]?.stringValue?.contains(anchor) == true)
        }
    }
}

@Test
func brokerCompactContextBudgetsRenderedOutputTokens() async throws {
    try await withAgentBrokerService { service, _ in
        let started = await service.handle(.init(command: "session_start"))
        #expect(started.ok == true)
        let sessionIDString = try #require(started.payload?.objectValue?["session_id"]?.stringValue)
        let anchor = "F195_RENDERED_BUDGET_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"

        for index in 0..<8 {
            let working = await service.handle(.init(
                command: "memory_append",
                arguments: [
                    "content": .string("\(anchor) short working \(index)"),
                    "session_id": .string(sessionIDString),
                ]
            ))
            #expect(working.ok == true)

            let durable = await service.handle(.init(
                command: "remember",
                arguments: [
                    "content": .string("\(anchor) short durable \(index)"),
                    "durability": .string("durable"),
                ]
            ))
            #expect(durable.ok == true)
        }

        let compact = await service.handle(.init(
            command: "compact_context",
            arguments: [
                "query": .string(anchor),
                "session_id": .string(sessionIDString),
                "mode": .string("text"),
                "max_items": .int(64),
                "token_budget": .int(128),
            ]
        ))
        #expect(compact.ok == true)
        let payload = try #require(compact.payload?.objectValue)
        let compactedText = try #require(payload["compacted_text"]?.stringValue)
        let reportedUsedTokens = try #require(payload["used_tokens"]?.intValue)
        let counter = try await TokenCounter.shared()
        let renderedTokens = await counter.count(compactedText)
        #expect(renderedTokens <= 128)
        #expect(reportedUsedTokens == Int64(renderedTokens))
    }
}

@Test
func brokerCompactContextBudgetsLongQueryOnlyRender() async throws {
    try await withAgentBrokerService { service, _ in
        let longQuery = Array(repeating: "F195_LONG_QUERY_BUDGET", count: 220).joined(separator: " ")
        let compact = await service.handle(.init(
            command: "compact_context",
            arguments: [
                "query": .string(longQuery),
                "mode": .string("text"),
                "max_items": .int(4),
                "token_budget": .int(128),
            ]
        ))
        #expect(compact.ok == true)
        let payload = try #require(compact.payload?.objectValue)
        let compactedText = try #require(payload["compacted_text"]?.stringValue)
        let reportedUsedTokens = try #require(payload["used_tokens"]?.intValue)
        let counter = try await TokenCounter.shared()
        let renderedTokens = await counter.count(compactedText)
        #expect(renderedTokens <= 128)
        #expect(reportedUsedTokens == Int64(renderedTokens))
    }
}

@Test
func brokerCompactContextSearchesOlderRelevantEndedSessionsBeforeRecencyCutoff() async throws {
    try await withAgentBrokerService { service, _ in
        let anchor = "F196_OLDER_RELEVANT_SESSION_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"

        let relevantStart = await service.handle(.init(command: "session_start"))
        #expect(relevantStart.ok == true)
        let relevantSessionID = try #require(relevantStart.payload?.objectValue?["session_id"]?.stringValue)
        let relevantWrite = await service.handle(.init(
            command: "memory_append",
            arguments: [
                "content": .string("\(anchor) older ended session should be searched before recency cutoff."),
                "session_id": .string(relevantSessionID),
            ]
        ))
        #expect(relevantWrite.ok == true)
        let relevantEnd = await service.handle(.init(
            command: "session_end",
            arguments: ["session_id": .string(relevantSessionID)]
        ))
        #expect(relevantEnd.ok == true)
        try await Task.sleep(for: .milliseconds(2))

        for index in 0..<4 {
            let start = await service.handle(.init(command: "session_start"))
            #expect(start.ok == true)
            let sessionID = try #require(start.payload?.objectValue?["session_id"]?.stringValue)
            let write = await service.handle(.init(
                command: "memory_append",
                arguments: [
                    "content": .string("F196 irrelevant newer ended session \(index) should not hide the older relevant session."),
                    "session_id": .string(sessionID),
                ]
            ))
            #expect(write.ok == true)
            let end = await service.handle(.init(
                command: "session_end",
                arguments: ["session_id": .string(sessionID)]
            ))
            #expect(end.ok == true)
        }

        let compact = await service.handle(.init(
            command: "compact_context",
            arguments: [
                "query": .string(anchor),
                "mode": .string("text"),
                "max_items": .int(4),
                "token_budget": .int(512),
            ]
        ))
        #expect(compact.ok == true)
        let payload = try #require(compact.payload?.objectValue)
        let mediumContext = try #require(payload["medium_context"]?.arrayValue)
        #expect(mediumContext.contains { entry in
            entry.objectValue?["preview"]?.stringValue?.contains(anchor) == true
        })
    }
}
#endif
