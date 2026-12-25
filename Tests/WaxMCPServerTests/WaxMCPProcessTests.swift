#if MCPServer
import Foundation
import MCP
import Testing
@testable import Wax
import WaxCore
@testable import wax_mcp

@Suite("Wax MCP Process Tests", .serialized)
struct WaxMCPProcessTests {
    @Test(.timeLimit(.minutes(1)))
    func defaultProcessToolsListContainsRememberAndHidesMemoryAppend() async throws {
        let harness = try MCPServerProcessHarness()
        try harness.start()
        defer { harness.terminateIfNeeded() }

        let bootstrap = try await harness.bootstrap(
            clientName: "wax-mcp-daily-catalog-list-test",
            includeToolsList: true
        )
        let toolsList = try #require(bootstrap.toolsList)
        let names = try toolNamesListedInMCPResponse(toolsList)
        let expected: Set<String> = [
            "remember",
            "recall",
            "correct",
            "forget",
            "stats",
        ]
        #expect(names == expected)
        #expect(toolsList.contains(#""name":"remember""#))
        #expect(!toolsList.contains(#""name":"memory_append""#))
        #expect(!names.contains("session_open"))
        #expect(!names.contains("memory_append"))
        #expect(!names.contains("promote"))
    }

    @Test(.timeLimit(.minutes(1)))
    func legacyProcessToolsListContainsEightCanonicalVerbs() async throws {
        let harness = try MCPServerProcessHarness(
            extraEnvironment: ["WAX_MCP_TOOLS": "legacy"]
        )
        try harness.start()
        defer { harness.terminateIfNeeded() }

        let bootstrap = try await harness.bootstrap(
            clientName: "wax-mcp-legacy-catalog-list-test",
            includeToolsList: true
        )
        let toolsList = try #require(bootstrap.toolsList)
        let names = try toolNamesListedInMCPResponse(toolsList)
        #expect(names == Set(MCPToolProfile.legacyNames))
        #expect(!names.contains("memory_append"))
    }

    @Test(.timeLimit(.minutes(1)))
    func fullProcessToolsListIncludesMemoryAppend() async throws {
        let harness = try MCPServerProcessHarness(
            extraEnvironment: ["WAX_MCP_TOOLS": "full"]
        )
        try harness.start()
        defer { harness.terminateIfNeeded() }

        let bootstrap = try await harness.bootstrap(
            clientName: "wax-mcp-full-catalog-list-test",
            includeToolsList: true
        )
        let toolsList = try #require(bootstrap.toolsList)
        let names = try toolNamesListedInMCPResponse(toolsList)
        #expect(names.contains("remember"))
        #expect(names.contains("memory_append"))
        #expect(names.contains("promote"))
        #expect(names.contains("search"))
    }

    @Test
    func processHarnessUsesShortBrokerSocketPaths() throws {
        let harness = try MCPServerProcessHarness()
        defer { harness.terminateIfNeeded() }

        #expect(harness.brokerSocketPath.utf8.count < 104)
        #expect(harness.brokerSessionRootURL.path.hasPrefix("/tmp/wmh-"))
    }

    @Test(.timeLimit(.minutes(1)))
    func compactToolResponseUsesOneWireContentBlock() async throws {
        let harness = try MCPServerProcessHarness()
        try harness.start()
        defer { harness.terminateIfNeeded() }

        _ = try await harness.bootstrap(clientName: "wax-mcp-compact-wire-response")
        let response = try await harness.callTool(
            id: 2,
            name: "stats",
            arguments: [:],
            timeout: 20
        )
        let data = try #require(response.data(using: .utf8))
        let envelope = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let result = try #require(envelope["result"] as? [String: Any])
        let content = try #require(result["content"] as? [[String: Any]])

        #expect(content.count == 1)
        #expect(content[0]["type"] as? String == "text")
        #expect(result["structuredContent"] == nil)
        _ = try parseToolTextJSON(fromResponseLine: response)
    }

