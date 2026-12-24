#if MCPServer
import Foundation
import Testing
@testable import Wax
@testable import WaxBroker
import WaxCore
@testable import wax_mcp

@Test
func brokerSearchAppliesLifecycleAndFrameIDFilters() async throws {
    let rootURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("wax-broker-lifecycle-filters-\(UUID().uuidString)", isDirectory: true)
    let storeURL = rootURL.appendingPathComponent("memory.wax")
    let sessionRootURL = rootURL.appendingPathComponent("sessions", isDirectory: true)
    try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: rootURL) }

    let fixture = try await seedLifecycleFilterFixture(at: storeURL)
    let service = try await AgentBrokerService(
        storePath: storeURL.path,
        sessionRootPath: sessionRootURL.path,
        noEmbedder: true,
        embedderChoice: "auto",
        requireVector: false
    )
    do {
        let baseline = await service.handle(.init(
            command: "search",
            arguments: [
                "query": .string(fixture.query),
                "mode": .string("text"),
                "topK": .int(10),
            ]
        ))
        #expect(baseline.ok == true)
        #expect(resultFrameIDs(from: baseline).contains(fixture.replacementFrameID))
        #expect(!resultFrameIDs(from: baseline).contains(fixture.deletedFrameID))
        #expect(!resultFrameIDs(from: baseline).contains(fixture.supersededFrameID))

        let filtered = await service.handle(.init(
            command: "search",
            arguments: [
                "query": .string(fixture.query),
                "mode": .string("text"),
                "topK": .int(10),
                "filters": .object([
                    "include_deleted": .bool(true),
                    "include_superseded": .bool(true),
                    "frame_ids": .array([
                        .from(fixture.deletedFrameID),
                        .from(fixture.supersededFrameID),
                    ]),
                ]),
            ]
        ))
        #expect(filtered.ok == true)
        #expect(resultFrameIDs(from: filtered) == Set([fixture.deletedFrameID, fixture.supersededFrameID]))
        let applied = try #require(filtered.payload?.objectValue?["applied_filters"]?.objectValue)
        #expect(applied["include_deleted"]?.boolValue == true)
        #expect(applied["include_superseded"]?.boolValue == true)
        #expect(applied["frame_ids"]?.arrayValue?.count == 2)
        try await service.close()
    } catch {
        try? await service.close()
        throw error
    }
}

@Test
func brokerSearchRejectsInvalidFrameIDFilters() async throws {
    try await withAgentBrokerService { service, _ in
        let response = await service.handle(.init(
            command: "search",
            arguments: [
                "query": .string("bad frame id filter"),
                "filters": .object([
                    "frame_ids": .array([.double(9_223_372_036_854_775_808)]),
                ]),
            ]
        ))

        #expect(response.ok == false)
        #expect(response.error?.contains("filters.frame_ids must contain only non-negative integers") == true)
    }
}

