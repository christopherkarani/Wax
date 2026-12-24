import Foundation
import Testing
@testable import Wax
@testable import wax_cli
@testable import WaxBroker

private func jsonLine(_ object: [String: Any]) -> String {
    let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    return String(decoding: data, as: UTF8.self)
}

private func message(_ role: String, text: String) -> [String: Any] {
    ["role": role, "content": text]
}

private func message(_ role: String, blocks: [[String: Any]]) -> [String: Any] {
    ["role": role, "content": blocks]
}

private func transcript(
    sessionID: String = "11111111-2222-3333-4444-555555555555",
    cwd: String = "/Users/dev/acme",
    extra: [[String: Any]] = []
) -> Data {
    var lines: [[String: Any]] = [
        ["type": "summary", "summary": "Fix login redirect", "leafUuid": "x"],
        ["type": "user", "sessionId": sessionID, "cwd": cwd, "gitBranch": "fix/login",
         "timestamp": "2026-11-03T09:00:00.000Z",
         "message": message("user", text: "<command-name>/clear</command-name>")],
        ["type": "user", "sessionId": sessionID, "cwd": cwd, "gitBranch": "fix/login",
         "timestamp": "2026-11-03T09:00:05.000Z",
         "message": message("user", text: "The login page redirects to /404 after sign-in, fix it")],
        ["type": "assistant", "sessionId": sessionID, "cwd": cwd, "timestamp": "2026-11-03T09:01:00.000Z",
         "message": message("assistant", blocks: [
             ["type": "thinking", "thinking": "hidden reasoning"],
             ["type": "text", "text": "Looking at the router."],
             ["type": "tool_use", "id": "t1", "name": "Read", "input": ["file_path": "/Users/dev/acme/src/router.ts"]],
             ["type": "tool_use", "id": "t2", "name": "Edit", "input": ["file_path": "/Users/dev/acme/src/router.ts"]],
             ["type": "tool_use", "id": "t3", "name": "Bash",
              "input": ["command": "API_TOKEN=abc123 npm test -- login"]],
         ])],
        ["type": "user", "sessionId": sessionID, "cwd": cwd, "timestamp": "2026-11-03T09:01:30.000Z",
         "message": message("user", blocks: [["type": "tool_result", "tool_use_id": "t3", "content": "ok"]])],
        ["type": "assistant", "isSidechain": true, "sessionId": sessionID, "cwd": cwd,
         "timestamp": "2026-11-03T09:01:40.000Z",
         "message": message("assistant", blocks: [
             ["type": "tool_use", "id": "s1", "name": "Write", "input": ["file_path": "/Users/dev/acme/subagent.txt"]],
         ])],
        ["type": "assistant", "sessionId": sessionID, "cwd": cwd, "timestamp": "2026-11-03T09:02:00.000Z",
         "message": message("assistant", blocks: [
             ["type": "text", "text": "Fixed: the redirect now uses the return_to param. <private>internal note</private>"],
         ])],
    ]
    lines.append(contentsOf: extra)
    return Data((lines.map(jsonLine).joined(separator: "\n") + "\n").utf8)
}

private actor RememberRecorder {
    private(set) var calls: [[String: AgentBrokerValue]] = []
    var failWith: String?
    private var next = 100

    func setFailure(_ message: String?) { failWith = message }

    func remember(_ arguments: [String: AgentBrokerValue]) throws -> String {
        calls.append(arguments)
        if let failWith { throw CLIError(failWith) }
        next += 1
        return "durable:\(next)"
    }
}

private func makeProjects(_ files: [String: Data]) throws -> URL {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("wax-claude-history-\(UUID().uuidString)", isDirectory: true)
    for (relative, data) in files {
        let url = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }
    return root
}

private func options(_ root: URL, dryRun: Bool = false, maxSessions: Int = 50) -> ClaudeHistoryImporter.Options {
    ClaudeHistoryImporter.Options(
        projectsDirectory: root,
        since: Date().addingTimeInterval(-86_400),
        maxSessions: maxSessions,
        dryRun: dryRun
    )
}

struct ClaudeTranscriptReaderTests {
    @Test
    func keepsWhatAHookWouldSeeAndScrubsIt() throws {
        let session = try #require(ClaudeTranscriptReader.parse(transcript(), fallbackSessionID: "f"))
        #expect(session.sessionID == "11111111-2222-3333-4444-555555555555")
        #expect(session.cwd == "/Users/dev/acme")
        #expect(session.gitBranch == "fix/login")
        #expect(session.title == "Fix login redirect")
        // The slash-command echo is not the first request.
        #expect(session.firstPrompt == "The login page redirects to /404 after sign-in, fix it")
        #expect(session.startedAt == ClaudeTranscriptReader.parseTimestamp("2026-11-03T09:00:00.000Z"))

        let tools = session.entries.filter { $0.kind == .tool }
        // Read is not captured; the sidechain Write is not the main thread.
        #expect(tools.map(\.tool) == ["Edit", "Bash"])
        #expect(tools[0].path == "/Users/dev/acme/src/router.ts")
        let command = try #require(tools[1].command)
        #expect(!command.contains("abc123"))
        #expect(command.contains(PrivateContentFilter.redactionMarker))

        let stop = try #require(session.entries.last)
        #expect(stop.kind == .stop)
        #expect(stop.text?.hasPrefix("Fixed: the redirect now uses the return_to param.") == true)
        #expect(stop.text?.contains("internal note") == false)
    }