    /// A client that prefers the 2026-07-28 protocol asks `server/discover`
    /// first. The refusal must name the revisions Wax serves, so the client
    /// can fall back to `initialize` on the same connection.
    @Test(.timeLimit(.minutes(1)))
    func statelessClientIsToldToFallBackToInitialize() async throws {
        let harness = try MCPServerProcessHarness()
        try harness.start()
        defer { harness.terminateIfNeeded() }

        try harness.sendJSONLine([
            "jsonrpc": "2.0",
            "id": 1,
            "method": "server/discover",
            "params": [
                "_meta": [
                    "io.modelcontextprotocol/protocolVersion": "2026-07-28",
                    "io.modelcontextprotocol/clientInfo": ["name": "wax-mcp-stateless-client", "version": "1.0"],
                    "io.modelcontextprotocol/clientCapabilities": [String: Any](),
                ] as [String: Any],
            ],
        ])
        let refusal = try await harness.waitForResponseLine(id: 1, timeout: 15)
        let envelope = try #require(
            try JSONSerialization.jsonObject(with: Data(refusal.utf8)) as? [String: Any]
        )
        let error = try #require(envelope["error"] as? [String: Any], "\(refusal)")
        #expect(error["code"] as? Int == -32022)
        let supported = try #require((error["data"] as? [String: Any])?["supported"] as? [String])
        #expect(Set(supported) == Set(Version.handshake))

