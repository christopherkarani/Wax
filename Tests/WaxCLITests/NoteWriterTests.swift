import Foundation
import Testing
@testable import Wax
@testable import wax_cli

private func line(_ object: [String: Any]) -> String {
    let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    return String(decoding: data, as: UTF8.self)
}

private let sessionID = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
private let cwd = "/Users/dev/acme"

private func transcript() -> Data {
    let lines: [[String: Any]] = [
        ["type": "summary", "summary": "Fix flaky login test"],
        ["type": "user", "sessionId": sessionID, "cwd": cwd, "gitBranch": "fix/login",
         "message": ["role": "user", "content": "The login test fails on CI, fix it"]],
        ["type": "assistant", "sessionId": sessionID, "cwd": cwd,
         "message": ["role": "assistant", "content": [
             ["type": "text", "text": "Running the test."],
             ["type": "tool_use", "id": "t1", "name": "Bash", "input": ["command": "swift test --filter LoginTests"]],
             ["type": "tool_use", "id": "t2", "name": "Read", "input": ["file_path": "/Users/dev/acme/Sources/Login.swift"]],
         ]]],
        ["type": "user", "sessionId": sessionID, "cwd": cwd,
         "message": ["role": "user", "content": [
             ["type": "tool_result", "tool_use_id": "t1", "is_error": true,
              "content": "error: LoginTests timed out waiting for keychain API_TOKEN=supersecret123"],
             ["type": "tool_result", "tool_use_id": "t2", "content": "file body that should not appear"],
         ]]],
        ["type": "assistant", "sessionId": sessionID, "cwd": cwd,
         "message": ["role": "assistant", "content": [
             ["type": "tool_use", "id": "t3", "name": "Edit", "input": ["file_path": "/Users/dev/acme/Sources/Login.swift"]],
         ]]],
        ["type": "user", "sessionId": sessionID, "cwd": cwd,
         "message": ["role": "user", "content": [
             ["type": "tool_result", "tool_use_id": "t3", "content": "edited file echo"],
         ]]],
        ["type": "assistant", "isSidechain": true, "sessionId": sessionID, "cwd": cwd,
         "message": ["role": "assistant", "content": [["type": "text", "text": "subagent chatter"]]]],
        ["type": "assistant", "sessionId": sessionID, "cwd": cwd,
         "message": ["role": "assistant", "content": [
             ["type": "text", "text": "Fixed: CI has no keychain, so LoginTests now uses InMemoryTokenStore."],
         ]]],
    ]
    return Data((lines.map(line).joined(separator: "\n") + "\n").utf8)
}

private struct FakeBackend: NoteWriterBackend {
    var kind: String { "fake" }
    var model: String { "m1" }
    var maxDigestCharacters: Int = 10_000
    var reply: String
    var fail = false

    func complete(system: String, user: String) async throws -> NoteWriterCompletion {
        if fail { throw NoteWriterBackendError.failed("boom") }
        return NoteWriterCompletion(text: reply, inputTokens: 120, outputTokens: 30, costUSD: 0.001)
    }
}

private actor Recorder {
    var calls: [[String: AgentBrokerValue]] = []
    func record(_ arguments: [String: AgentBrokerValue]) -> String {
        calls.append(arguments)
        return "durable:\(calls.count)"
    }
}

@Suite("NoteWriter")
struct NoteWriterTests {
    @Test func transcriptDigestKeepsPromptsErrorsAndConclusions() throws {
        let digest = try #require(NoteWriterDigestBuilder.fromClaudeTranscript(data: transcript(), fallbackSessionID: "x"))
        #expect(digest.sessionID == sessionID)
        #expect(digest.title == "Fix flaky login test")
        #expect(digest.changedFiles == ["Sources/Login.swift"])
        let text = digest.render(maxCharacters: 10_000)
        #expect(text.contains("USER: The login test fails on CI, fix it"))
        #expect(text.contains("TOOL Bash: swift test --filter LoginTests"))
        #expect(text.contains("ERROR (Bash): error: LoginTests timed out"))
        #expect(text.contains("TOOL Read Sources/Login.swift"))
        #expect(text.contains("InMemoryTokenStore"))
        #expect(!text.contains("supersecret123"))
        #expect(!text.contains("file body that should not appear"))
        #expect(!text.contains("edited file echo"))
        #expect(!text.contains("subagent chatter"))
    }

