#if MCPServer
import Foundation
import Testing
@testable import Wax
@testable import WaxBroker
import WaxCore
@testable import wax_mcp
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

@Test
func corpusSearchBuildsAcrossSessionStoresAndReturnsProvenance() async throws {
    try await withTemporaryDirectory { root in
        let sessionsDir = root.appendingPathComponent("sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)

        let sourceA = sessionsDir.appendingPathComponent("session-a.wax")
        let sourceB = sessionsDir.appendingPathComponent("session-b.wax")
        let corpus = root.appendingPathComponent("corpus.wax")

        try await writeSessionStore(
            at: sourceA,
            documents: [("Apollo guidance session with thruster calibration notes.", ["session_id": "session-a"])]
        )
        try await writeSessionStore(
            at: sourceB,
            documents: [("Zephyr retrieval session covering lunar habitat logistics.", ["session_id": "session-b"])]
        )

        let build = try await CorpusStoreBuilder.build(
            sessionsDirectory: sessionsDir,
            targetStoreURL: corpus,
            noEmbedder: true,
            embedderChoice: "minilm",
            recursive: true
        )
        #expect(build.storesDiscovered == 2)
        #expect(build.storesSkipped == 0)
        #expect(build.documentsIndexed == 2)

        let execution = try await MCPMemoryFactory.withOpenMemory(
            at: corpus,
            noEmbedder: true,
            embedderChoice: "minilm",
            structuredMemoryEnabled: false
        ) { memory in
            try await memory.searchExecution(
                query: "thruster calibration",
                mode: .textOnly,
                topK: 5,
                frameFilter: nil,
                timeRange: nil
            )
        }

        #expect(!execution.hits.isEmpty)
        let preview = execution.hits.first?.previewText ?? ""
        #expect(preview.contains("thruster"))
        #expect(preview.contains("calibration"))
        let metadata = execution.hits.first?.metadata ?? [:]
        #expect(metadata[CorpusMetadataKeys.sourceStorePath] == sourceA.path)
        #expect(metadata[CorpusMetadataKeys.sourceStoreName] == "session-a.wax")
        #expect(metadata["session_id"] == "session-a")
    }
}

@Test
func brokerCorpusSearchBuildSkipsLockedSessionStore() async throws {
    try await withTemporaryDirectory { root in
        let sessionsDir = root.appendingPathComponent("sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)

        let sourceA = sessionsDir.appendingPathComponent("session-a.wax")
        let sourceB = sessionsDir.appendingPathComponent("session-b.wax")
        let corpus = root.appendingPathComponent("corpus.wax")

        try await writeSessionStore(
            at: sourceA,
            documents: [("Unlocked session note about mission telemetry.", ["session_id": "session-a"])]
        )
        try await writeSessionStore(
            at: sourceB,
            documents: [("Locked session note about fallback navigation.", ["session_id": "session-b"])]
        )

        let lockedMemory = try await openTextOnlyMemory(at: sourceB, structuredMemoryEnabled: false)
        defer { Task { try? await lockedMemory.close() } }

        let build = try await BrokerCorpusStoreBuilder.build(
            sessionsDirectory: sessionsDir,
            targetStoreURL: corpus,
            noEmbedder: true,
            embedderChoice: "minilm",
            recursive: true
        )
        #expect(build.storesDiscovered == 2)
        #expect(build.storesIndexed == 1)
        #expect(build.storesSkipped == 1)
        #expect(build.documentsIndexed == 1)

        let execution = try await MCPMemoryFactory.withOpenMemory(
            at: corpus,
            noEmbedder: true,
            embedderChoice: "minilm",
            structuredMemoryEnabled: false
        ) { memory in
            try await memory.searchExecution(
                query: "mission telemetry",
                mode: .textOnly,
                topK: 5,
                frameFilter: nil,
                timeRange: nil
            )
        }

        #expect(!execution.hits.isEmpty)
        #expect(execution.hits.contains { ($0.previewText ?? "").contains("telemetry") })
        #expect(!execution.hits.contains { ($0.previewText ?? "").contains("navigation") })
    }
}

@Test
func brokerCorpusBuildFailureRemovesItsTemporaryStore() async throws {
    try await withTemporaryDirectory { root in
        let sessionsDir = root.appendingPathComponent("sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)
        let corpus = root.appendingPathComponent("corpus.wax")
        try await writeSessionStore(
            at: sessionsDir.appendingPathComponent("session-a.wax"),
            documents: [("Readable session note about reactor telemetry.", ["session_id": "session-a"])]
        )
        // Not a Wax store: opening it fails with an error the build does not skip.
        let unreadable = sessionsDir.appendingPathComponent("session-unreadable.wax")
        try Data(repeating: 0x5A, count: 64 * 1024).write(to: unreadable)

        func buildLeftovers() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.contains("-building-") }
        }

        for _ in 0..<2 {
            await #expect(throws: (any Error).self) {
                try await BrokerCorpusStoreBuilder.build(
                    sessionsDirectory: sessionsDir,
                    targetStoreURL: corpus,
                    noEmbedder: true,
                    embedderChoice: "minilm",
                    recursive: true
                )
            }
            #expect(try buildLeftovers().isEmpty)
            #expect(!FileManager.default.fileExists(atPath: corpus.path))
        }

        try FileManager.default.removeItem(at: unreadable)
        let build = try await BrokerCorpusStoreBuilder.build(
            sessionsDirectory: sessionsDir,
            targetStoreURL: corpus,
            noEmbedder: true,
            embedderChoice: "minilm",
            recursive: true
        )
        #expect(build.storesIndexed == 1)
        #expect(FileManager.default.fileExists(atPath: corpus.path))
        #expect(try buildLeftovers().isEmpty)
    }
}