@Test
func brokerBackedF152RecallAndSearchSupportFilters() async throws {
    try await withAgentBrokerService { service, _ in
        let seed = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let queryToken = "brokerf152filter\(seed.prefix(8))"
        let blockedMarker = "brokerf152blocked\(seed.suffix(8))"
        let allowedMarker = "brokerf152allowed\(seed.dropFirst(8).prefix(8))"

        let blocked = await service.handle(.init(
            command: "remember",
            arguments: [
                "content": .string("\(queryToken) \(blockedMarker)"),
                "metadata": .object(["group": .string("blocked")]),
                "durability": .string("durable"),
            ]
        ))
        #expect(blocked.ok == true)

        let allowed = await service.handle(.init(
            command: "remember",
            arguments: [
                "content": .string("\(queryToken) \(allowedMarker)"),
                "metadata": .object(["group": .string("allowed")]),
                "durability": .string("durable"),
            ]
        ))
        #expect(allowed.ok == true)

        let baselineSearch = await service.handle(.init(
            command: "search",
            arguments: [
                "query": .string(queryToken),
                "mode": .string("text"),
                "topK": .int(10),
            ]
        ))
        #expect(baselineSearch.ok == true)
        let baselinePayload = try #require(baselineSearch.payload?.objectValue)
        let baselineResults = try #require(baselinePayload["results"]?.arrayValue)
        #expect(baselineResults.contains { result in
            guard let object = result.objectValue else { return false }
            return object["preview"]?.stringValue?.contains(blockedMarker) == true
        })

        let filters: AgentBrokerValue = .object([
            "metadata": .object([
                "exact": .object(["group": .string("allowed")]),
            ]),
        ])
        let filteredSearch = await service.handle(.init(
            command: "search",
            arguments: [
                "query": .string(queryToken),
                "mode": .string("text"),
                "topK": .int(10),
                "filters": filters,
            ]
        ))
        #expect(filteredSearch.ok == true)
        let filteredSearchPayload = try #require(filteredSearch.payload?.objectValue)
        let filteredSearchResults = try #require(filteredSearchPayload["results"]?.arrayValue)
        #expect(filteredSearchResults.contains { result in
            guard let object = result.objectValue else { return false }
            return object["preview"]?.stringValue?.contains(allowedMarker) == true
        })
        #expect(!filteredSearchResults.contains { result in
            guard let object = result.objectValue else { return false }
            return object["preview"]?.stringValue?.contains(blockedMarker) == true
        })
        let appliedFilters = try #require(filteredSearchPayload["applied_filters"]?.objectValue)
        let appliedMetadata = try #require(appliedFilters["metadata"]?.objectValue)
        #expect(appliedMetadata["group"]?.stringValue == "allowed")

        let filteredRecall = await service.handle(.init(
            command: "recall",
            arguments: [
                "query": .string(queryToken),
                "mode": .string("text"),
                "limit": .int(10),
                "scope": .string("global"),
                "filters": filters,
            ]
        ))
        #expect(filteredRecall.ok == true)
        let filteredRecallPayload = try #require(filteredRecall.payload?.objectValue)
        let filteredRecallResults = try #require(filteredRecallPayload["results"]?.arrayValue)
        #expect(filteredRecallResults.contains { result in
            guard let object = result.objectValue else { return false }
            return object["text"]?.stringValue?.contains(allowedMarker) == true
        })
        #expect(!filteredRecallResults.contains { result in
            guard let object = result.objectValue else { return false }
            return object["text"]?.stringValue?.contains(blockedMarker) == true
        })
    }
}