    @Test func renderTrimsOldestActivityButKeepsFirstRequest() {
        let digest = NoteWriterDigest(
            sessionID: "s", host: "claude", cwd: "", gitBranch: "", title: "",
            lines: ["USER: first request"] + (0..<200).map { "TOOL Bash: step \($0)" } + ["ASSISTANT: final answer"],
            changedFiles: []
        )
        let text = digest.render(maxCharacters: 600)
        #expect(text.count <= 700)
        #expect(text.contains("USER: first request"))
        #expect(text.contains("ASSISTANT: final answer"))
        #expect(text.contains("earlier activity omitted"))
        #expect(!text.contains("step 0\n"))
    }

    @Test func spoolDigestWorksForAnyHost() throws {
        let entries = [
            HostHookSpoolEntry(kind: .tool, tool: "Edit", path: "/w/app/a.ts", cwd: "/w/app", atMs: 1),
            HostHookSpoolEntry(kind: .tool, tool: "Bash", command: "npm test", cwd: "/w/app", atMs: 2),
            HostHookSpoolEntry(kind: .stop, text: "Done, tests pass.", cwd: "/w/app", atMs: 3),
        ]
        let digest = try #require(NoteWriterDigestBuilder.fromSpool(entries: entries, host: "cursor", sessionID: "c1"))
        #expect(digest.host == "cursor")
        #expect(digest.lines == ["TOOL Edit a.ts", "TOOL Bash: npm test", "ASSISTANT: Done, tests pass."])
        #expect(digest.changedFiles == ["a.ts"])
    }