@Test
func corpusSearchIncludesActiveSessionDocumentsWhileStoreIsLockedByBroker() async throws {
    // Active session stores hold an exclusive flock, so disk rebuild skips them.
    // corpus_search must still surface in-process active session notes.
    try await withAgentBrokerService { service, _ in
        let token = "ACTIVECORPUS\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12))"
        let started = await service.handle(.init(command: "session_start"))
        #expect(started.ok == true)
        let sessionID = try #require(started.payload?.objectValue?["session_id"]?.stringValue)

        let remembered = await service.handle(.init(
            command: "remember",
            arguments: [
                "content": .string("Session-only preference note \(token)"),
                "session_id": .string(sessionID),
            ]
        ))
        #expect(remembered.ok == true)

        let corpus = await service.handle(.init(
            command: "corpus_search",
            arguments: [
                "query": .string(String(token)),
                "mode": .string("text"),
                "topK": .int(5),
                "rebuild": .bool(true),
            ]
        ))
        #expect(corpus.ok == true, "corpus_search failed: \(corpus.error ?? "nil")")
        let payload = try #require(corpus.payload?.objectValue)
        let results = payload["results"]?.arrayValue ?? []
        #expect(!results.isEmpty, "expected active-session hit for \(token); display=\(payload["display_text"]?.stringValue ?? "")")
        let previews = results.compactMap { $0.objectValue?["preview"]?.stringValue }
        #expect(previews.contains { $0.contains(token) })

        let synthesize = await service.handle(.init(
            command: "session_synthesize",
            arguments: ["session_id": .string(sessionID)]
        ))
        #expect(synthesize.ok == true)
        let summary = try #require(synthesize.payload?.objectValue?["summary"]?.stringValue)
        #expect(summary != "No session memories recorded.")
        #expect(summary.contains(token) || summary.localizedCaseInsensitiveContains("preference") || summary.localizedCaseInsensitiveContains("session"))
    }
}

