#if MCPServer
import Foundation
import Testing
@testable import Wax
@testable import WaxBroker
import WaxCore
@testable import wax_mcp

@Test
func statsReportQueryEmbeddingAvailableWithoutIdentityMetadata() async throws {
    let rootURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("wax-mcp-identityless-embedder-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: rootURL) }

    var config = OrchestratorConfig.default
    config.enableVectorSearch = true
    config.queryEmbeddingTimeout = .seconds(1)

    let service = try await AgentBrokerService(
        storePath: rootURL.appendingPathComponent("memory.wax").path,
        sessionRootPath: rootURL.appendingPathComponent("sessions").path,
        noEmbedder: false,
        embedderChoice: "auto",
        requireVector: false,
        embedderOverride: IdentitylessEmbedder(),
        orchestratorConfig: config
    )
    defer { Task { try? await service.close() } }

    let stats = await WaxMCPTools.handleCall(
        params: .init(name: "stats", arguments: [:]),
        broker: service
    )
    #expect(stats.isError != true)
    let statsJSON = try parseJSONText(in: stats)
    #expect((statsJSON["queryEmbeddingAvailable"] as? Bool) == true)
}

@Test
func vectorFallbackIsSurfacedInSearchAndStats() async throws {
    let rootURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("wax-mcp-vector-fallback-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: rootURL) }
    let storeURL = rootURL.appendingPathComponent("memory.wax")
    let sessionRootURL = rootURL.appendingPathComponent("sessions", isDirectory: true)

    do {
        var seedConfig = OrchestratorConfig.default
        seedConfig.enableVectorSearch = false
        seedConfig.enableStructuredMemory = true
        let seeder = try await AgentBrokerService(
            storePath: storeURL.path,
            sessionRootPath: sessionRootURL.path,
            noEmbedder: true,
            embedderChoice: "auto",
            requireVector: false,
            orchestratorConfig: seedConfig
        )
        let remembered = await WaxMCPTools.handleCall(
            params: .init(
                name: "remember",
                arguments: ["content": "VECTOR_FALLBACK_SIGNAL Swift actors"]
            ),
            broker: seeder
        )
        #expect(remembered.isError != true)
        try await seeder.close()
    }

    var config = OrchestratorConfig.default
    config.enableVectorSearch = true
    config.queryEmbeddingTimeout = .milliseconds(25)
    config.rag.searchMode = .hybrid(alpha: 0.5)

    let service = try await AgentBrokerService(
        storePath: storeURL.path,
        sessionRootPath: sessionRootURL.path,
        noEmbedder: false,
        embedderChoice: "auto",
        requireVector: false,
        embedderOverride: HangingCountingEmbedder(),
        orchestratorConfig: config
    )
    defer { Task { try? await service.close() } }

    let search = await WaxMCPTools.handleCall(
        params: .init(
            name: "search",
            arguments: ["query": "VECTOR_FALLBACK_SIGNAL", "mode": "hybrid", "topK": 5]
        ),
        broker: service
    )
    #expect(search.isError != true)
        let payload = try parseJSONResource(in: search, uriSuffix: "/search-summary")
        #expect((payload["requested_mode"] as? String) == "hybrid(alpha=0.500)")
        #expect((payload["effective_mode"] as? String) == "text")
        #expect((payload["query_embedding_state"] as? String) == "timeout")
        let warning = try #require(payload["warning"] as? String)
        #expect(warning.contains("hybrid requested"))
        #expect(warning.contains("used text"))
        let results = try requireArray(payload, key: "results")
        #expect(!results.isEmpty)
        let firstResult = try requireJSONObject(results[0])
        #expect(firstResult["frameId"] != nil)
        #expect(firstResult["sources"] != nil)

    let stats = await WaxMCPTools.handleCall(
        params: .init(name: "stats", arguments: [:]),
        broker: service
    )
    #expect(stats.isError != true)
    let statsJSON = try parseJSONText(in: stats)
    #expect((statsJSON["queryEmbeddingCircuitOpen"] as? Bool) == true)
}

@Test
func vectorSearchRememberFlushRecallHappyPath() async throws {
    try await withVectorBrokerService { service in
        let remember = await WaxMCPTools.handleCall(
            params: .init(name: "remember", arguments: [
                "content": .string("Swift actors provide data isolation through actor-isolated state."),
                "verbosity": .string("verbose"),
            ]),
            broker: service
        )
        #expect(remember.isError != true)
        let rememberJSON = try parseJSONText(in: remember)
        #expect((rememberJSON["status"] as? String) == "ok")
        let framesAdded = rememberJSON["framesAdded"] as? Int ?? 0
        #expect(framesAdded > 0)

        let recall = await WaxMCPTools.handleCall(
            params: .init(name: "recall", arguments: [
                "query": .string("actors"),
                "scope": .string("global"),
            ]),
            broker: service
        )
        #expect(recall.isError != true)
        let recallJSON = try parseJSONText(in: recall)
        #expect((recallJSON["effective_mode"] as? String)?.hasPrefix("hybrid") == true)
        #expect((recallJSON["result_count"] as? Int) == 1)

        let search = await WaxMCPTools.handleCall(
            params: .init(name: "search", arguments: [
                "query": .string("actors"),
                "mode": .string("hybrid"),
            ]),
            broker: service
        )
        #expect(search.isError != true)
    }
}

@Test
func compatibilitySearchAcceptsVectorMode() async throws {
    try await withVectorBrokerService { service in
        let remember = await WaxMCPTools.handleCall(
            params: .init(
                name: "remember",
                arguments: ["content": .string("Vector mode compatibility anchor")]
            ),
            broker: service
        )
        #expect(remember.isError != true)

        let search = await WaxMCPTools.handleCall(
            params: .init(
                name: "search",
                arguments: [
                    "query": .string("Vector mode compatibility anchor"),
                    "mode": .string("vector"),
                    "topK": .int(5),
                ]
            ),
            broker: service
        )

        #expect(search.isError != true)
        #expect(firstText(in: search).contains("Vector mode compatibility anchor"))
    }
}

@Test
func vectorSearchRememberTimesOutWithHangingEmbedder() async throws {
    let rootURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("wax-mcp-hang-remember-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: rootURL) }

    var config = OrchestratorConfig.default
    config.enableVectorSearch = true
    config.ingestEmbeddingTimeout = .milliseconds(100)

    let service = try await AgentBrokerService(
        storePath: rootURL.appendingPathComponent("memory.wax").path,
        sessionRootPath: rootURL.appendingPathComponent("sessions").path,
        noEmbedder: false,
        embedderChoice: "auto",
        requireVector: false,
        embedderOverride: HangingCountingEmbedder(),
        orchestratorConfig: config
    )
    defer { Task { try? await service.close() } }

    let result = await WaxMCPTools.handleCall(
        params: .init(name: "remember", arguments: [
            "content": .string("This should time out."),
        ]),
        broker: service
    )
    #expect(result.isError == true)
    let text = firstText(in: result)
    #expect(text.localizedCaseInsensitiveContains("timeout") || text.localizedCaseInsensitiveContains("timed out"))
}

@Test
func defaultRecallUsesHybridWhenVectorCoverageIsPartial() async throws {
    let rootURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("wax-mcp-partial-vectors-\(UUID().uuidString)", isDirectory: true)
    let storeURL = rootURL.appendingPathComponent("memory.wax")
    let sessionRootURL = rootURL.appendingPathComponent("sessions", isDirectory: true)
    try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: rootURL) }

    var textOnlyConfig = OrchestratorConfig.default
    textOnlyConfig.enableVectorSearch = false
    let textOnly = try await AgentBrokerService(
        storePath: storeURL.path,
        sessionRootPath: sessionRootURL.path,
        noEmbedder: true,
        embedderChoice: "auto",
        requireVector: false,
        orchestratorConfig: textOnlyConfig
    )
    #expect((await textOnly.handle(.init(
        command: "remember",
        arguments: ["content": .string("LEGACY_TEXT_ONLY_PARTIAL_VECTOR_MARKER")]
    ))).ok == true)
    try await textOnly.close()

    var hybridConfig = OrchestratorConfig.default
    hybridConfig.enableVectorSearch = true
    hybridConfig.rag.searchMode = .hybrid(alpha: 0.5)
    let hybrid = try await AgentBrokerService(
        storePath: storeURL.path,
        sessionRootPath: sessionRootURL.path,
        noEmbedder: false,
        embedderChoice: "auto",
        requireVector: false,
        embedderOverride: MCPTestDeterministicEmbedder(),
        orchestratorConfig: hybridConfig,
        automaticEmbeddingBackfill: false
    )
    do {
        #expect((await hybrid.handle(.init(
            command: "remember",
            arguments: ["content": .string("hybrid default query marker for partial vector coverage")]
        ))).ok == true)

        let stats = try #require((await hybrid.handle(.init(command: "stats"))).payload?.objectValue)
        #expect(stats["embeddingStatus"]?.stringValue == "degraded")
        #expect(stats["queryEmbeddingAvailable"]?.boolValue == true)

        // Ordinary prose, not a SCREAMING_SNAKE identifier. Omitted-mode
        // recall must still request hybrid when vector coverage is partial.
        let recalled = await hybrid.handle(.init(
            command: "recall",
            arguments: [
                "query": .string("hybrid default query marker"),
                "scope": .string("global"),
                "limit": .int(5),
                "verbosity": .string("verbose"),
            ]
        ))
        let payload = try #require(recalled.payload?.objectValue)
        #expect(payload["requested_mode"]?.stringValue == "hybrid(alpha=0.500)")
        #expect(payload["effective_mode"]?.stringValue == "hybrid(alpha=0.500)")
        #expect(payload["query_embedding_state"]?.stringValue == "available")
        try await hybrid.close()
    } catch {
        try? await hybrid.close()
        throw error
    }
}

