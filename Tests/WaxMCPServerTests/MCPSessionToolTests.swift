#if MCPServer
import Foundation
import Testing
@testable import Wax
@testable import WaxBroker
import WaxCore
@testable import wax_mcp

@Test
func handleCallRoutesSessionLifecycleThroughBroker() async throws {
    try await withAgentBrokerService { service, _ in
        let start = await WaxMCPTools.handleCall(
            params: .init(name: "session_start", arguments: [:]),
            broker: service
        )
        #expect(start.isError != true)
        let startJSON = try parseJSONText(in: start)
        let sessionID = try #require(startJSON["session_id"] as? String)

        let remember = await WaxMCPTools.handleCall(
            params: .init(
                name: "remember",
                arguments: [
                    "content": "session_id routes through handle",
                    "session_id": .string(sessionID),
                ]
            ),
            broker: service
        )
        #expect(remember.isError != true)
    }
}

@Test
func sessionOpenCompactRecursivelyRemovesDisplayText() async throws {
    try await withAgentBrokerService { service, _ in
        let project = "compact-open-\(UUID().uuidString)"
        #expect((await service.handle(.init(
            command: "remember",
            arguments: [
                "content": .string("COMPACT_OPEN_RECALL_MARKER"),
                "project": .string(project),
            ]
        ))).ok == true)
        #expect((await service.handle(.init(
            command: "handoff",
            arguments: [
                "content": .string("Compact open handoff summary."),
                "project": .string(project),
                "pending_tasks": .array([.string("finish compact regression")]),
            ]
        ))).ok == true)

        let opened = await WaxMCPTools.handleCall(
            params: .init(
                name: "session_open",
                arguments: [
                    "project": .string(project),
                    "agent_id": .string("compact-open-agent"),
                    "run_id": .string(UUID().uuidString),
                    "recall_query": .string("COMPACT_OPEN_RECALL_MARKER"),
                    "verbosity": .string("compact"),
                ]
            ),
            broker: service
        )

        #expect(opened.isError != true)
        #expect(opened.content.count == 1)
        let payload = try parseJSONText(in: opened)
        #expect(payload["handoff"] != nil)
        #expect(payload["recall"] != nil)
        #expect(!containsKeyRecursively("display_text", in: payload))
    }
}

@Test
func sessionOpenDefaultsToBoundedHandoffWithoutRecall() async throws {
    try await withAgentBrokerService { service, _ in
        let project = "session-open-bounded-\(UUID().uuidString)"
        let content = String(repeating: "handoff content 🚀 ", count: 400)
        let pendingTasks: [AgentBrokerValue] = (0..<12).map { index in
            .string("task-\(index) " + String(repeating: "待", count: 200))
        }
        #expect((await service.handle(.init(
            command: "handoff",
            arguments: [
                "content": .string(content),
                "project": .string(project),
                "pending_tasks": .array(pendingTasks),
            ]
        ))).ok == true)

        let opened = await WaxMCPTools.handleCall(
            params: .init(
                name: "session_open",
                arguments: [
                    "project": .string(project),
                    "agent_id": .string("bounded-open-agent"),
                    "run_id": .string(UUID().uuidString),
                ]
            ),
            broker: service
        )

        #expect(opened.isError != true)
        let payload = try parseJSONText(in: opened)
        #expect(Set(payload.keys).isSuperset(of: ["session_id", "handoff", "rebound", "share_prompt"]))
        #expect(payload["session_id"] as? String != nil)
        #expect(payload["recall"] == nil)
        let handoff = try requireObject(payload, key: "handoff")
        let compactContent = try requireString(handoff, key: "content")
        let tasks = try requireArray(handoff, key: "pending_tasks")
        #expect(compactContent.utf8.count <= 2_048)
        #expect((handoff["content_bytes"] as? Int ?? 2_049) <= 2_048)
        #expect((handoff["content_tokens"] as? Int ?? 257) <= 256)
        #expect(tasks.count <= 3)
        #expect(tasks.allSatisfy { (($0 as? String)?.utf8.count ?? 257) <= 256 })
        #expect((handoff["truncated"] as? Bool) == true)
        #expect((handoff["pending_tasks_omitted"] as? Int) == 9)
        #expect(handoff["frame_id"] == nil)
        #expect(handoff["timestamp_ms"] == nil)
    }
}

