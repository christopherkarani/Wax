import Foundation
import Testing
@testable import Wax
@testable import WaxBroker
@testable import WaxCore
@testable import wax_cli

@Suite("MCPFileContextHook")
struct MCPFileContextHookTests {
    @Test func readEventTakesFilePathAndCwdFromReadOnly() throws {
        let read = Data(#"{"hook_event_name":"PreToolUse","tool_name":"Read","cwd":"/r","tool_input":{"file_path":"/r/Sources/A.swift"}}"#.utf8)
        #expect(MCPFileContextHook.readEvent(from: read) == .init(filePath: "/r/Sources/A.swift", cwd: "/r"))

        let bash = Data(#"{"tool_name":"Bash","tool_input":{"command":"ls"}}"#.utf8)
        #expect(MCPFileContextHook.readEvent(from: bash) == nil)

        let empty = Data(#"{"tool_name":"Read","tool_input":{"file_path":"  "}}"#.utf8)
        #expect(MCPFileContextHook.readEvent(from: empty) == nil)
        #expect(MCPFileContextHook.readEvent(from: Data("not json".utf8)) == nil)
    }

    @Test func renderEmitsPreToolUseAdditionalContextWithoutDecision() throws {
        let payload: [String: AgentBrokerValue] = [
            "file": .string("Sources/A.swift"),
            "total_matches": .int(5),
            "results": .array([
                .object(["id": .string("durable:1"), "line": .string("durable:1 · fact · 2d · codex · A is keyed on B")]),
                .object(["id": .string("durable:2"), "line": .string("durable:2 · decision · today · claude-code · Keep A small")]),
            ]),
        ]
        let json = MCPFileContextHook.render(payload: payload)
        let object = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let output = try #require(object["hookSpecificOutput"] as? [String: Any])
        #expect(output["hookEventName"] as? String == "PreToolUse")
        #expect(output["permissionDecision"] == nil)
        let context = try #require(output["additionalContext"] as? String)
        #expect(context.contains("Sources/A.swift"))
        #expect(context.contains("- durable:1 · fact · 2d · codex · A is keyed on B"))
        #expect(context.contains("- durable:2 · decision"))
        #expect(context.contains("3 more"))
    }

    @Test func renderIsEmptyWithoutHits() {
        #expect(MCPFileContextHook.render(payload: ["results": .array([])]).isEmpty)
        #expect(MCPFileContextHook.render(payload: [:]).isEmpty)
    }

    @Test func runAsksBrokerForIndexLinesAboutTheFile() throws {
        let configuration = AgentBrokerConfiguration(
            brokerExecutablePath: "/nonexistent/wax-cli",
            storePath: "/tmp/wax-file-context/store.wax",
            sessionRootPath: "/tmp/wax-file-context/sessions",
            socketPath: "/tmp/wax-file-context/missing.sock",
            embedderChoice: "minilm",
            noEmbedder: true,
            requireVector: false,
            embedderTuning: CommandLineEmbedderRuntimeTuning()
        )
        let seen = RequestBox()
        let stdout = MCPFileContextHook.run(
            MCPFileContextHook.Request(
                host: "claude",
                stdin: Data(#"{"tool_name":"Read","cwd":"/r","tool_input":{"file_path":"/r/Sources/A.swift"}}"#.utf8),
                storePath: configuration.storePath,
                noEmbedder: true,
                embedderChoice: "minilm",
                configuration: configuration,
                probe: { request, _, _ in
                    seen.set(request)
                    return AgentBrokerResponse.success(
                        id: request.id,
                        payload: .object([
                            "file": .string("Sources/A.swift"),
                            "results": .array([
                                .object(["id": .string("durable:1"), "line": .string("durable:1 · fact · today · codex · A")]),
                            ]),
                        ]),
                        shouldExit: false
                    )
                }
            )
        )
        let request = try #require(seen.get())
        #expect(request.command == "recall")
        #expect(request.arguments["file"]?.stringValue == "/r/Sources/A.swift")
        #expect(request.arguments["cwd"]?.stringValue == "/r")
        #expect(request.arguments["format"]?.stringValue == "index")
        #expect(request.arguments["limit"]?.intValue == Int64(MCPFileContextHook.defaultLimit))
        #expect(stdout.contains("PreToolUse"))
        #expect(stdout.contains("durable:1"))
    }

    @Test func runIsSilentForOtherHostsAndBrokerFailures() {
        let stdin = Data(#"{"tool_name":"Read","tool_input":{"file_path":"/r/A.swift"}}"#.utf8)
        let configuration = AgentBrokerConfiguration(
            brokerExecutablePath: "/nonexistent/wax-cli",
            storePath: "/tmp/wax-file-context/store.wax",
            sessionRootPath: "/tmp/wax-file-context/sessions",
            socketPath: "/tmp/wax-file-context/missing.sock",
            embedderChoice: "minilm",
            noEmbedder: true,
            requireVector: false,
            embedderTuning: CommandLineEmbedderRuntimeTuning()
        )
        let codex = MCPFileContextHook.run(.init(
            host: "codex", stdin: stdin, storePath: "", noEmbedder: true, embedderChoice: "minilm",
            configuration: configuration, probe: { _, _, _ in Issue.record("codex must not probe"); return nil }
        ))
        #expect(codex.isEmpty)
        let down = MCPFileContextHook.run(.init(
            host: "claude", stdin: stdin, storePath: "", noEmbedder: true, embedderChoice: "minilm",
            configuration: configuration, probe: { _, _, _ in nil }
        ))
        #expect(down.isEmpty)
    }

    @Test func installerWiresReadHookOnlyForClaudeWhenAsked() throws {
        let wrapper = "/tmp/wax-cli"
        let policy = HostHookInstallPolicy(enableFileContext: true)
        let claude = try HostHookInstaller.desiredEntries(host: .claude, wrapperPath: wrapper, policy: policy)
        let entry = try #require(claude.first { $0.role == .fileContext })
        #expect(entry.eventName == "PreToolUse")
        #expect(entry.matcher == "Read")
        #expect(entry.command.contains("--role file-context"))
        #expect(entry.timeoutSeconds == HostHookInstallPolicy.fileContextTimeoutSeconds)

        let codex = try HostHookInstaller.desiredEntries(host: .codex, wrapperPath: wrapper, policy: policy)
        #expect(codex.contains { $0.role == .fileContext } == false)
        let off = try HostHookInstaller.desiredEntries(host: .claude, wrapperPath: wrapper)
        #expect(off.contains { $0.role == .fileContext } == false)
    }

    @Test func wireHooksParsesFileContextFlag() throws {
        let command = try WaxCLI.MCP.WireHooks.parse([
            "--host", "claude", "--config", "/tmp/settings.json", "--with-file-context",
        ])
        #expect(command.withFileContext)
    }
}

private final class RequestBox: @unchecked Sendable {
    private let lock = NSLock()
    private var request: AgentBrokerRequest?

    func set(_ value: AgentBrokerRequest) {
        lock.lock()
        defer { lock.unlock() }
        request = value
    }

    func get() -> AgentBrokerRequest? {
        lock.lock()
        defer { lock.unlock() }
        return request
    }
}
