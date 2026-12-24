#if MCPServer
import Foundation
import Testing
@testable import Wax
@testable import WaxBroker
import WaxCore
@testable import wax_mcp

@Test
func brokerMarkdownSyncRejectsSecretLikeDurableMemoryImports() async throws {
    try await withAgentBrokerService { service, _ in
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-markdown-secret-sync-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let memoryURL = rootURL.appendingPathComponent("MEMORY.md")
        let secret = "api_key=12345678901234567890"
        let marker = MarkdownProjectionMarker(
            sourceKind: MarkdownProjectionKind.memory.rawValue,
            hash: AgentBrokerService.stableHash(secret),
            memoryType: MemoryType.fact.rawValue,
            durability: MemoryDurability.durable.rawValue
        )
        try """
        # MEMORY

        ## fact
        - \(secret) \(BrokerMarkdownSync.markerComment(marker))
        """.write(to: memoryURL, atomically: true, encoding: .utf8)

        let response = await service.handle(.init(
            command: "markdown_sync",
            arguments: ["root_dir": .string(rootURL.path)]
        ))

        #expect(response.ok == false)
        #expect((response.error ?? "").contains("Refusing to store durable memory containing secret-like content"))
    }
}

@Test
func brokerMarkdownSyncDryRunRejectsSecretLikeDurableMemoryImports() async throws {
    try await withAgentBrokerService { service, _ in
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-markdown-secret-dry-run-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let memoryURL = rootURL.appendingPathComponent("MEMORY.md")
        let secret = "api_key=12345678901234567890"
        let marker = MarkdownProjectionMarker(
            sourceKind: MarkdownProjectionKind.memory.rawValue,
            hash: AgentBrokerService.stableHash(secret),
            memoryType: MemoryType.fact.rawValue,
            durability: MemoryDurability.durable.rawValue
        )
        try """
        # MEMORY

        ## fact
        - \(secret) \(BrokerMarkdownSync.markerComment(marker))
        """.write(to: memoryURL, atomically: true, encoding: .utf8)

        let response = await service.handle(.init(
            command: "markdown_sync",
            arguments: [
                "root_dir": .string(rootURL.path),
                "dry_run": .bool(true),
            ]
        ))

        #expect(response.ok == false)
        #expect((response.error ?? "").contains("Refusing to store durable memory containing secret-like content"))
    }
}

@Test
func brokerMarkdownSyncIgnoresMarkerlessMemoryBullets() async throws {
    try await withAgentBrokerService { service, _ in
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-markdown-markerless-memory-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let memoryURL = rootURL.appendingPathComponent("MEMORY.md")
        let markerless = "Markerless F185 memory bullet \(UUID().uuidString)"
        try """
        # MEMORY

        ## fact
        - \(markerless)
        """.write(to: memoryURL, atomically: true, encoding: .utf8)

        let sync = await service.handle(.init(
            command: "markdown_sync",
            arguments: ["root_dir": .string(rootURL.path)]
        ))
        #expect(sync.ok == true)
        let payload = try #require(sync.payload?.objectValue)
        let counts = try #require(payload["counts"]?.objectValue)
        #expect(counts["created"]?.intValue == 0)

        let search = await service.handle(.init(
            command: "search",
            arguments: [
                "query": .string(markerless),
                "mode": .string("text"),
                "topK": .int(5),
            ]
        ))
        #expect(search.ok == true)
        let searchPayload = try #require(search.payload?.objectValue)
        let results = try #require(searchPayload["results"]?.arrayValue)
        #expect(!results.contains { result in
            result.objectValue?["preview"]?.stringValue?.contains(markerless) == true
        })
    }
}

@Test
func brokerMarkdownSyncIgnoresMarkerlessDailyNoteBullets() async throws {
    try await withAgentBrokerService { service, _ in
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-markdown-markerless-daily-\(UUID().uuidString)", isDirectory: true)
        let memoryDir = rootURL.appendingPathComponent("memory", isDirectory: true)
        try FileManager.default.createDirectory(at: memoryDir, withIntermediateDirectories: true)
        let dailyURL = memoryDir.appendingPathComponent("2026-05-17.md")
        let markerless = "Markerless F185 daily bullet \(UUID().uuidString)"
        try """
        # 2026-05-17

        - \(markerless)
        """.write(to: dailyURL, atomically: true, encoding: .utf8)

        let sync = await service.handle(.init(
            command: "markdown_sync",
            arguments: ["root_dir": .string(rootURL.path)]
        ))
        #expect(sync.ok == true)
        let payload = try #require(sync.payload?.objectValue)
        let counts = try #require(payload["counts"]?.objectValue)
        #expect(counts["created"]?.intValue == 0)

        let search = await service.handle(.init(
            command: "search",
            arguments: [
                "query": .string(markerless),
                "mode": .string("text"),
                "topK": .int(5),
            ]
        ))
        #expect(search.ok == true)
        let searchPayload = try #require(search.payload?.objectValue)
        let results = try #require(searchPayload["results"]?.arrayValue)
        #expect(!results.contains { result in
            result.objectValue?["preview"]?.stringValue?.contains(markerless) == true
        })
    }
}