@Test
func sessionOpenCompactHandoffTruncationPreservesUnicodeBoundaries() async throws {
    try await withAgentBrokerService { service, _ in
        let project = "session-open-unicode-\(UUID().uuidString)"
        let content = String(repeating: "🧠", count: 2_000)
        #expect((await service.handle(.init(
            command: "handoff",
            arguments: [
                "content": .string(content),
                "project": .string(project),
            ]
        ))).ok == true)

        let opened = await WaxMCPTools.handleCall(
            params: .init(
                name: "session_open",
                arguments: [
                    "project": .string(project),
                    "agent_id": .string("unicode-open-agent"),
                    "run_id": .string(UUID().uuidString),
                ]
            ),
            broker: service
        )
        let handoff = try requireObject(try parseJSONText(in: opened), key: "handoff")
        let compactContent = try requireString(handoff, key: "content")
        #expect(compactContent.utf8.count <= 2_048)
        let counter = try await TokenCounter.shared()
        #expect(await counter.count(compactContent) <= 256)
        #expect(content.hasPrefix(compactContent))
        #expect(String(data: Data(compactContent.utf8), encoding: .utf8) == compactContent)
        #expect(!compactContent.contains("�"))
        #expect((handoff["content_truncated"] as? Bool) == true)
    }
}

@Test
func sessionOpenExplicitRecallRemainsCapped() async throws {
    try await withAgentBrokerService { service, _ in
        let project = "session-open-recall-\(UUID().uuidString)"
        let marker = "SESSION_OPEN_RECALL_CAP_\(UUID().uuidString)"
        for index in 0..<8 {
            #expect((await service.handle(.init(
                command: "remember",
                arguments: [
                    "content": .string("\(marker) result \(index)"),
                    "project": .string(project),
                ]
            ))).ok == true)
        }

        let opened = await WaxMCPTools.handleCall(
            params: .init(
                name: "session_open",
                arguments: [
                    "project": .string(project),
                    "agent_id": .string("recall-open-agent"),
                    "run_id": .string(UUID().uuidString),
                    "recall_query": .string(marker),
                ]
            ),
            broker: service
        )
        let payload = try parseJSONText(in: opened)
        let recall = try requireObject(payload, key: "recall")
        #expect((recall["limit"] as? Int) == 5)
        #expect((recall["result_count"] as? Int ?? 6) <= 5)
    }
}

@Test
func sessionOpenLeavesFullHandoffLatestExplicitReadUnchanged() async throws {
    try await withAgentBrokerService { service, _ in
        let project = "session-open-full-read-\(UUID().uuidString)"
        let content = "Full handoff content stays on handoff_latest."
        let tasks = ["task one", "task two", "task three", "task four"]
        #expect((await service.handle(.init(
            command: "handoff",
            arguments: [
                "content": .string(content),
                "project": .string(project),
                "pending_tasks": .array(tasks.map { .string($0) }),
            ]
        ))).ok == true)

        let opened = await WaxMCPTools.handleCall(
            params: .init(
                name: "session_open",
                arguments: [
                    "project": .string(project),
                    "agent_id": .string("full-read-agent"),
                    "run_id": .string(UUID().uuidString),
                ]
            ),
            broker: service
        )
        let compactHandoff = try requireObject(try parseJSONText(in: opened), key: "handoff")
        #expect(compactHandoff["frame_id"] == nil)
        #expect(compactHandoff["timestamp_ms"] == nil)

        let latest = await WaxMCPTools.handleCall(
            params: .init(
                name: "handoff_latest",
                arguments: ["project": .string(project)]
            ),
            broker: service
        )
        let latestPayload = try parseJSONText(in: latest)
        #expect(latestPayload["content"] as? String == content)
        #expect((latestPayload["pending_tasks"] as? [String]) == tasks)
        #expect(latestPayload["frame_id"] != nil)
        #expect(latestPayload["timestamp_ms"] != nil)
    }
}

