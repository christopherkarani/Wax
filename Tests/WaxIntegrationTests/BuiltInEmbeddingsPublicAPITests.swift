import Foundation
import Testing
import Wax

/// The built-ins compiled into this test build: e5, plus MiniLM with its trait.
private let builtIns = BuiltInEmbeddingCompiler.bindingIdentities().keys.sorted { $0.rawValue < $1.rawValue }

@Test(arguments: builtIns)
func builtInEmbeddingsProduceFiniteVectorsAndHybridSearch(provider: BuiltInEmbeddingProvider) async throws {
    try await TempFiles.withTempFile { url in
        // Public defaults must work without callers hand-picking compute units.
        let embedder = try await BuiltInEmbeddings.make(provider)
        let vector = try await embedder.embed("constellation hybrid CoreML")
        #expect(vector.count == embedder.dimensions)
        let allFinite = vector.allSatisfy { $0.isFinite }
        #expect(allFinite)
        #expect(vector.contains(where: { $0 != 0 }))

        let memory = try await Memory(
            at: url,
            config: .init(
                enableVectorSearch: true,
                requireOnDeviceProviders: true,
                embedding: .custom(embedder)
            )
        )
        try await memory.remember(
            "Vector fact: the constellation project uses CoreML embeddings for hybrid search."
        )
        try await memory.flush()
        let hybrid = try await memory.recall(
            "constellation CoreML",
            options: .init(limit: 3, mode: .hybrid(alpha: 0.4))
        )
        #expect(!hybrid.items.isEmpty)
        let joined = hybrid.items.map(\.text).joined(separator: "\n")
        #expect(
            joined.localizedCaseInsensitiveContains("constellation")
                || joined.localizedCaseInsensitiveContains("CoreML")
        )
        try await memory.close()
    }
}

/// cpuOnly alone has produced non-finite MiniLM outputs on Apple Silicon; defaults must
/// fall through to a working unit (ANE preferred) rather than surface NaNs to callers.
@Test(arguments: builtIns)
func builtInEmbeddingsDefaultsSkipBrokenCpuOnlyPath(provider: BuiltInEmbeddingProvider) async throws {
    // Using .default exercises the public compute-unit fallback order.
    let embedder = try await BuiltInEmbeddings.make(provider, options: .default)
    let vector = try await embedder.embed("prefer neural engine over broken cpuOnly")
    #expect(vector.count == 384)
    #expect(vector.allSatisfy { $0.isFinite })
}