@Test
func corpusSearchBuildReusesExistingCorpusWhenSourcesUnchanged() async throws {
    try await withTemporaryDirectory { root in
        let sessionsDir = root.appendingPathComponent("sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)

        let source = sessionsDir.appendingPathComponent("session-a.wax")
        let corpus = root.appendingPathComponent("corpus.wax")

        try await writeSessionStore(
            at: source,
            documents: [("Manifest reuse session covering thruster telemetry.", ["session_id": "session-a"])]
        )

        let firstBuild = try await CorpusStoreBuilder.build(
            sessionsDirectory: sessionsDir,
            targetStoreURL: corpus,
            noEmbedder: true,
            embedderChoice: "minilm",
            recursive: true
        )
        #expect(firstBuild.documentsIndexed == 1)

        let targetValuesBefore = try corpus.resourceValues(forKeys: [.contentModificationDateKey])
        let manifestURL = CorpusBuildManifestStore.manifestURL(for: corpus)
        #expect(FileManager.default.fileExists(atPath: manifestURL.path))

        let secondBuild = try await CorpusStoreBuilder.build(
            sessionsDirectory: sessionsDir,
            targetStoreURL: corpus,
            noEmbedder: true,
            embedderChoice: "minilm",
            recursive: true
        )
        #expect(secondBuild.storesDiscovered == 1)
        #expect(secondBuild.storesIndexed == 0)
        #expect(secondBuild.documentsIndexed == 0)

        let targetValuesAfter = try corpus.resourceValues(forKeys: [.contentModificationDateKey])
        #expect(targetValuesAfter.contentModificationDate == targetValuesBefore.contentModificationDate)
    }
}

@Test
func brokerCorpusSearchRebuildsWhenSourceFingerprintChanges() async throws {
    try await withTemporaryDirectory { root in
        let sessionsDir = root.appendingPathComponent("sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)

        let source = sessionsDir.appendingPathComponent("session-a.wax")
        let corpus = root.appendingPathComponent("corpus.wax")

        try await writeSessionStore(
            at: source,
            documents: [("First corpus rebuild note about early telemetry.", ["session_id": "session-a"])]
        )

        _ = try await BrokerCorpusStoreBuilder.build(
            sessionsDirectory: sessionsDir,
            targetStoreURL: corpus,
            noEmbedder: true,
            embedderChoice: "minilm",
            recursive: true
        )

        try FileManager.default.removeItem(at: source)
        try await writeSessionStore(
            at: source,
            documents: [("Updated corpus rebuild note with navigation lock.", ["session_id": "session-a"])]
        )

        let rebuild = try await BrokerCorpusStoreBuilder.build(
            sessionsDirectory: sessionsDir,
            targetStoreURL: corpus,
            noEmbedder: true,
            embedderChoice: "minilm",
            recursive: true
        )
        #expect(rebuild.storesDiscovered == 1)
        #expect(rebuild.storesIndexed == 1)
        #expect(rebuild.documentsIndexed == 1)

        let execution = try await MCPMemoryFactory.withOpenMemory(
            at: corpus,
            noEmbedder: true,
            embedderChoice: "minilm",
            structuredMemoryEnabled: false
        ) { memory in
            try await memory.searchExecution(
                query: "navigation lock",
                mode: .textOnly,
                topK: 5,
                frameFilter: nil,
                timeRange: nil
            )
        }

        #expect(!execution.hits.isEmpty)
        #expect(execution.hits.contains { ($0.previewText ?? "").contains("navigation") })
    }
}

@Test
func brokerCorpusSearchRebuildsWhenCorpusManifestIsCorrupt() async throws {
    try await withTemporaryDirectory { root in
        let sessionsDir = root.appendingPathComponent("sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)

        let source = sessionsDir.appendingPathComponent("session-a.wax")
        let corpus = root.appendingPathComponent("corpus.wax")

        try await writeSessionStore(
            at: source,
            documents: [("Corrupt manifest rebuild note about orbital telemetry.", ["session_id": "session-a"])]
        )

        _ = try await BrokerCorpusStoreBuilder.build(
            sessionsDirectory: sessionsDir,
            targetStoreURL: corpus,
            noEmbedder: true,
            embedderChoice: "minilm",
            recursive: true
        )

        let manifestURL = CorpusBuildManifestStore.manifestURL(for: corpus)
        try Data("not valid corpus manifest json".utf8).write(to: manifestURL)

        let rebuild = try await BrokerCorpusStoreBuilder.build(
            sessionsDirectory: sessionsDir,
            targetStoreURL: corpus,
            noEmbedder: true,
            embedderChoice: "minilm",
            recursive: true
        )
        #expect(rebuild.storesDiscovered == 1)
        #expect(rebuild.storesIndexed == 1)
        #expect(rebuild.documentsIndexed == 1)
        #expect(try CorpusBuildManifestStore.load(for: corpus) != nil)

        let documents = try await MCPMemoryFactory.withOpenMemory(
            at: corpus,
            noEmbedder: true,
            embedderChoice: "minilm",
            structuredMemoryEnabled: false
        ) { memory in
            try await memory.corpusSourceDocuments()
        }
        #expect(documents.contains { $0.text.contains("orbital telemetry") })
    }
}

@Test
func corpusSearchBuilderRebuildsWhenCorpusManifestIsCorrupt() async throws {
    try await withTemporaryDirectory { root in
        let sessionsDir = root.appendingPathComponent("sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)

        let source = sessionsDir.appendingPathComponent("session-a.wax")
        let corpus = root.appendingPathComponent("corpus.wax")

        try await writeSessionStore(
            at: source,
            documents: [("MCP corpus corrupt manifest rebuild note about docking telemetry.", ["session_id": "session-a"])]
        )

        _ = try await CorpusStoreBuilder.build(
            sessionsDirectory: sessionsDir,
            targetStoreURL: corpus,
            noEmbedder: true,
            embedderChoice: "minilm",
            recursive: true
        )

        let manifestURL = CorpusBuildManifestStore.manifestURL(for: corpus)
        try Data("not valid mcp corpus manifest json".utf8).write(to: manifestURL)

        let rebuild = try await CorpusStoreBuilder.build(
            sessionsDirectory: sessionsDir,
            targetStoreURL: corpus,
            noEmbedder: true,
            embedderChoice: "minilm",
            recursive: true
        )
        #expect(rebuild.storesDiscovered == 1)
        #expect(rebuild.storesIndexed == 1)
        #expect(rebuild.documentsIndexed == 1)
        #expect(try CorpusBuildManifestStore.load(for: corpus) != nil)

        let documents = try await MCPMemoryFactory.withOpenMemory(
            at: corpus,
            noEmbedder: true,
            embedderChoice: "minilm",
            structuredMemoryEnabled: false
        ) { memory in
            try await memory.corpusSourceDocuments()
        }
        #expect(documents.contains { $0.text.contains("docking telemetry") })
    }
}

@Test
func corpusSearchRejectsInvalidTopK() async throws {
    try await withAgentBrokerService { service, _ in
        let result = await WaxMCPTools.handleCall(
            params: .init(
                name: "corpus_search",
                arguments: [
                    "query": .string("anything"),
                    "topK": .int(0),
                ]
            ),
            broker: service
        )

        #expect(result.isError == true)
        #expect(firstText(in: result).contains("topK must be between 1 and"))
    }
}

@Test
func corpusSearchDefaultRebuildIsFalse() async throws {
    try await withAgentBrokerService { service, _ in
        let token = "CORPUSDEFAULT\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12))"
        let started = await service.handle(.init(command: "session_start"))
        #expect(started.ok == true)
        let sessionID = try #require(started.payload?.objectValue?["session_id"]?.stringValue)

        let remembered = await service.handle(.init(
            command: "remember",
            arguments: [
                "content": .string("Broker default rebuild note \(token)"),
                "session_id": .string(sessionID),
            ]
        ))
        #expect(remembered.ok == true)

        let ended = await service.handle(.init(
            command: "session_end",
            arguments: ["session_id": .string(sessionID)]
        ))
        #expect(ended.ok == true)

        let seeded = await service.handle(.init(
            command: "corpus_search",
            arguments: [
                "query": .string(token),
                "mode": .string("text"),
                "topK": .int(5),
                "rebuild": .bool(true),
            ]
        ))
        #expect(seeded.ok == true, "corpus_search failed: \(seeded.error ?? "nil")")
        let seededBuild = try #require(seeded.payload?.objectValue?["build"]?.objectValue)
        try #require(seededBuild["performed"]?.boolValue == true)
        try #require(seeded.payload?.objectValue?["rebuild_requested"]?.boolValue == true)

        let omitted = await service.handle(.init(
            command: "corpus_search",
            arguments: [
                "query": .string(token),
                "mode": .string("text"),
                "topK": .int(5),
            ]
        ))
        #expect(omitted.ok == true, "corpus_search failed: \(omitted.error ?? "nil")")
        let omittedBuild = try #require(omitted.payload?.objectValue?["build"]?.objectValue)
        try #require(omitted.payload?.objectValue?["rebuild_requested"]?.boolValue == false)
        try #require(omittedBuild["performed"]?.boolValue == false)

        let corpusPath = await service.corpusStoreURL.path
        try FileManager.default.removeItem(atPath: corpusPath)

        let missing = await service.handle(.init(
            command: "corpus_search",
            arguments: [
                "query": .string(token),
                "mode": .string("text"),
                "topK": .int(5),
            ]
        ))
        #expect(missing.ok == true, "corpus_search failed: \(missing.error ?? "nil")")
        #expect(missing.payload?.objectValue?["rebuild_requested"]?.boolValue == false)
        #expect(missing.payload?.objectValue?["build"]?.objectValue?["performed"]?.boolValue == true)
    }

    guard let obj = ToolSchemas.waxCorpusSearch.objectValue,
          case .object(let properties) = obj["properties"],
          case .object(let rebuildSchema) = properties["rebuild"],
          case .string(let description) = rebuildSchema["description"]
    else {
        Issue.record("corpus_search rebuild schema is missing a description")
        return
    }
    #expect(!description.contains("Default: true"))
    #expect(description.contains("Default: false"))
}

private func withTemporaryDirectory(
    _ body: (URL) async throws -> Void
) async throws {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("wax-mcp-corpus-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: url) }
    try await body(url)
}

private func writeSessionStore(
    at url: URL,
    documents: [(String, [String: String])]
) async throws {
    var config = OrchestratorConfig.default
    config.enableVectorSearch = false
    config.enableStructuredMemory = false
    config.chunking = .tokenCount(targetTokens: 8, overlapTokens: 2)
    config.rag = FastRAGConfig(
        maxContextTokens: 120,
        expansionMaxTokens: 60,
        snippetMaxTokens: 30,
        maxSnippets: 8,
        searchTopK: 20,
        searchMode: .textOnly
    )

    let memory = try await MemoryOrchestrator(at: url, config: config)
    var deferredError: Error?
    do {
        for (text, metadata) in documents {
            try await memory.remember(text, metadata: metadata)
        }
        try await memory.flush()
    } catch {
        deferredError = error
    }

    do {
        try await memory.close()
    } catch {
        if deferredError == nil {
            deferredError = error
        }
    }

    if let deferredError {
        throw deferredError
    }
}
#endif