@Test
func handoffStoresPendingTasksOnceAndSupersedesPriorProjectHandoff() async throws {
    try await withAgentBrokerService { service, _ in
        let project = "handoff-supersede-\(UUID().uuidString)"
        let sessionID = UUID()
        let firstMarker = "OLD_HANDOFF_\(UUID().uuidString)"
        let secondMarker = "NEW_HANDOFF_\(UUID().uuidString)"

        #expect((await service.handle(.init(
            command: "session_start",
            arguments: [
                "session_id": .string(sessionID.uuidString),
                "project": .string(project),
            ]
        ))).ok == true)
        #expect((await service.handle(.init(
            command: "handoff",
            arguments: [
                "content": .string("\(firstMarker) old summary"),
                "session_id": .string(sessionID.uuidString),
                "project": .string(project),
                "pending_tasks": .array([.string("old task")]),
            ]
        ))).ok == true)
        #expect((await service.handle(.init(
            command: "handoff",
            arguments: [
                "content": .string("\(secondMarker) current summary"),
                "session_id": .string(sessionID.uuidString),
                "project": .string("  \(project)  "),
                "pending_tasks": .array([.string("current task")]),
            ]
        ))).ok == true)

        let latest = await service.handle(.init(
            command: "handoff_latest",
            arguments: ["project": .string(project)]
        ))
        let latestPayload = try #require(latest.payload?.objectValue)
        #expect(latestPayload["content"]?.stringValue == "\(secondMarker) current summary")
        #expect(latestPayload["pending_tasks"]?.arrayValue?.compactMap(\.stringValue) == ["current task"])
        #expect(latestPayload["content"]?.stringValue?.contains("Pending tasks:") == false)

        let oldRecall = await service.handle(.init(
            command: "recall",
            arguments: [
                "query": .string(firstMarker),
                "project": .string(project),
                "mode": .string("text"),
                "limit": .int(5),
            ]
        ))
        let oldPayload = try #require(oldRecall.payload?.objectValue)
        let visibleTexts = oldPayload["results"]?.arrayValue?.compactMap {
            $0.objectValue?["text"]?.stringValue
        } ?? []
        #expect(visibleTexts.allSatisfy { !$0.contains(firstMarker) })
    }
}

@Test
func handoffSupersessionKeepsOtherSessionLineagesVisible() async throws {
    try await withAgentBrokerService { service, _ in
        let project = "handoff-lineage-\(UUID().uuidString)"
        let sessionA = UUID()
        let sessionB = UUID()
        for sessionID in [sessionA, sessionB] {
            #expect((await service.handle(.init(
                command: "session_start",
                arguments: [
                    "session_id": .string(sessionID.uuidString),
                    "project": .string(project),
                ]
            ))).ok == true)
        }

        let oldA = "OLD_A_\(UUID().uuidString)"
        let currentA = "CURRENT_A_\(UUID().uuidString)"
        let currentB = "CURRENT_B_\(UUID().uuidString)"
        for (sessionID, content) in [(sessionA, oldA), (sessionB, currentB), (sessionA, currentA)] {
            #expect((await service.handle(.init(
                command: "handoff",
                arguments: [
                    "session_id": .string(sessionID.uuidString),
                    "project": .string(project),
                    "content": .string(content),
                ]
            ))).ok == true)
        }

        for marker in [currentA, currentB] {
            let recall = try #require((await service.handle(.init(
                command: "recall",
                arguments: [
                    "query": .string(marker),
                    "project": .string(project),
                    "mode": .string("text"),
                ]
            ))).payload?.objectValue)
            #expect(recall["results"]?.arrayValue?.isEmpty == false)
        }
        let oldRecall = try #require((await service.handle(.init(
            command: "recall",
            arguments: [
                "query": .string(oldA),
                "project": .string(project),
                "mode": .string("text"),
            ]
        ))).payload?.objectValue)
        #expect(oldRecall["results"]?.arrayValue?.isEmpty == true)
    }
}

