import Foundation
import Testing
@testable import Wax
@testable import wax_cli

/// Records handoff sink calls without a broker.
private final class SinkRecorder: @unchecked Sendable {
    struct Call: Equatable {
        var content: String
        var project: String?
        var metadata: [String: String]
    }

    private let lock = NSLock()
    private var storage: [Call] = []
    private let succeeds: Bool

    init(succeeds: Bool = true) {
        self.succeeds = succeeds
    }

    var calls: [Call] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    var sink: HostHookHandoffSink {
        HostHookHandoffSink { [self] content, project, metadata in
            lock.lock()
            storage.append(Call(content: content, project: project, metadata: metadata))
            lock.unlock()
            return succeeds
        }
    }
}

private func withSpool(_ body: (URL, HostHookSpool) throws -> Void) rethrows {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("wax-hook-capture-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let storePath = root.appendingPathComponent("memory.wax").path
    try body(root, HostHookSpool(storePath: storePath))
}

private func payload(_ json: String) -> HostHookCapturePayload {
    HostHookCapturePayload.parse(Data(json.utf8))
}

@Suite("HostHookCapture")
struct HostHookCaptureTests {
    @Test func parsesClaudeHookFields() {
        let post = payload("""
        {"hook_event_name":"PostToolUse","session_id":"s-1","cwd":"/repo",
         "tool_name":"Edit","tool_input":{"file_path":"/repo/Sources/A.swift","old_string":"a"}}
        """)
        #expect(post.eventName == "PostToolUse")
        #expect(post.conversationID == "s-1")
        #expect(post.toolName == "Edit")
        #expect(post.filePath == "/repo/Sources/A.swift")

        let bash = payload(#"{"hook_event_name":"PostToolUse","session_id":"s-1","tool_name":"Bash","tool_input":{"command":"swift test"}}"#)
        #expect(bash.command == "swift test")

        let stop = payload(#"{"hook_event_name":"Stop","session_id":"s-1","last_assistant_message":"Done."}"#)
        #expect(stop.lastAssistantMessage == "Done.")

        let compact = payload(#"{"hook_event_name":"PostCompact","session_id":"s-1","trigger":"auto","compact_summary":"We fixed X."}"#)
        #expect(compact.compactSummary == "We fixed X.")
        #expect(compact.trigger == "auto")

        let end = payload(#"{"hook_event_name":"SessionEnd","session_id":"s-1","reason":"clear"}"#)
        #expect(end.reason == "clear")

        #expect(payload("not json") == HostHookCapturePayload())
    }

    @Test func spoolFileNamesAreSafe() {
        #expect(HostHookSpool.safeComponent("abc-123_X.y") == "abc-123_X.y")
        let hashed = HostHookSpool.safeComponent("../../etc/passwd")
        #expect(hashed.hasPrefix("h"))
        #expect(!hashed.contains("/"))
        #expect(HostHookSpool.safeComponent(".hidden").hasPrefix("h"))
    }

    @Test func toolUseAndStopAreSpooledWithoutBrokerCalls() {
        withSpool { _, spool in
            let recorder = SinkRecorder()
            for json in [
                #"{"hook_event_name":"PostToolUse","session_id":"s-1","cwd":"/repo","tool_name":"Edit","tool_input":{"file_path":"/repo/a.swift"}}"#,
                #"{"hook_event_name":"PostToolUse","session_id":"s-1","cwd":"/repo","tool_name":"Read","tool_input":{"file_path":"/repo/b.swift"}}"#,
                #"{"hook_event_name":"PostToolUse","session_id":"s-1","cwd":"/repo","tool_name":"Bash","tool_input":{"command":"export GITHUB_TOKEN=abc123 && swift test"}}"#,
                #"{"hook_event_name":"Stop","session_id":"s-1","cwd":"/repo","last_assistant_message":"Fixed it. <private>my salary is 1</private>Tests pass."}"#,
            ] {
                HostHookCaptureRunner.capture(host: "claude", payload: payload(json), spool: spool, sink: recorder.sink)
            }
            #expect(recorder.calls.isEmpty)
            let entries = spool.read(host: "claude", conversationID: "s-1")
            #expect(entries.map(\.kind) == [.tool, .tool, .stop])
            #expect(entries[0].path == "/repo/a.swift")
            #expect(entries[1].command?.contains("abc123") == false)
            #expect(entries[1].command?.contains("GITHUB_TOKEN=[redacted]") == true)
            #expect(entries[2].text == "Fixed it. Tests pass.")
        }
    }

    @Test func missingSessionIDCapturesNothing() {
        withSpool { root, spool in
            let recorder = SinkRecorder()
            HostHookCaptureRunner.capture(
                host: "claude",
                payload: payload(#"{"hook_event_name":"Stop","last_assistant_message":"hi"}"#),
                spool: spool,
                sink: recorder.sink
            )
            #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("hook-spool").path) == false)
        }
    }

    @Test func postCompactWritesHandoffAndKeepsSpool() {
        withSpool { _, spool in
            let recorder = SinkRecorder()
            HostHookCaptureRunner.capture(
                host: "claude",
                payload: payload(#"{"hook_event_name":"PostToolUse","session_id":"s-2","cwd":"/repo","tool_name":"Write","tool_input":{"file_path":"/repo/new.swift"}}"#),
                spool: spool,
                sink: recorder.sink
            )
            HostHookCaptureRunner.capture(
                host: "claude",
                payload: payload(#"{"hook_event_name":"PostCompact","session_id":"s-2","cwd":"/repo","trigger":"auto","compact_summary":"Built the spool."}"#),
                spool: spool,
                sink: recorder.sink
            )
            let call = recorder.calls.first
            #expect(recorder.calls.count == 1)
            #expect(call?.content.contains("context compacted (auto)") == true)
            #expect(call?.content.contains("Built the spool.") == true)
            #expect(call?.content.contains("new.swift") == true)
            #expect(call?.metadata["wax.host"] == "claude-code")
            #expect(call?.metadata["wax.capture"] == "hook")
            #expect(call?.metadata["wax.host_session"] == "s-2")
            #expect(spool.read(host: "claude", conversationID: "s-2").count == 2)
        }
    }

    @Test func sessionEndFlushesHandoffThenRemovesSpool() {
        withSpool { _, spool in
            let recorder = SinkRecorder()
            HostHookCaptureRunner.capture(
                host: "claude",
                payload: payload(#"{"hook_event_name":"Stop","session_id":"s-3","cwd":"/repo","last_assistant_message":"Shipped."}"#),
                spool: spool,
                sink: recorder.sink
            )
            let wrote = HostHookCaptureRunner.flushOnSessionEnd(
                host: "claude",
                payload: payload(#"{"hook_event_name":"SessionEnd","session_id":"s-3","cwd":"/repo","reason":"prompt_input_exit"}"#),
                spool: spool,
                sink: recorder.sink
            )
            #expect(wrote)
            #expect(recorder.calls.count == 1)
            #expect(recorder.calls.first?.content.contains("session ended (prompt_input_exit)") == true)
            #expect(recorder.calls.first?.content.contains("Shipped.") == true)
            #expect(spool.read(host: "claude", conversationID: "s-3").isEmpty)
        }
    }

    @Test func sessionEndKeepsSpoolWhenBrokerIsDown() {
        withSpool { _, spool in
            let recorder = SinkRecorder(succeeds: false)
            HostHookCaptureRunner.capture(
                host: "claude",
                payload: payload(#"{"hook_event_name":"Stop","session_id":"s-4","cwd":"/repo","last_assistant_message":"Half done."}"#),
                spool: spool,
                sink: recorder.sink
            )
            let wrote = HostHookCaptureRunner.flushOnSessionEnd(
                host: "claude",
                payload: payload(#"{"hook_event_name":"SessionEnd","session_id":"s-4","cwd":"/repo"}"#),
                spool: spool,
                sink: recorder.sink
            )
            #expect(wrote == false)
            #expect(spool.read(host: "claude", conversationID: "s-4").count == 1)
        }
    }

    @Test func abandonedSpoolsAreFlushedOnLaterStop() throws {
        try withSpool { _, spool in
            let recorder = SinkRecorder()
            HostHookCaptureRunner.capture(
                host: "claude",
                payload: payload(#"{"hook_event_name":"Stop","session_id":"old","cwd":"/repo","last_assistant_message":"Crashed mid-way."}"#),
                spool: spool,
                sink: recorder.sink
            )
            let oldURL = spool.fileURL(host: "claude", conversationID: "old")
            let longAgo = Date().addingTimeInterval(-2 * HostHookCaptureRunner.abandonedAfterSeconds)
            try FileManager.default.setAttributes([.modificationDate: longAgo], ofItemAtPath: oldURL.path)

            HostHookCaptureRunner.capture(
                host: "claude",
                payload: payload(#"{"hook_event_name":"Stop","session_id":"new","cwd":"/repo","last_assistant_message":"Hello again."}"#),
                spool: spool,
                sink: recorder.sink
            )
            #expect(recorder.calls.count == 1)
            #expect(recorder.calls.first?.content.contains("without a clean exit") == true)
            #expect(recorder.calls.first?.content.contains("Crashed mid-way.") == true)
            #expect(FileManager.default.fileExists(atPath: oldURL.path) == false)
            #expect(spool.read(host: "claude", conversationID: "new").count == 1)
        }
    }

    @Test func handoffIsBoundedAndUsesRelativePaths() throws {
        var entries: [HostHookSpoolEntry] = []
        for index in 0..<40 {
            entries.append(HostHookSpoolEntry(kind: .tool, tool: "Edit", path: "/repo/f\(index).swift", atMs: 1))
            entries.append(HostHookSpoolEntry(kind: .tool, tool: "Bash", command: "cmd \(index)", atMs: 1))
        }
        entries.append(HostHookSpoolEntry(kind: .stop, text: String(repeating: "x", count: 10_000), atMs: 2))
        let content = try #require(HostHookHandoffBuilder.build(
            entries: entries,
            host: "claude",
            cwd: "/repo",
            trigger: .sessionEnd(reason: "")
        ))
        #expect(content.utf8.count <= HostHookHandoffBuilder.maxBytes)
        #expect(content.contains("Files changed (40)"))
        #expect(content.contains("(+15 more)"))
        #expect(content.contains("f39.swift"))
        #expect(!content.contains("/repo/f39.swift"))
        #expect(content.contains("`cmd 39`"))
        #expect(!content.contains("`cmd 0`"))
    }

    @Test func handoffKeepsAllFilesButOnlyCommandsSinceCompaction() throws {
        let entries = [
            HostHookSpoolEntry(kind: .tool, tool: "Edit", path: "/repo/before.swift", atMs: 1),
            HostHookSpoolEntry(kind: .tool, tool: "Bash", command: "old-cmd", atMs: 1),
            HostHookSpoolEntry(kind: .compact, text: "Summary so far.", atMs: 2),
            HostHookSpoolEntry(kind: .tool, tool: "Edit", path: "/repo/after.swift", atMs: 3),
            HostHookSpoolEntry(kind: .tool, tool: "Bash", command: "new-cmd", atMs: 3),
        ]
        let content = try #require(HostHookHandoffBuilder.build(
            entries: entries,
            host: "claude",
            cwd: "/repo",
            trigger: .sessionEnd(reason: "other")
        ))
        #expect(content.contains("after.swift"))
        #expect(content.contains("before.swift"))
        #expect(content.contains("`new-cmd`"))
        #expect(!content.contains("old-cmd"))
        #expect(content.contains("Summary so far."))
    }

    @Test func emptySpoolBuildsNoHandoff() {
        #expect(HostHookHandoffBuilder.build(entries: [], host: "claude", cwd: "", trigger: .abandoned) == nil)
    }

    @Test func runHookCaptureRoleNeverWritesOutput() {
        withSpool { root, _ in
            let recorder = SinkRecorder()
            let outcome = MCPRunHookRunner.run(
                host: "claude",
                role: "capture",
                stdin: Data(#"{"hook_event_name":"Stop","session_id":"s-5","cwd":"/repo","last_assistant_message":"ok"}"#.utf8),
                storePath: root.appendingPathComponent("memory.wax").path,
                noEmbedder: true,
                handoffSink: recorder.sink
            )
            #expect(outcome.exitCode == 0)
            #expect(outcome.stdout.isEmpty)
            #expect(outcome.stderr.isEmpty)
            let spool = HostHookSpool(storePath: root.appendingPathComponent("memory.wax").path)
            #expect(spool.read(host: "claude", conversationID: "s-5").count == 1)
        }
    }

    @Test func checkpointOnClearWritesHandoffButKeepsSession() {
        withSpool { root, _ in
            let recorder = SinkRecorder()
            let storePath = root.appendingPathComponent("memory.wax").path
            _ = MCPRunHookRunner.run(
                host: "claude",
                role: "capture",
                stdin: Data(#"{"hook_event_name":"Stop","session_id":"s-6","cwd":"/repo","last_assistant_message":"Before clear."}"#.utf8),
                storePath: storePath,
                noEmbedder: true,
                handoffSink: recorder.sink
            )
            let outcome = MCPRunHookRunner.run(
                host: "claude",
                role: "checkpoint",
                stdin: Data(#"{"hook_event_name":"SessionEnd","session_id":"s-6","cwd":"/repo","reason":"clear"}"#.utf8),
                storePath: storePath,
                noEmbedder: true,
                handoffSink: recorder.sink
            )
            #expect(outcome.exitCode == 0)
            #expect(outcome.stdout.contains("session_kept"))
            #expect(outcome.stdout.contains("handoff_written"))
            #expect(recorder.calls.count == 1)
            #expect(recorder.calls.first?.content.contains("Before clear.") == true)
        }
    }

    @Test func checkpointWithoutSpoolStillSkipsCleanly() {
        withSpool { root, _ in
            let recorder = SinkRecorder()
            let outcome = MCPRunHookRunner.run(
                host: "claude",
                role: "checkpoint",
                stdin: Data(#"{"hook_event_name":"SessionEnd","session_id":"nothing","cwd":"/tmp"}"#.utf8),
                storePath: root.appendingPathComponent("missing.wax").path,
                noEmbedder: true,
                handoffSink: recorder.sink
            )
            #expect(outcome.exitCode == 0)
            #expect(outcome.stdout.contains("no_bound_session"))
            #expect(recorder.calls.isEmpty)
        }
    }
}
