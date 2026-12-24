#if MCPServer
import Foundation
import Testing
@testable import Wax
@testable import WaxBroker
import WaxCore
@testable import wax_mcp

@Test
func markdownProjectionMarkerEscapesCommentTerminators() throws {
    let marker = MarkdownProjectionMarker(
        sourceKind: "daily_note",
        frameID: 7,
        memoryID: "durable:7",
        hash: "hash-->break",
        dateKey: "2026-05-17-->escape"
    )

    let comment = BrokerMarkdownSync.markerComment(marker)
    let payloadEnd = comment.index(comment.endIndex, offsetBy: -4)
    #expect(!comment[..<payloadEnd].contains("-->"))

    let parsed = BrokerMarkdownSync.parse(text: "- safe line \(comment)")
    #expect(parsed.count == 1)
    #expect(parsed[0].text == "safe line")
    #expect(parsed[0].marker == marker)
}

@Test
func markdownExportSanitizesDailySourceDateFilenames() async throws {
    try await withAgentBrokerService { service, _ in
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-markdown-source-date-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: rootURL) }

        let remember = await service.handle(.init(
            command: "remember",
            arguments: [
                "content": .string("Daily note source date must not escape the projection directory."),
                "memory_type": .string("fact"),
                "durability": .string("durable"),
                "metadata": .object([
                    MemoryMetadataKeys.sourceKind: .string(MarkdownProjectionKind.dailyNote.rawValue),
                    MemoryMetadataKeys.sourceDate: .string("../escape"),
                ]),
            ]
        ))
        #expect(remember.ok == true)

        let export = await service.handle(.init(
            command: "markdown_export",
            arguments: ["output_dir": .string(rootURL.path)]
        ))
        #expect(export.ok == true)
        let payload = try #require(export.payload?.objectValue)
        let dailyPaths = try #require(payload["daily_note_paths"]?.arrayValue)
        let escapedURL = rootURL.appendingPathComponent("escape.md")
        #expect(!FileManager.default.fileExists(atPath: escapedURL.path))

        let memoryDir = rootURL.appendingPathComponent("memory", isDirectory: true).standardizedFileURL
        for pathValue in dailyPaths {
            let path = try #require(pathValue.stringValue)
            let url = URL(fileURLWithPath: path).standardizedFileURL
            #expect(url.deletingLastPathComponent() == memoryDir)
            #expect(!url.lastPathComponent.contains("/"))
            #expect(!url.lastPathComponent.contains(".."))
        }
    }
}

@Test
func brokerMarkdownExportIncludesEndedSessionDreams() async throws {
    try await withAgentBrokerService { service, sessionRootURL in
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-markdown-ended-dreams-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: outputURL) }

        let started = await service.handle(.init(command: "session_start"))
        #expect(started.ok == true)
        let startedPayload = try #require(started.payload?.objectValue)
        let sessionID = try #require(startedPayload["session_id"]?.stringValue)
        let sessionUUID = try #require(UUID(uuidString: sessionID))
        let dream = "Decision: export ended session DREAMS \(UUID().uuidString)"

        let remembered = await service.handle(.init(
            command: "remember",
            arguments: [
                "content": .string(dream),
                "session_id": .string(sessionID),
            ]
        ))
        #expect(remembered.ok == true)

        let ended = await service.handle(.init(
            command: "session_end",
            arguments: ["session_id": .string(sessionID)]
        ))
        #expect(ended.ok == true)

        let export = await service.handle(.init(
            command: "markdown_export",
            arguments: [
                "output_dir": .string(outputURL.path),
                "session_id": .string(sessionID),
            ]
        ))
        #expect(export.ok == true)
        let exportPayload = try #require(export.payload?.objectValue)
        let dreamsPath = try #require(exportPayload["dreams_path"]?.stringValue)
        let dreamsURL = URL(fileURLWithPath: dreamsPath)
        var dreamsText = try String(contentsOf: dreamsURL, encoding: .utf8)
        #expect(dreamsText.contains(dream))
        #expect(dreamsText.contains("- [ ]"))

        let manifest = try BrokerSessionPersistence.loadManifest(rootURL: sessionRootURL, sessionID: sessionUUID)
        let reopened = try await service.openSessionMemory(at: URL(fileURLWithPath: manifest.storePath))
        try await reopened.close()

        dreamsText = dreamsText.replacingOccurrences(of: "- [ ] \(dream)", with: "- [x] \(dream)")
        try dreamsText.write(to: dreamsURL, atomically: true, encoding: .utf8)

        let sync = await service.handle(.init(
            command: "markdown_sync",
            arguments: ["root_dir": .string(outputURL.path)]
        ))
        #expect(sync.ok == true)
        let syncPayload = try #require(sync.payload?.objectValue)
        let counts = try #require(syncPayload["counts"]?.objectValue)
        #expect(counts["approved_dreams"]?.intValue == 1)
    }
}