private func withVectorBrokerService(
    _ body: @Sendable (AgentBrokerService) async throws -> Void
) async throws {
    let rootURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("wax-mcp-vector-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: rootURL) }

    var config = OrchestratorConfig.default
    config.enableVectorSearch = true
    config.enableTextSearch = true
    config.ingestEmbeddingTimeout = .seconds(5)
    config.queryEmbeddingTimeout = .seconds(5)
    config.chunking = .tokenCount(targetTokens: 200, overlapTokens: 20)
    config.rag = FastRAGConfig(
        maxContextTokens: 120,
        expansionMaxTokens: 60,
        snippetMaxTokens: 30,
        maxSnippets: 8,
        searchTopK: 20,
        searchMode: .hybrid(alpha: 0.5)
    )

    let service = try await AgentBrokerService(
        storePath: rootURL.appendingPathComponent("memory.wax").path,
        sessionRootPath: rootURL.appendingPathComponent("sessions").path,
        noEmbedder: false,
        embedderChoice: "auto",
        requireVector: false,
        embedderOverride: MCPTestDeterministicEmbedder(),
        orchestratorConfig: config
    )
    var deferredError: Error?
    do {
        try await body(service)
    } catch {
        deferredError = error
    }
    do {
        try await service.close()
    } catch {
        if deferredError == nil {
            deferredError = error
        }
    }
    if let deferredError {
        throw deferredError
    }
}

private actor HangingCountingEmbedder: EmbeddingProvider {
    let dimensions: Int = 2
    let normalize: Bool = true
    let identity: EmbeddingIdentity? = .init(
        provider: "Test",
        model: "Hanging",
        dimensions: 2,
        normalized: true
    )

    func embed(_ text: String) async throws -> [Float] {
        _ = text
        try await Task.sleep(for: .seconds(60))
        return [1.0, 0.0]
    }
}

private actor IdentitylessEmbedder: EmbeddingProvider {
    let dimensions: Int = 2
    let normalize: Bool = true
    let identity: EmbeddingIdentity? = nil

    func embed(_ text: String) async throws -> [Float] {
        _ = text
        return [1.0, 0.0]
    }
}

private struct MCPTestDeterministicEmbedder: EmbeddingProvider, Sendable {
    let dimensions: Int = 2
    let normalize: Bool = true
    let identity: EmbeddingIdentity? = EmbeddingIdentity(
        provider: "MCPTest",
        model: "Deterministic",
        dimensions: 2,
        normalized: true
    )

    func embed(_ text: String) async throws -> [Float] {
        let a = Float(text.utf8.count % 97) / 97.0
        let b = Float(text.unicodeScalars.count % 89) / 89.0
        let norm = sqrt(a * a + b * b)
        guard norm > 0 else { return [1, 0] }
        return [a / norm, b / norm]
    }
}
#endif