@Test
func brokerMarkdownSyncDryRunRejectsSecretLikeDreamApprovals() async throws {
    try await withAgentBrokerService { service, _ in
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-markdown-dream-secret-dry-run-\(UUID().uuidString)", isDirectory: true)
        let memoryDir = rootURL.appendingPathComponent("memory", isDirectory: true)
        try FileManager.default.createDirectory(at: memoryDir, withIntermediateDirectories: true)
        let dreamsURL = memoryDir.appendingPathComponent("DREAMS.md")
        let secret = "Decision: api_key=12345678901234567890"
        let marker = MarkdownProjectionMarker(
            sourceKind: MarkdownProjectionKind.dreams.rawValue,
            hash: AgentBrokerService.stableHash(secret),
            memoryType: MemoryType.fact.rawValue,
            durability: MemoryDurability.durable.rawValue
        )
        try """
        # DREAMS

        - [x] \(secret) \(BrokerMarkdownSync.markerComment(marker))
        """.write(to: dreamsURL, atomically: true, encoding: .utf8)

        let response = await service.handle(.init(
            command: "markdown_sync",
            arguments: [
                "root_dir": .string(rootURL.path),
                "dry_run": .bool(true),
            ]
        ))

        #expect(response.ok == false)
        #expect((response.error ?? "").contains("Refusing to store durable memory containing secret-like content"))
    }
}

@Test
func brokerMarkdownSyncDeduplicatesCheckedDreamApprovals() async throws {
    try await withAgentBrokerService { service, _ in
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-markdown-dream-dedupe-\(UUID().uuidString)", isDirectory: true)
        let memoryDir = rootURL.appendingPathComponent("memory", isDirectory: true)
        try FileManager.default.createDirectory(at: memoryDir, withIntermediateDirectories: true)
        let dreamsURL = memoryDir.appendingPathComponent("DREAMS.md")
        let dream = "Decision: deduplicate F186 DREAMS approval \(UUID().uuidString)"
        let marker = MarkdownProjectionMarker(
            sourceKind: MarkdownProjectionKind.dreams.rawValue,
            hash: AgentBrokerService.stableHash(dream),
            sourceFrameID: 41,
            memoryType: MemoryType.decision.rawValue,
            durability: MemoryDurability.durable.rawValue
        )
        var duplicateMarker = marker
        duplicateMarker.sourceFrameID = 42
        let firstLine = "- [x] \(dream) \(BrokerMarkdownSync.markerComment(marker))"
        let duplicateLine = "- [x] \(dream) \(BrokerMarkdownSync.markerComment(duplicateMarker))"
        try """
        # DREAMS

        \(firstLine)
        \(duplicateLine)
        """.write(to: dreamsURL, atomically: true, encoding: .utf8)

        let sync = await service.handle(.init(
            command: "markdown_sync",
            arguments: ["root_dir": .string(rootURL.path)]
        ))
        #expect(sync.ok == true)
        let payload = try #require(sync.payload?.objectValue)
        let counts = try #require(payload["counts"]?.objectValue)
        #expect(counts["approved_dreams"]?.intValue == 1)
        #expect(counts["rejected_dreams"]?.intValue == 1)

        let health = await service.handle(.init(command: "memory_health"))
        #expect(health.ok == true)
        let healthPayload = try #require(health.payload?.objectValue)
        #expect(healthPayload["total_documents"]?.intValue == 1)
    }
}