@Test
func brokerMarkdownExportRejectsUnknownExplicitSessionID() async throws {
    try await withAgentBrokerService { service, _ in
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-markdown-unknown-session-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: outputURL) }

        let export = await service.handle(.init(
            command: "markdown_export",
            arguments: [
                "output_dir": .string(outputURL.path),
                "session_id": .string(UUID().uuidString),
            ]
        ))

        #expect(export.ok == false)
        #expect((export.error ?? "").contains("No session manifest found"))
    }
}

@Test
func brokerMarkdownExportSkipsActiveSessionsOwnedByOtherBrokers() async throws {
    let rootURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("wax-other-broker-export-\(UUID().uuidString)", isDirectory: true)
    let sessionRootURL = rootURL.appendingPathComponent("sessions", isDirectory: true)
    try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: rootURL) }

    let owner = try await AgentBrokerService(
        storePath: rootURL.appendingPathComponent("owner-memory.wax").path,
        sessionRootPath: sessionRootURL.path,
        noEmbedder: true,
        embedderChoice: "auto",
        requireVector: false
    )
    defer { Task { try? await owner.close() } }

    let started = await owner.handle(.init(command: "session_start"))
    #expect(started.ok == true)
    let sessionID = try #require(started.payload?.objectValue?["session_id"]?.stringValue)
    let foreignDream = "Decision: other broker export should not open this active session \(UUID().uuidString)"
    let remembered = await owner.handle(.init(
        command: "remember",
        arguments: [
            "content": .string(foreignDream),
            "session_id": .string(sessionID),
        ]
    ))
    #expect(remembered.ok == true)

    let exporter = try await AgentBrokerService(
        storePath: rootURL.appendingPathComponent("exporter-memory.wax").path,
        sessionRootPath: sessionRootURL.path,
        noEmbedder: true,
        embedderChoice: "auto",
        requireVector: false
    )
    defer { Task { try? await exporter.close() } }

    let outputURL = rootURL.appendingPathComponent("markdown-export", isDirectory: true)
    let export = await exporter.handle(.init(
        command: "markdown_export",
        arguments: ["output_dir": .string(outputURL.path)]
    ))

    #expect(export.ok == true)
    let exportPayload = try #require(export.payload?.objectValue)
    if let dreamsPath = exportPayload["dreams_path"]?.stringValue {
        let dreamsText = try String(contentsOf: URL(fileURLWithPath: dreamsPath), encoding: .utf8)
        #expect(!dreamsText.contains(foreignDream))
    }

    let scopedExport = await exporter.handle(.init(
        command: "markdown_export",
        arguments: [
            "output_dir": .string(rootURL.appendingPathComponent("scoped-export", isDirectory: true).path),
            "session_id": .string(sessionID),
        ]
    ))
    #expect(scopedExport.ok == false)
    #expect((scopedExport.error ?? "").contains("active in another broker process"))

    let get = await owner.handle(.init(
        command: "memory_search",
        arguments: [
            "query": .string("other broker export should not open"),
            "session_id": .string(sessionID),
            "mode": .string("text"),
        ]
    ))
    #expect(get.ok == true)
}