        let session = try await harness.bootstrap(
            clientName: "wax-mcp-stateless-client",
            initializeID: 2,
            includeToolsList: true,
            toolsListID: 3
        )
        #expect(try toolNamesListedInMCPResponse(#require(session.toolsList)).contains("remember"))
    }

    @Test(.timeLimit(.minutes(1)))
    func brokerBackedSessionsUseHarnessIsolatedSessionRoot() async throws {
        let harness = try MCPServerProcessHarness()
        try harness.start()
        defer { harness.terminateIfNeeded() }

        _ = try await harness.bootstrap(clientName: "wax-mcp-session-root-isolation-test", includeToolsList: true)
        let started = try await harness.callTool(
            id: 3,
            name: "session_start",
            arguments: ["verbosity": "verbose"],
            timeout: 20
        )
        #expect(started.contains("store_path"))
        #expect(started.contains(harness.brokerSessionRootURL.path))
    }

    @Test(.timeLimit(.minutes(1)))
    func brokerBackedRememberRejectsReservedMetadataSessionID() async throws {
        let harness = try MCPServerProcessHarness()
        try harness.start()
        defer { harness.terminateIfNeeded() }

        _ = try await harness.bootstrap(clientName: "wax-mcp-metadata-reserved-test")

        let remember = try await harness.callTool(
            id: 2,
            name: "remember",
            arguments: [
                "content": "invalid reserved metadata key",
                "metadata": ["session_id": "not-a-real-session"],
                "cwd": harness.storeURL.deletingLastPathComponent().path,
            ],
            timeout: 20
        )
        #expect(remember.contains("metadata.session_id"))
        #expect(remember.contains("reserved"))
    }

    @Test(.timeLimit(.minutes(1)))
    func legacyWaxFlushIsRejectedBecauseFlushIsNotPublished() async throws {
        let harness = try MCPServerProcessHarness()
        try harness.start()
        defer { harness.terminateIfNeeded() }

        _ = try await harness.bootstrap(clientName: "wax-mcp-legacy-flush-test")

        let flush = try await harness.callTool(
            id: 2,
            name: "wax_flush",
            arguments: [:],
            timeout: 20
        )
        #expect(flush.contains("Unknown tool"))
    }

    @Test(.timeLimit(.minutes(1)))
    func waxMCPProcessRespondsAfterImmediateEOF() async throws {
        let harness = try MCPServerProcessHarness()
        try harness.start()
        defer { harness.terminateIfNeeded() }

        _ = try await harness.bootstrap(
            clientName: "wax-mcp-eof-test",
            includeToolsList: true
        )
        try harness.closeInput()

        #expect(try await harness.waitForExit(timeout: 15) == EXIT_SUCCESS)
    }

    @Test(.timeLimit(.minutes(1)))
    func waxMCPProcessAnswersUnterminatedFinalRequestAtEOF() async throws {
        try await assertRemembersWrittenThenStdinClosedAreAnswered(count: 1, terminateLastLine: false)
    }

    @Test(.timeLimit(.minutes(1)))
    func waxMCPProcessFinishesInFlightRequestsBeforeEOFTeardown() async throws {
        try await assertRemembersWrittenThenStdinClosedAreAnswered(count: 5, terminateLastLine: true)
    }

    /// A script or hook writes the whole exchange and closes stdin without
    /// waiting for any response. Every remember must still be answered and
    /// committed before the process tears its session down and exits.
    private func assertRemembersWrittenThenStdinClosedAreAnswered(
        count: Int,
        terminateLastLine: Bool
    ) async throws {
        let harness = try MCPServerProcessHarness()
        try harness.start()
        defer { harness.terminateIfNeeded() }

        try harness.sendJSONLine([
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": [
                "protocolVersion": "2024-11-05",
                "capabilities": [:],
                "clientInfo": ["name": "wax-mcp-eof-script", "version": "1.0"],
            ],
        ])
        try harness.sendJSONLine(["jsonrpc": "2.0", "method": "notifications/initialized", "params": [:]])
        let ids: [Int] = (0..<count).map { 2 + $0 }
        let markers: [String] = ids.map { _ in "waxmcp-eof-\(UUID().uuidString)" }
        for (index, id) in ids.enumerated() {
            let remember: [String: Any] = [
                "jsonrpc": "2.0",
                "id": id,
                "method": "tools/call",
                "params": [
                    "name": "remember",
                    "arguments": [
                        "content": markers[index],
                        "memory_type": "fact",
                        "cwd": harness.storeURL.deletingLastPathComponent().path,
                    ],
                ],
            ]
            if index == ids.count - 1, !terminateLastLine {
                try harness.sendUnterminatedJSON(remember)
            } else {
                try harness.sendJSONLine(remember)
            }
        }
        try harness.closeInput()

        for id in ids {
            let response = try await harness.waitForResponseLine(id: id, timeout: 30)
            let rememberJSON = try parseToolTextJSON(fromResponseLine: response)
            #expect((rememberJSON["status"] as? String) == "ok", "remember id \(id): \(response)")
        }
        #expect(try await harness.waitForExit(timeout: 15) == EXIT_SUCCESS)
        try harness.shutdownBrokerIfRunning()

        var config = OrchestratorConfig.default
        config.enableVectorSearch = false
        let reopened = try await MemoryOrchestrator(at: harness.storeURL, config: config)
        defer { Task { try? await reopened.close() } }
        for marker in markers {
            let context = try await reopened.recall(query: marker)
            #expect(context.items.contains { $0.text.contains(marker) }, "\(marker) was not committed")
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func waxMCPProcessPersistsCommittedWritesBeforeSIGTERM() async throws {
        let harness = try MCPServerProcessHarness()
        try harness.start()
        defer { harness.terminateIfNeeded() }

        _ = try await harness.bootstrap(clientName: "wax-mcp-sigterm-test")

        let marker = "waxmcp-sigterm-\(UUID().uuidString)"
        let remember = try await harness.callTool(
            id: 2,
            name: "remember",
            arguments: [
                "content": marker,
                "memory_type": "fact",
                "cwd": harness.storeURL.deletingLastPathComponent().path,
            ]
        )
        let rememberJSON = try parseToolTextJSON(fromResponseLine: remember)
        #expect((rememberJSON["status"] as? String) == "ok")

        try harness.closeInput()
        #expect(try await harness.waitForExit() == EXIT_SUCCESS)
        try harness.shutdownBrokerIfRunning()

        var config = OrchestratorConfig.default
        config.enableVectorSearch = false
        let reopened = try await MemoryOrchestrator(at: harness.storeURL, config: config)
        defer { Task { try? await reopened.close() } }
        let context = try await reopened.recall(query: marker)
        #expect(context.items.contains { $0.text.contains(marker) })
    }
}

private func toolNamesListedInMCPResponse(_ line: String) throws -> Set<String> {
    let data = try #require(line.data(using: .utf8))
    let envelope = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let result = try #require(envelope["result"] as? [String: Any])
    let tools = try #require(result["tools"] as? [[String: Any]])
    return Set(tools.compactMap { $0["name"] as? String })
}
#endif