@Test
func concurrentHandoffsForOneLineageCommitWithoutConflictingSupersedes() async throws {
    try await withAgentBrokerService { service, _ in
        let project = "handoff-concurrency-\(UUID().uuidString)"
        let sessionID = UUID()
        #expect((await service.handle(.init(
            command: "session_start",
            arguments: [
                "session_id": .string(sessionID.uuidString),
                "project": .string(project),
            ]
        ))).ok == true)

        let responses = await withTaskGroup(of: AgentBrokerResponse.self, returning: [AgentBrokerResponse].self) { group in
            for index in 0..<12 {
                group.addTask {
                    await service.handle(.init(
                        command: "handoff",
                        arguments: [
                            "session_id": .string(sessionID.uuidString),
                            "project": .string(project),
                            "content": .string("CONCURRENT_HANDOFF_\(index)"),
                        ]
                    ))
                }
            }
            var collected: [AgentBrokerResponse] = []
            for await response in group { collected.append(response) }
            return collected
        }
        #expect(responses.count == 12)
        #expect(responses.allSatisfy { $0.ok })

        let recall = try #require((await service.handle(.init(
            command: "recall",
            arguments: [
                "query": .string("CONCURRENT_HANDOFF"),
                "project": .string(project),
                "mode": .string("text"),
                "limit": .int(20),
            ]
        ))).payload?.objectValue)
        #expect(recall["results"]?.arrayValue?.count == 1)
    }
}

@Test(.timeLimit(.minutes(1)))
func sessionEndWaitsForInFlightRememberToFinish() async throws {
    let rootURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("wax-mcp-end-drain-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: rootURL) }

    let embedder = ControlledRememberEmbedder()
    let service = try await AgentBrokerService(
        storePath: rootURL.appendingPathComponent("memory.wax").path,
        sessionRootPath: rootURL.appendingPathComponent("sessions", isDirectory: true).path,
        noEmbedder: false,
        embedderChoice: "auto",
        requireVector: false,
        embedderOverride: embedder
    )

    do {
        let started = try #require((await service.handle(.init(
            command: "session_start",
            arguments: [:]
        ))).payload?.objectValue)
        let sessionID = try #require(started["session_id"]?.stringValue)

        async let remembering = service.handle(.init(
            command: "remember",
            arguments: [
                "content": .string("IN_FLIGHT_END_DRAIN_MARKER"),
                "session_id": .string(sessionID),
            ]
        ))
        await embedder.waitUntilEmbeddingStarts()
        async let ending = service.handle(.init(
            command: "session_end",
            arguments: ["session_id": .string(sessionID)]
        ))

        await embedder.release()
        let remembered = await remembering
        let ended = await ending
        #expect(remembered.ok == true)
        #expect(ended.ok == true)
        #expect(ended.payload?.objectValue?["ended"]?.boolValue == true)
        try await service.close()
    } catch {
        await embedder.release()
        try? await service.close()
        throw error
    }
}

private actor ControlledRememberEmbedder: EmbeddingProvider {
    let dimensions: Int = 2
    let normalize: Bool = true
    let identity: EmbeddingIdentity? = .init(
        provider: "Test",
        model: "ControlledRemember",
        dimensions: 2,
        normalized: true
    )
    private var started = false
    private var released = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func embed(_ text: String) async throws -> [Float] {
        _ = text
        started = true
        let waiters = startWaiters
        startWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        if !released {
            await withCheckedContinuation { releaseWaiters.append($0) }
        }
        return [1.0, 0.0]
    }

    func waitUntilEmbeddingStarts() async {
        if started { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
}
#endif