@Test
func brokerRememberRejectsDurableTaskStateBeforeMarkdownExport() async throws {
    try await withAgentBrokerService { service, _ in
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-markdown-stored-type-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: outputURL) }

        let content = "Decision: keep this exported as task state \(UUID().uuidString)"
        let remember = await service.handle(.init(
            command: "remember",
            arguments: [
                "content": .string(content),
                "memory_type": .string("task_state"),
                "durability": .string("durable"),
                "reviewed": .bool(true),
            ]
        ))
        #expect(remember.ok == false)
        #expect((remember.error ?? "").contains("task_state"))

        let export = await service.handle(.init(
            command: "markdown_export",
            arguments: [
                "output_dir": .string(outputURL.path),
            ]
        ))
        #expect(export.ok == true)
        let payload = try #require(export.payload?.objectValue)
        let memoryPath = try #require(payload["memory_md_path"]?.stringValue)
        let markdown = try String(contentsOfFile: memoryPath, encoding: .utf8)
        #expect(!markdown.contains("## task_state"))
        #expect(!markdown.contains(content))
    }
}

@Test
func brokerMarkdownExportRemovesStaleGeneratedFiles() async throws {
    try await withAgentBrokerService { service, _ in
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-markdown-stale-files-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: outputURL) }

        let first = await service.handle(.init(command: "session_start"))
        #expect(first.ok == true)
        let firstSessionID = try #require(first.payload?.objectValue?["session_id"]?.stringValue)
        let remembered = await service.handle(.init(
            command: "remember",
            arguments: [
                "content": .string("Decision: stale generated Markdown files must be removed \(UUID().uuidString)"),
                "session_id": .string(firstSessionID),
            ]
        ))
        #expect(remembered.ok == true)
        let handoff = await service.handle(.init(
            command: "handoff",
            arguments: [
                "content": .string("Stale generated handoff \(UUID().uuidString)"),
                "session_id": .string(firstSessionID),
            ]
        ))
        #expect(handoff.ok == true)

        let firstExport = await service.handle(.init(
            command: "markdown_export",
            arguments: [
                "output_dir": .string(outputURL.path),
                "session_id": .string(firstSessionID),
            ]
        ))
        #expect(firstExport.ok == true)
        let firstPayload = try #require(firstExport.payload?.objectValue)
        let staleDreamsPath = try #require(firstPayload["dreams_path"]?.stringValue)
        let staleHandoffPath = try #require(firstPayload["handoff_summary_path"]?.stringValue)
        let staleDailyPath = try #require(firstPayload["daily_note_paths"]?.arrayValue?.first?.stringValue)
        let userNotesURL = URL(fileURLWithPath: staleDailyPath)
            .deletingLastPathComponent()
            .appendingPathComponent("project-notes.md")
        try String(contentsOfFile: staleDailyPath, encoding: .utf8)
            .write(to: userNotesURL, atomically: true, encoding: .utf8)
        #expect(FileManager.default.fileExists(atPath: staleDreamsPath))
        #expect(FileManager.default.fileExists(atPath: staleHandoffPath))
        #expect(FileManager.default.fileExists(atPath: staleDailyPath))
        #expect(FileManager.default.fileExists(atPath: userNotesURL.path))

        let second = await service.handle(.init(command: "session_start"))
        #expect(second.ok == true)
        let secondSessionID = try #require(second.payload?.objectValue?["session_id"]?.stringValue)
        let secondExport = await service.handle(.init(
            command: "markdown_export",
            arguments: [
                "output_dir": .string(outputURL.path),
                "session_id": .string(secondSessionID),
            ]
        ))
        #expect(secondExport.ok == true)
        let secondPayload = try #require(secondExport.payload?.objectValue)
        #expect(secondPayload["dreams_path"]?.stringValue == nil)
        #expect(secondPayload["handoff_summary_path"]?.stringValue == nil)
        #expect(secondPayload["daily_note_paths"]?.arrayValue?.isEmpty == true)
        #expect(!FileManager.default.fileExists(atPath: staleDreamsPath))
        #expect(!FileManager.default.fileExists(atPath: staleHandoffPath))
        #expect(!FileManager.default.fileExists(atPath: staleDailyPath))
        #expect(FileManager.default.fileExists(atPath: userNotesURL.path))
    }
}