@Test
func brokerMarkdownSyncDoesNotTrustFrameIDWithMismatchedMarkerHash() async throws {
    try await withAgentBrokerService { service, _ in
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-markdown-marker-trust-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let protected = "Protected F182 marker trust fact \(UUID().uuidString)"
        let tampered = "Tampered F182 marker trust replacement \(UUID().uuidString)"

        let remember = await service.handle(.init(
            command: "remember",
            arguments: [
                "content": .string(protected),
                "memory_type": .string("fact"),
                "durability": .string("durable"),
            ]
        ))
        #expect(remember.ok == true)

        let export = await service.handle(.init(
            command: "markdown_export",
            arguments: ["output_dir": .string(rootURL.path)]
        ))
        #expect(export.ok == true)
        let exportPayload = try #require(export.payload?.objectValue)
        let memoryPath = try #require(exportPayload["memory_md_path"]?.stringValue)
        let memoryURL = URL(fileURLWithPath: memoryPath)
        let exportedEntry = try #require(
            BrokerMarkdownSync.parseFile(at: memoryURL).first { $0.text == protected }
        )
        var marker = try #require(exportedEntry.marker)
        let protectedMemoryID = try #require(marker.memoryID)
        marker.hash = AgentBrokerService.stableHash("not the protected memory \(UUID().uuidString)")
        let tamperedLine = "- \(tampered) \(BrokerMarkdownSync.markerComment(marker))"
        try """
        # MEMORY

        ## fact
        \(tamperedLine)
        """.write(to: memoryURL, atomically: true, encoding: .utf8)

        let sync = await service.handle(.init(
            command: "markdown_sync",
            arguments: ["root_dir": .string(rootURL.path)]
        ))
        #expect(sync.ok == true)
        let syncPayload = try #require(sync.payload?.objectValue)
        let counts = try #require(syncPayload["counts"]?.objectValue)
        #expect(counts["updated"]?.intValue == 0)
        #expect(counts["deleted"]?.intValue == 0)

        let get = await service.handle(.init(
            command: "memory_get",
            arguments: ["memory_id": .string(protectedMemoryID)]
        ))
        #expect(get.ok == true)
        let getPayload = try #require(get.payload?.objectValue)
        #expect(getPayload["text"]?.stringValue == protected)
    }
}

@Test
func brokerMarkdownSyncDoesNotDeleteLockedMemoryWhenLineRemoved() async throws {
    try await withAgentBrokerService { service, _ in
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-markdown-locked-delete-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let lockedContent = "Locked F183 markdown memory \(UUID().uuidString)"

        let remember = await service.handle(.init(
            command: "remember",
            arguments: [
                "content": .string(lockedContent),
                "memory_type": .string("fact"),
                "durability": .string("locked"),
            ]
        ))
        #expect(remember.ok == true)

        let export = await service.handle(.init(
            command: "markdown_export",
            arguments: ["output_dir": .string(rootURL.path)]
        ))
        #expect(export.ok == true)
        let exportPayload = try #require(export.payload?.objectValue)
        let memoryPath = try #require(exportPayload["memory_md_path"]?.stringValue)
        let memoryURL = URL(fileURLWithPath: memoryPath)

        let firstSync = await service.handle(.init(
            command: "markdown_sync",
            arguments: ["root_dir": .string(rootURL.path)]
        ))
        #expect(firstSync.ok == true)

        let refreshedExport = await service.handle(.init(
            command: "markdown_export",
            arguments: ["output_dir": .string(rootURL.path)]
        ))
        #expect(refreshedExport.ok == true)
        let lockedEntry = try #require(
            BrokerMarkdownSync.parseFile(at: memoryURL).first { $0.text == lockedContent }
        )
        let lockedMemoryID = try #require(lockedEntry.marker?.memoryID)

        try """
        # MEMORY

        ## fact
        """.write(to: memoryURL, atomically: true, encoding: .utf8)

        let secondSync = await service.handle(.init(
            command: "markdown_sync",
            arguments: ["root_dir": .string(rootURL.path)]
        ))
        #expect(secondSync.ok == true)
        let secondPayload = try #require(secondSync.payload?.objectValue)
        let counts = try #require(secondPayload["counts"]?.objectValue)
        #expect(counts["deleted"]?.intValue == 0)

        let get = await service.handle(.init(
            command: "memory_get",
            arguments: ["memory_id": .string(lockedMemoryID)]
        ))
        #expect(get.ok == true)
        let getPayload = try #require(get.payload?.objectValue)
        #expect(getPayload["text"]?.stringValue == lockedContent)
        #expect(getPayload["metadata"]?.objectValue?[MemoryMetadataKeys.durability]?.stringValue == MemoryDurability.locked.rawValue)
    }
}

