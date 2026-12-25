#if MCPServer
import Foundation
import MCP
import Testing
@testable import Wax
@testable import wax_mcp
@testable import WaxBroker

@Suite struct MCPHostProvenanceTests {
    @Test func rememberGetsHostFromClientIdentity() {
        let key = "host-provenance-\(UUID().uuidString)"
        let hint = MCPClientSessionHint(
            connectionKey: key,
            context: MCPConnectionContext(
                transportKey: key,
                clientIdentity: MCPClientIdentity(name: "claude-code", version: "2.1.0")
            )
        )
        var arguments: [String: Value] = ["content": .string("x")]
        WaxMCPTools.injectClientHostIfNeeded(name: "remember", arguments: &arguments, sessionHint: hint)
        #expect(arguments["host"] == .string("claude-code"))
    }

    @Test func initializeIdentityRecordedAfterHintCreationStillApplies() {
        let key = "host-provenance-late-\(UUID().uuidString)"
        defer { MCPHTTPConnectionContextRegistry.shared.remove(sessionID: key) }
        let hint = MCPClientSessionHint(connectionKey: key, context: MCPConnectionContext(transportKey: key))
        MCPHTTPConnectionContextRegistry.shared.updateClientIdentity(
            sessionID: key,
            identity: MCPClientIdentity(name: "codex-mcp-client", version: "1")
        )
        var arguments: [String: Value] = ["content": .string("x")]
        WaxMCPTools.injectClientHostIfNeeded(name: "memory_append", arguments: &arguments, sessionHint: hint)
        #expect(arguments["host"] == .string("codex"))
    }

    @Test func explicitHostAndNonRememberCommandsAreLeftAlone() {
        let key = "host-provenance-explicit-\(UUID().uuidString)"
        let hint = MCPClientSessionHint(
            connectionKey: key,
            context: MCPConnectionContext(
                transportKey: key,
                clientIdentity: MCPClientIdentity(name: "cursor-vscode")
            )
        )
        var explicit: [String: Value] = ["content": .string("x"), "host": .string("my-agent")]
        WaxMCPTools.injectClientHostIfNeeded(name: "remember", arguments: &explicit, sessionHint: hint)
        #expect(explicit["host"] == .string("my-agent"))

        var recall: [String: Value] = ["query": .string("x")]
        WaxMCPTools.injectClientHostIfNeeded(name: "recall", arguments: &recall, sessionHint: hint)
        #expect(recall["host"] == nil)
    }

    @Test func recallSchemaAdvertisesIndexIDsAndFile() throws {
        let recall = try #require(ToolSchemas.tools(structuredMemoryEnabled: true, profile: .daily).first { $0.name == "recall" })
        let schema = try #require(recall.inputSchema.objectValue)
        let properties = try #require(schema["properties"]?.objectValue)
        #expect(properties["format"] != nil)
        #expect(properties["ids"] != nil)
        #expect(properties["file"] != nil)
        #expect(schema["required"]?.arrayValue?.isEmpty == true)
        #expect(MCPToolProfile.dailyNames.contains("memory_get") == false)
    }

    @Test func dailyInstructionsTeachIndexAndFiles() {
        let daily = MCPAgentInstructions.text(version: "9.9.9", profile: .daily)
        #expect(daily.contains("format=index"))
        #expect(daily.contains("ids=[...]"))
        #expect(daily.contains("files=[paths]"))
        #expect(!daily.contains("memory_get"))
    }
}
#endif