@Test
func brokerMarkdownExportPreservesCheckedStaleDreams() async throws {
    try await withAgentBrokerService { service, _ in
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-markdown-checked-dream-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: outputURL) }

        let first = await service.handle(.init(command: "session_start"))
        #expect(first.ok == true)
        let firstSessionID = try #require(first.payload?.objectValue?["session_id"]?.stringValue)
        let dream = "Decision: preserve checked DREAMS approvals across empty export \(UUID().uuidString)"
        let remembered = await service.handle(.init(
            command: "remember",
            arguments: [
                "content": .string(dream),
                "session_id": .string(firstSessionID),
            ]
        ))
        #expect(remembered.ok == true)

        let firstExport = await service.handle(.init(
            command: "markdown_export",
            arguments: [
                "output_dir": .string(outputURL.path),
                "session_id": .string(firstSessionID),
            ]
        ))
        #expect(firstExport.ok == true)
        let firstPayload = try #require(firstExport.payload?.objectValue)
        let dreamsPath = try #require(firstPayload["dreams_path"]?.stringValue)
        let dreamsURL = URL(fileURLWithPath: dreamsPath)
        var dreamsText = try String(contentsOf: dreamsURL, encoding: .utf8)
        dreamsText = dreamsText.replacingOccurrences(of: "- [ ] \(dream)", with: "- [x] \(dream)")
        try dreamsText.write(to: dreamsURL, atomically: true, encoding: .utf8)

        let second = await service.handle(.init(command: "session_start"))
        #expect(second.ok == true)
        let secondSessionID = try #require(second.payload?.objectValue?["session_id"]?.stringValue)
        let secondExport = await service.handle(.init(
            command: "markdown_export",
            arguments: [
                "output_dir": .string(outputURL.path),
                "session_id": .string(secondSessionID),
            ]
        ))
        #expect(secondExport.ok == true)
        let secondPayload = try #require(secondExport.payload?.objectValue)
        #expect(secondPayload["dreams_path"]?.stringValue == nil)
        #expect(FileManager.default.fileExists(atPath: dreamsPath))
        #expect(try String(contentsOf: dreamsURL, encoding: .utf8).contains("- [x] \(dream)"))
    }
}

@Test
func brokerMarkdownExportPreservesStaleDreamsWithUserProse() async throws {
    try await withAgentBrokerService { service, _ in
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-markdown-prose-dream-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: outputURL) }

        let first = await service.handle(.init(command: "session_start"))
        #expect(first.ok == true)
        let firstSessionID = try #require(first.payload?.objectValue?["session_id"]?.stringValue)
        let dream = "Decision: preserve prose in stale DREAMS files \(UUID().uuidString)"
        let remembered = await service.handle(.init(
            command: "remember",
            arguments: [
                "content": .string(dream),
                "session_id": .string(firstSessionID),
            ]
        ))
        #expect(remembered.ok == true)

        let firstExport = await service.handle(.init(
            command: "markdown_export",
            arguments: [
                "output_dir": .string(outputURL.path),
                "session_id": .string(firstSessionID),
            ]
        ))
        #expect(firstExport.ok == true)
        let firstPayload = try #require(firstExport.payload?.objectValue)
        let dreamsPath = try #require(firstPayload["dreams_path"]?.stringValue)
        let dreamsURL = URL(fileURLWithPath: dreamsPath)
        var dreamsText = try String(contentsOf: dreamsURL, encoding: .utf8)
        let prose = "Pending: verify this before deleting."
        dreamsText += "\n\(prose)\n"
        try dreamsText.write(to: dreamsURL, atomically: true, encoding: .utf8)

        let second = await service.handle(.init(command: "session_start"))
        #expect(second.ok == true)
        let secondSessionID = try #require(second.payload?.objectValue?["session_id"]?.stringValue)
        let secondExport = await service.handle(.init(
            command: "markdown_export",
            arguments: [
                "output_dir": .string(outputURL.path),
                "session_id": .string(secondSessionID),
            ]
        ))
        #expect(secondExport.ok == true)
        #expect(FileManager.default.fileExists(atPath: dreamsPath))
        #expect(try String(contentsOf: dreamsURL, encoding: .utf8).contains(prose))
    }
}
#endif