@Test
func recallAndSearchSupportMetadataExactFilters() async throws {
    try await withAgentBrokerService { service, _ in
        let seed = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let queryToken = "metadatafilterquery\(seed.prefix(8))"
        let blockedMarker = "metadatablocked\(seed.suffix(8))"
        let allowedMarker = "metadataallowed\(seed.dropFirst(8).prefix(8))"
        let blockedNeedle = String(blockedMarker.prefix(12))
        let allowedNeedle = String(allowedMarker.prefix(12))

        let blockedRemember = await WaxMCPTools.handleCall(
            params: .init(
                name: "remember",
                arguments: [
                    "content": .string("\(queryToken) \(blockedMarker)"),
                    "metadata": .object(["group": .string("blocked")]),
                ]
            ),
            broker: service
        )
        #expect(blockedRemember.isError != true)

        let allowedRemember = await WaxMCPTools.handleCall(
            params: .init(
                name: "remember",
                arguments: [
                    "content": .string("\(queryToken) \(allowedMarker)"),
                    "metadata": .object(["group": .string("allowed")]),
                ]
            ),
            broker: service
        )
        #expect(allowedRemember.isError != true)

        let baselineSearch = await WaxMCPTools.handleCall(
            params: .init(
                name: "search",
                arguments: ["query": .string(queryToken), "mode": .string("text"), "topK": .int(10)]
            ),
            broker: service
        )
        #expect(baselineSearch.isError != true)
        #expect(firstText(in: baselineSearch).contains(blockedNeedle))

        let filteredSearch = await WaxMCPTools.handleCall(
            params: .init(
                name: "search",
                arguments: [
                    "query": .string(queryToken),
                    "mode": .string("text"),
                    "topK": .int(10),
                    "filters": .object([
                        "metadata": .object([
                            "exact": .object(["group": .string("allowed")]),
                        ]),
                    ]),
                ]
            ),
            broker: service
        )
        #expect(filteredSearch.isError != true)
        #expect(firstText(in: filteredSearch).contains(allowedNeedle))
        #expect(!firstText(in: filteredSearch).contains(blockedNeedle))

        let baselineRecall = await WaxMCPTools.handleCall(
            params: .init(name: "recall", arguments: ["query": .string(queryToken), "limit": .int(10), "scope": .string("global")]),
            broker: service
        )
        #expect(baselineRecall.isError != true)
        #expect(firstText(in: baselineRecall).contains(blockedNeedle))

        let filteredRecall = await WaxMCPTools.handleCall(
            params: .init(
                name: "recall",
                arguments: [
                    "query": .string(queryToken),
                    "limit": .int(10),
                    "scope": .string("global"),
                    "filters": .object([
                        "metadata": .object([
                            "exact": .object(["group": .string("allowed")]),
                        ]),
                    ]),
                ]
            ),
            broker: service
        )
        #expect(filteredRecall.isError != true)
        #expect(firstText(in: filteredRecall).contains(allowedNeedle))
        #expect(!firstText(in: filteredRecall).contains(blockedNeedle))
    }
}

@Test
func searchAcceptsLifecycleAndFrameIDFilters() async throws {
    let rootURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("wax-mcp-lifecycle-filters-\(UUID().uuidString)", isDirectory: true)
    let storeURL = rootURL.appendingPathComponent("memory.wax")
    let sessionRootURL = rootURL.appendingPathComponent("sessions", isDirectory: true)
    try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: rootURL) }

    let fixture = try await seedLifecycleFilterFixture(at: storeURL)
    let service = try await AgentBrokerService(
        storePath: storeURL.path,
        sessionRootPath: sessionRootURL.path,
        noEmbedder: true,
        embedderChoice: "auto",
        requireVector: false
    )
    defer { Task { try? await service.close() } }

    do {
        let baselineSearch = await WaxMCPTools.handleCall(
            params: .init(
                name: "search",
                arguments: [
                    "query": .string(fixture.query),
                    "mode": .string("text"),
                    "topK": .int(10),
                ]
            ),
            broker: service
        )
        #expect(baselineSearch.isError != true)
        let baselineJSON = try parseJSONResource(in: baselineSearch, uriSuffix: "search-summary")
        #expect(resultFrameIDs(fromToolJSON: baselineJSON).contains(fixture.replacementFrameID))
        #expect(!resultFrameIDs(fromToolJSON: baselineJSON).contains(fixture.deletedFrameID))
        #expect(!resultFrameIDs(fromToolJSON: baselineJSON).contains(fixture.supersededFrameID))

        let filteredSearch = await WaxMCPTools.handleCall(
            params: .init(
                name: "search",
                arguments: [
                    "query": .string(fixture.query),
                    "mode": .string("text"),
                    "topK": .int(10),
                    "filters": .object([
                        "include_deleted": .bool(true),
                        "include_superseded": .bool(true),
                        "frame_ids": .array([
                            .int(Int(fixture.deletedFrameID)),
                            .int(Int(fixture.supersededFrameID)),
                        ]),
                    ]),
                ]
            ),
            broker: service
        )
        #expect(filteredSearch.isError != true)
        let filteredJSON = try parseJSONResource(in: filteredSearch, uriSuffix: "search-summary")
        #expect(resultFrameIDs(fromToolJSON: filteredJSON) == Set([fixture.deletedFrameID, fixture.supersededFrameID]))
        let appliedFilters = try #require(filteredJSON["applied_filters"] as? [String: Any])
        #expect(appliedFilters["include_deleted"] as? Bool == true)
        #expect(appliedFilters["include_superseded"] as? Bool == true)
        #expect((appliedFilters["frame_ids"] as? [Int])?.count == 2)
    }
}