@Test
func brokerMarkdownExportSyncRoundTripPreservesEveryDurableText() async throws {
    try await withAgentBrokerService { service, _ in
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-markdown-round-trip-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let suffix = UUID().uuidString
        let contents: [String] = [
            "Plain single-line round trip fact \(suffix)",
            "Release steps \(suffix):\n- tag\n- push",
            "Heading lines \(suffix)\n## not a section\n# not a title",
            "Comment markers \(suffix) <!-- wax:not-a-marker --> and --> arrows",
            "[x] looks like a checkbox \(suffix)",
            "Trailing whitespace \(suffix)   ",
        ]
        for content in contents {
            let remember = await service.handle(.init(
                command: "remember",
                arguments: [
                    "content": .string(content),
                    "memory_type": .string("fact"),
                    "durability": .string("durable"),
                ]
            ))
            #expect(remember.ok == true, "remember failed: \(remember.error ?? "nil")")
        }

        func durableTexts() async throws -> [String] {
            try await service.longTermMemory.corpusSourceDocuments().map(\.text).sorted()
        }
        #expect(try await durableTexts() == contents.sorted())

        // First cycle: sync adopts the exported lines without changing any text.
        let firstExport = await service.handle(.init(
            command: "markdown_export",
            arguments: ["output_dir": .string(rootURL.path)]
        ))
        #expect(firstExport.ok == true)
        let firstSync = await service.handle(.init(
            command: "markdown_sync",
            arguments: ["root_dir": .string(rootURL.path)]
        ))
        #expect(firstSync.ok == true, "markdown_sync failed: \(firstSync.error ?? "nil")")
        let firstCounts = try #require(firstSync.payload?.objectValue?["counts"]?.objectValue)
        #expect(firstCounts["created"]?.intValue == 0)
        #expect(firstCounts["deleted"]?.intValue == 0)
        #expect(try await durableTexts() == contents.sorted())

        // Second cycle on adopted documents: export then sync is a full no-op.
        let secondExport = await service.handle(.init(
            command: "markdown_export",
            arguments: ["output_dir": .string(rootURL.path)]
        ))
        #expect(secondExport.ok == true)
        let memoryPath = try #require(secondExport.payload?.objectValue?["memory_md_path"]?.stringValue)
        let entries = try BrokerMarkdownSync.parseFile(at: URL(fileURLWithPath: memoryPath))
            .filter(\.isManagedImportCandidate)
        #expect(entries.map(\.text).sorted() == contents.sorted())
        let framesBefore = try await service.longTermMemory.corpusSourceDocuments().map(\.frameId).sorted()

        let secondSync = await service.handle(.init(
            command: "markdown_sync",
            arguments: ["root_dir": .string(rootURL.path)]
        ))
        #expect(secondSync.ok == true, "markdown_sync failed: \(secondSync.error ?? "nil")")
        let secondCounts = try #require(secondSync.payload?.objectValue?["counts"]?.objectValue)
        #expect(secondCounts["created"]?.intValue == 0)
        #expect(secondCounts["updated"]?.intValue == 0)
        #expect(secondCounts["deleted"]?.intValue == 0)
        #expect(secondCounts["unchanged"]?.intValue == Int64(contents.count))
        #expect(try await service.longTermMemory.corpusSourceDocuments().map(\.frameId).sorted() == framesBefore)
        #expect(try await durableTexts() == contents.sorted())

        // An edit to an encoded multi-line entry still imports as an update.
        let memoryURL = URL(fileURLWithPath: memoryPath)
        let exported = try String(contentsOf: memoryURL, encoding: .utf8)
        let edited = exported.replacingOccurrences(of: "\\n- push", with: "\\n- push --tags")
        #expect(edited != exported)
        try edited.write(to: memoryURL, atomically: true, encoding: .utf8)
        let editSync = await service.handle(.init(
            command: "markdown_sync",
            arguments: ["root_dir": .string(rootURL.path)]
        ))
        #expect(editSync.ok == true, "markdown_sync failed: \(editSync.error ?? "nil")")
        let editCounts = try #require(editSync.payload?.objectValue?["counts"]?.objectValue)
        #expect(editCounts["updated"]?.intValue == 1)
        #expect(editCounts["deleted"]?.intValue == 0)
        let expectedAfterEdit = contents.map {
            $0 == "Release steps \(suffix):\n- tag\n- push" ? "Release steps \(suffix):\n- tag\n- push --tags" : $0
        }
        #expect(try await durableTexts() == expectedAfterEdit.sorted())
    }
}