    @Test func parserAcceptsFencesAndDropsBadNotes() throws {
        let reply = """
        Here you go:
        ```json
        {"notes":[
          {"type":"lesson","text":"CI has no keychain: LoginTests must use InMemoryTokenStore.","files":["Sources/Login.swift"]},
          {"type":"progress","text":"Edited Login.swift today."},
          {"type":"fact","text":"short"},
          {"type":"LESSON","text":"CI has no keychain: LoginTests must use InMemoryTokenStore."}
        ]}
        ```
        """
        let notes = try #require(NoteWriterPrompt.parse(reply))
        #expect(notes == [WrittenNote(
            type: "lesson",
            text: "CI has no keychain: LoginTests must use InMemoryTokenStore.",
            files: ["Sources/Login.swift"]
        )])
        #expect(NoteWriterPrompt.parse(#"{"notes":[]}"#) == [])
        #expect(NoteWriterPrompt.parse("no json here") == nil)
    }

    @Test func runWritesTypedNotesWithProvenance() async throws {
        let digest = try #require(NoteWriterDigestBuilder.fromClaudeTranscript(data: transcript(), fallbackSessionID: "x"))
        let backend = FakeBackend(reply: #"{"notes":[{"type":"lesson","text":"CI has no keychain, so LoginTests use InMemoryTokenStore.","files":["Sources/Login.swift"]},{"type":"decision","text":"Tests never touch the real keychain; inject a token store instead."}]}"#)
        let recorder = Recorder()
        let report = await NoteWriter.run(
            digest: digest, source: "t.jsonl", backend: backend, project: "acme",
            remember: { await recorder.record($0) }
        )
        #expect(report.error == nil)
        #expect(report.notes.count == 2)
        #expect(report.writtenIDs == ["durable:1", "durable:2"])
        #expect(report.costUSD == 0.001)
        let calls = await recorder.calls
        #expect(calls[0]["memory_type"] == .string("lesson"))
        #expect(calls[1]["memory_type"] == .string("decision"))
        #expect(calls[0]["project"] == .string("acme"))
        guard case .object(let metadata)? = calls[0]["metadata"] else {
            Issue.record("missing metadata")
            return
        }
        #expect(metadata["wax.capture"] == .string("llm"))
        #expect(metadata["wax.note_writer"] == .string("fake:m1"))
        #expect(metadata["wax.host"] == .string("claude-code"))
        #expect(metadata["wax.files"] == .string("Sources/Login.swift"))
        #expect(metadata["wax.host_session"] == .string(sessionID))
    }

    @Test func runReportsBackendFailureAndUnparseableReplyWithoutWriting() async throws {
        let digest = try #require(NoteWriterDigestBuilder.fromClaudeTranscript(data: transcript(), fallbackSessionID: "x"))
        let recorder = Recorder()
        let failed = await NoteWriter.run(
            digest: digest, source: "t", backend: FakeBackend(reply: "", fail: true), project: nil,
            remember: { await recorder.record($0) }
        )
        #expect(failed.error == "boom")
        let garbled = await NoteWriter.run(
            digest: digest, source: "t", backend: FakeBackend(reply: "I cannot help"), project: nil,
            remember: { await recorder.record($0) }
        )
        #expect(garbled.error == "unparseable reply")
        #expect(await recorder.calls.isEmpty)
    }

    @Test func claudeCLIOutputParsesCostAndUsage() throws {
        let stdout = #"{"type":"result","is_error":false,"result":"{\"notes\":[]}","total_cost_usd":0.0042,"usage":{"input_tokens":10,"cache_read_input_tokens":2000,"cache_creation_input_tokens":0,"output_tokens":15}}"#
        let completion = try ClaudeCLINoteWriterBackend.parse(stdout: stdout, stderr: "", status: 0)
        #expect(completion.text == #"{"notes":[]}"#)
        #expect(completion.inputTokens == 2010)
        #expect(completion.outputTokens == 15)
        #expect(completion.costUSD == 0.0042)
        #expect(throws: NoteWriterBackendError.self) {
            try ClaudeCLINoteWriterBackend.parse(stdout: "", stderr: "not logged in", status: 1)
        }
    }

    @Test func claudeCLIRunsWithoutToolsHooksOrMCP() {
        let args = ClaudeCLINoteWriterBackend(model: "haiku").arguments(system: "S")
        #expect(args.contains("--strict-mcp-config"))
        #expect(args.contains(#"{"disableAllHooks":true}"#))
        #expect(args.firstIndex(of: "--tools").map { args[$0 + 1] } == "")
        #expect(args.firstIndex(of: "--model").map { args[$0 + 1] } == "haiku")
    }

    @Test func openAICompatibleReplyParses() throws {
        let body = #"{"choices":[{"message":{"role":"assistant","content":"{\"notes\":[]}"}}],"usage":{"prompt_tokens":900,"completion_tokens":12}}"#
        let completion = try OpenAICompatibleNoteWriterBackend.parse(data: Data(body.utf8), status: 200)
        #expect(completion.text == #"{"notes":[]}"#)
        #expect(completion.inputTokens == 900)
        #expect(throws: NoteWriterBackendError.self) {
            try OpenAICompatibleNoteWriterBackend.parse(data: Data("{}".utf8), status: 500)
        }
    }

    @Test func backendFactoryRequiresModelForOpenAI() throws {
        #expect(throws: NoteWriterBackendError.self) {
            _ = try NoteWriterBackends.make(kind: "openai", model: nil, endpoint: nil, environment: [:])
        }
        let claude = try NoteWriterBackends.make(kind: "claude", model: nil, endpoint: nil, environment: [:])
        #expect(claude.model == "haiku")
    }
}