    @Test
    func compactionSummaryBecomesACompactEntry() throws {
        let data = transcript(extra: [
            ["type": "system", "subtype": "compact_boundary", "content": "Conversation compacted"],
            ["type": "user", "isCompactSummary": true, "sessionId": "s", "cwd": "/Users/dev/acme",
             "timestamp": "2026-11-03T10:00:00.000Z",
             "message": message("user", text: "Summary: login redirect fixed, tests pass.")],
        ])
        let session = try #require(ClaudeTranscriptReader.parse(data, fallbackSessionID: "f"))
        #expect(session.entries.contains { $0.kind == .compact && $0.text == "Summary: login redirect fixed, tests pass." })
        // The compact summary is not mistaken for the person's first request.
        #expect(session.firstPrompt.hasPrefix("The login page"))
    }

    @Test
    func skipsFilesWithNoConversationAndToleratesBadLines() {
        let junk = Data("not json\n{\"type\":\"summary\",\"summary\":\"t\"}\n".utf8)
        #expect(ClaudeTranscriptReader.parse(junk, fallbackSessionID: "f") == nil)
        var data = transcript()
        data.append(Data("{broken\n".utf8))
        #expect(ClaudeTranscriptReader.parse(data, fallbackSessionID: "f") != nil)
    }

    @Test
    func digestIsBoundedAndLabelsTheImport() throws {
        let session = try #require(ClaudeTranscriptReader.parse(transcript(), fallbackSessionID: "f"))
        let digest = try #require(ClaudeHistoryImporter.digest(session))
        #expect(digest.hasPrefix("Claude Code session from 2026-11-03. Imported from Claude Code history by Wax."))
        #expect(digest.contains("Title: Fix login redirect"))
        #expect(digest.contains("First request: The login page redirects"))
        #expect(digest.contains("Branch: fix/login"))
        #expect(digest.contains("Files changed (1): src/router.ts"))
        #expect(digest.utf8.count <= HostHookHandoffBuilder.maxBytes)
    }
}