@Test
func brokerMarkdownSyncReplacedMemoryIsNotFoundBySearchOrRecall() async throws {
    try await withAgentBrokerService { service, _ in
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-markdown-replaced-search-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let suffix = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)
        let oldToken = "REPLACEDOLD\(suffix)"
        let newToken = "REPLACEDNEW\(suffix)"
        // Long enough to be stored as a document with chunk frames.
        let filler = String(repeating: "Background filler sentence about orbital docking procedures. ", count: 300)
        let remember = await service.handle(.init(
            command: "remember",
            arguments: [
                "content": .string("Replaced memory \(oldToken). \(filler)"),
                "memory_type": .string("fact"),
                "durability": .string("durable"),
            ]
        ))
        #expect(remember.ok == true, "remember failed: \(remember.error ?? "nil")")
        let preSearch = try await service.longTermMemory.searchExecution(query: oldToken, mode: .textOnly)
        #expect(!preSearch.hits.isEmpty)

        let export = await service.handle(.init(
            command: "markdown_export",
            arguments: ["output_dir": .string(rootURL.path)]
        ))
        #expect(export.ok == true)
        let chunkFrames = await service.longTermMemory.wax.frameMetas().filter {
            $0.parentId != nil && $0.status == .active
        }
        #expect(!chunkFrames.isEmpty, "the memory was not stored with chunk frames")
        let memoryPath = try #require(export.payload?.objectValue?["memory_md_path"]?.stringValue)
        let exported = try String(contentsOfFile: memoryPath, encoding: .utf8)
        let edited = exported.replacingOccurrences(of: oldToken, with: newToken)
        #expect(edited != exported)
        try edited.write(toFile: memoryPath, atomically: true, encoding: .utf8)

        let sync = await service.handle(.init(
            command: "markdown_sync",
            arguments: ["root_dir": .string(rootURL.path)]
        ))
        #expect(sync.ok == true, "markdown_sync failed: \(sync.error ?? "nil")")
        #expect(sync.payload?.objectValue?["counts"]?.objectValue?["updated"]?.intValue == 1)

        let search = try await service.longTermMemory.searchExecution(query: oldToken, mode: .textOnly)
        #expect(search.hits.isEmpty, "a replaced memory is still searchable: \(search.hits.map(\.frameId))")
        let recall = try await service.longTermMemory.recallExecution(query: oldToken, mode: .textOnly)
        #expect(
            !recall.context.items.contains { $0.text.contains(oldToken) },
            "a replaced memory is still recalled"
        )
        let newSearch = try await service.longTermMemory.searchExecution(query: newToken, mode: .textOnly)
        #expect(!newSearch.hits.isEmpty)
    }
}

@Test
func brokerMarkdownSyncKeepsMultiLineMemoryFromLegacyExportLine() async throws {
    try await withAgentBrokerService { service, _ in
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-markdown-legacy-multiline-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let content = "Legacy release steps \(UUID().uuidString):\n- tag\n- push"
        let remember = await service.handle(.init(
            command: "remember",
            arguments: [
                "content": .string(content),
                "memory_type": .string("fact"),
                "durability": .string("durable"),
            ]
        ))
        #expect(remember.ok == true)
        let document = try #require(try await service.longTermMemory.corpusSourceDocuments().first)

        // Files exported before single-line encoding wrote the raw text, so the
        // marker landed on the item's last physical line.
        let marker = await service.marker(for: document, kind: .memory)
        let legacyItem = "- \(content) \(BrokerMarkdownSync.markerComment(marker))"
        let memoryURL = rootURL.appendingPathComponent("MEMORY.md")
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        try "# MEMORY\n\n## fact\n\(legacyItem)\n".write(to: memoryURL, atomically: true, encoding: .utf8)

        let sync = await service.handle(.init(
            command: "markdown_sync",
            arguments: ["root_dir": .string(rootURL.path)]
        ))
        #expect(sync.ok == true, "markdown_sync failed: \(sync.error ?? "nil")")
        let counts = try #require(sync.payload?.objectValue?["counts"]?.objectValue)
        #expect(counts["updated"]?.intValue == 0)
        #expect(counts["deleted"]?.intValue == 0)
        let documents = try await service.longTermMemory.corpusSourceDocuments()
        #expect(documents.map(\.text) == [content])
        #expect(documents.map(\.frameId) == [document.frameId])
    }
}
#endif