private struct LifecycleFilterFixture {
    let query: String
    let deletedFrameID: UInt64
    let supersededFrameID: UInt64
    let replacementFrameID: UInt64
}

private func seedLifecycleFilterFixture(at storeURL: URL) async throws -> LifecycleFilterFixture {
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
    let memory = try await MemoryOrchestrator(at: storeURL, config: config)
    do {
        let fixture = try await seedLifecycleFilterFixture(memory: memory)
        try await memory.close()
        return fixture
    } catch {
        try? await memory.close()
        throw error
    }
}

private func seedLifecycleFilterFixture(memory: MemoryOrchestrator) async throws -> LifecycleFilterFixture {
    let seed = UUID().uuidString.replacingOccurrences(of: "-", with: "")
    let query = "lifecyclefilterquery\(seed.prefix(8))"
    let deletedMarker = "lifecycledeleted\(seed.dropFirst(8).prefix(8))"
    let supersededMarker = "lifecyclesuperseded\(seed.dropFirst(16).prefix(8))"
    let replacementMarker = "lifecyclereplacement\(seed.dropFirst(24).prefix(8))"

    try await memory.ingestCorpusDocumentsTextOnly([
        .init(timestampMs: 1_800_000_001_000, text: "\(query) \(deletedMarker)", metadata: ["fixture": "deleted"]),
        .init(timestampMs: 1_800_000_002_000, text: "\(query) \(supersededMarker)", metadata: ["fixture": "superseded"]),
        .init(timestampMs: 1_800_000_003_000, text: "\(query) \(replacementMarker)", metadata: ["fixture": "replacement"]),
    ])
    let wax = await memory.wax
    try await wax.commit()

    let documents = try await memory.corpusSourceDocuments()
    func frameID(containing marker: String) throws -> UInt64 {
        guard let document = documents.first(where: { $0.text.contains(marker) }) else {
            throw NSError(
                domain: "WaxMCPServerTests",
                code: 9,
                userInfo: [NSLocalizedDescriptionKey: "Missing seeded document for marker \(marker)"]
            )
        }
        return document.frameId
    }

    let deletedFrameID = try frameID(containing: deletedMarker)
    let supersededFrameID = try frameID(containing: supersededMarker)
    let replacementFrameID = try frameID(containing: replacementMarker)
    try await wax.delete(frameId: deletedFrameID)
    try await wax.supersede(supersededId: supersededFrameID, supersedingId: replacementFrameID)
    try await wax.commit()

    return LifecycleFilterFixture(
        query: query,
        deletedFrameID: deletedFrameID,
        supersededFrameID: supersededFrameID,
        replacementFrameID: replacementFrameID
    )
}

private func resultFrameIDs(from response: AgentBrokerResponse) -> Set<UInt64> {
    guard let rows = response.payload?.objectValue?["results"]?.arrayValue else {
        return []
    }
    return Set(rows.compactMap { row in
        guard let raw = row.objectValue?["frameId"]?.intValue, raw >= 0 else {
            return nil
        }
        return UInt64(raw)
    })
}

private func resultFrameIDs(fromToolJSON object: [String: Any]) -> Set<UInt64> {
    guard let rows = object["results"] as? [[String: Any]] else {
        return []
    }
    return Set(rows.compactMap { row in
        if let value = row["frameId"] as? Int, value >= 0 {
            return UInt64(value)
        }
        if let value = row["frameId"] as? UInt64 {
            return value
        }
        return nil
    })
}
#endif