struct ClaudeHistoryImporterTests {
    @Test
    func importsEachSessionOnceWithProvenance() async throws {
        let root = try makeProjects([
            "-Users-dev-acme/11111111-2222-3333-4444-555555555555.jsonl": transcript(),
            "-Users-dev-acme/subagents/agent-1.jsonl": transcript(sessionID: "sub"),
            "-Users-dev-acme/notes.txt": Data("x".utf8),
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let recorder = RememberRecorder()
        var ledger = ClaudeHistoryLedger()

        let report = await ClaudeHistoryImporter.run(
            options: options(root), ledger: &ledger, project: { _ in "acme" },
            remember: { try await recorder.remember($0) }
        )
        #expect(report.scanned == 1)
        #expect(report.imported == 1)

        let call = try #require(await recorder.calls.first)
        #expect(call["memory_type"] == .string("fact"))
        #expect(call["scope"] == .string("durable"))
        #expect(call["project"] == .string("acme"))
        #expect(call["supersedes"] == nil)
        let metadata = try #require(call["metadata"]?.objectValue)
        #expect(metadata["wax.host"] == .string("claude-code"))
        #expect(metadata["wax.capture"] == .string("import"))
        #expect(metadata["wax.host_session"] == .string("11111111-2222-3333-4444-555555555555"))
        #expect(metadata[MemoryMetadataKeys.sourceKind] == .string("claude_code_history"))
        let createdAt = ClaudeTranscriptReader.parseTimestamp("2026-11-03T09:02:00.000Z")!
        #expect(metadata[MemoryMetadataKeys.createdAtMs] == .string(String(Int64(createdAt.timeIntervalSince1970 * 1000))))

        // A second run with the transcript unchanged writes nothing.
        let again = await ClaudeHistoryImporter.run(
            options: options(root), ledger: &ledger, project: { _ in "acme" },
            remember: { try await recorder.remember($0) }
        )
        #expect(again.unchanged == 1)
        #expect(await recorder.calls.count == 1)
    }

    @Test
    func grownTranscriptSupersedesItsEarlierImport() async throws {
        let relative = "-Users-dev-acme/11111111-2222-3333-4444-555555555555.jsonl"
        let root = try makeProjects([relative: transcript()])
        defer { try? FileManager.default.removeItem(at: root) }
        let recorder = RememberRecorder()
        var ledger = ClaudeHistoryLedger()
        _ = await ClaudeHistoryImporter.run(options: options(root), ledger: &ledger, project: { _ in nil }, remember: {
            try await recorder.remember($0)
        })

        try transcript(extra: [
            ["type": "assistant", "sessionId": "x", "cwd": "/Users/dev/acme", "timestamp": "2026-11-04T08:00:00.000Z",
             "message": message("assistant", blocks: [["type": "text", "text": "Also added a regression test."]])],
        ]).write(to: root.appendingPathComponent(relative))

        let report = await ClaudeHistoryImporter.run(options: options(root), ledger: &ledger, project: { _ in nil }, remember: {
            try await recorder.remember($0)
        })
        #expect(report.updated == 1)
        let calls = await recorder.calls
        #expect(calls.count == 2)
        #expect(calls[1]["supersedes"] == .string("durable:101"))
        #expect(calls[1]["project"] == nil)
    }

    @Test
    func forgottenImportIsNeverBroughtBack() async throws {
        let relative = "-Users-dev-acme/11111111-2222-3333-4444-555555555555.jsonl"
        let root = try makeProjects([relative: transcript()])
        defer { try? FileManager.default.removeItem(at: root) }
        let recorder = RememberRecorder()
        var ledger = ClaudeHistoryLedger()
        _ = await ClaudeHistoryImporter.run(options: options(root), ledger: &ledger, project: { _ in nil }, remember: {
            try await recorder.remember($0)
        })

        // The person forgot durable:101 in the viewer, then the session grew.
        try transcript(extra: [
            ["type": "assistant", "sessionId": "x", "cwd": "/Users/dev/acme", "timestamp": "2026-11-04T08:00:00.000Z",
             "message": message("assistant", blocks: [["type": "text", "text": "More work."]])],
        ]).write(to: root.appendingPathComponent(relative))
        await recorder.setFailure("memory_id durable:101 is already retired")
        let report = await ClaudeHistoryImporter.run(options: options(root), ledger: &ledger, project: { _ in nil }, remember: {
            try await recorder.remember($0)
        })
        #expect(report.retired == 1)
        #expect(report.failed == 0)
        #expect(ledger.sessions["11111111-2222-3333-4444-555555555555"]?.retired == true)

        await recorder.setFailure(nil)
        let later = await ClaudeHistoryImporter.run(options: options(root), ledger: &ledger, project: { _ in nil }, remember: {
            try await recorder.remember($0)
        })
        #expect(later.retired == 1)
        #expect(await recorder.calls.count == 2)
    }

    @Test
    func dryRunWritesNothingAndPreviews() async throws {
        let root = try makeProjects(["-p/a.jsonl": transcript()])
        defer { try? FileManager.default.removeItem(at: root) }
        var ledger = ClaudeHistoryLedger()
        let recorder = RememberRecorder()
        let report = await ClaudeHistoryImporter.run(options: options(root, dryRun: true), ledger: &ledger, remember: {
            try await recorder.remember($0)
        })
        #expect(report.imported == 1)
        #expect(report.preview?.contains("Imported from Claude Code history") == true)
        #expect(await recorder.calls.isEmpty)
        #expect(ledger.sessions.isEmpty)
    }

    @Test
    func brokerFailureIsReportedAndRetriedNextRun() async throws {
        let root = try makeProjects(["-p/a.jsonl": transcript()])
        defer { try? FileManager.default.removeItem(at: root) }
        var ledger = ClaudeHistoryLedger()
        let recorder = RememberRecorder()
        await recorder.setFailure("Refusing to store durable memory containing secret-like content")
        let report = await ClaudeHistoryImporter.run(options: options(root), ledger: &ledger, project: { _ in nil }, remember: {
            try await recorder.remember($0)
        })
        #expect(report.failed == 1)
        #expect(report.errors.first?.contains("secret-like") == true)
        #expect(ledger.sessions.isEmpty)
    }

    @Test
    func ledgerRoundTripsBesideTheStore() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wax-ledger-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = ClaudeHistoryLedger.url(storePath: dir.appendingPathComponent("memory.wax").path)
        #expect(url.path.hasSuffix("/import/claude-history.json"))
        var ledger = ClaudeHistoryLedger()
        ledger.sessions["s"] = .init(memoryID: "durable:1", bytes: 10, modifiedMs: 5)
        try ledger.save(to: url)
        #expect(ClaudeHistoryLedger.load(from: url) == ledger)
        #expect(ClaudeHistoryLedger.load(from: dir.appendingPathComponent("missing.json")) == ClaudeHistoryLedger())
    }
}
