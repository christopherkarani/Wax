#if canImport(CoreML)
@preconcurrency import CoreML
import Foundation
#if canImport(OSLog)
@preconcurrency import OSLog
#endif
import WaxCore
import WaxVectorSearch

@available(macOS 15.0, iOS 18.0, *)
extension SentenceEmbeddings: @unchecked Sendable {}

/// On-device embedder for a bundled sentence model, with batch support.
///
/// ``embedQuery(_:)`` prepends the model's query prefix; the document paths, ``embed(_:)`` and
/// ``embed(batch:)``, prepend its passage prefix.
@available(macOS 15.0, iOS 18.0, *)
package actor SentenceEmbedder<Model: SentenceEmbeddingModel>:
    EmbeddingProvider, BatchEmbeddingProvider, QueryAwareEmbeddingProvider {
    package nonisolated let dimensions: Int = 384
    /// L2 normalization is baked into the CoreML graph,
    /// so the caller (MemoryOrchestrator.embedOne) should NOT re-normalize.
    package nonisolated let normalize: Bool = false
    /// The identity a store records for vectors from this model.
    package static var bindingIdentity: EmbeddingIdentity { Model.identity }
    package nonisolated let identity: EmbeddingIdentity? = Model.identity

    private nonisolated let model: SentenceEmbeddings<Model>

    /// Configurable batch size to balance throughput and memory usage.
    private let batchSize: Int
    private static var maximumBatchSize: Int { 256 }
    private static var maximumCoreMLPredictionBatchSize: Int { 64 }

    package struct Config {
        package var batchSize: Int
        package var modelConfiguration: MLModelConfiguration?

        package init(batchSize: Int = 256, modelConfiguration: MLModelConfiguration? = nil) {
            self.batchSize = batchSize
            self.modelConfiguration = modelConfiguration
        }
    }

    private init(model: SentenceEmbeddings<Model>, batchSize: Int) {
        self.model = model
        self.batchSize = max(1, batchSize)
        logComputeUnits()
    }

    package init() throws {
        self.model = try SentenceEmbeddings<Model>()
        self.batchSize = Self.maximumBatchSize
        logComputeUnits()
    }

    package init(model: SentenceEmbeddings<Model>) {
        self.init(model: model, batchSize: Self.maximumBatchSize)
    }

    package init(config: Config) throws {
        self.model = try SentenceEmbeddings<Model>(configuration: config.modelConfiguration)
        self.batchSize = max(1, config.batchSize)
        logComputeUnits()
    }

    package init(overrides: SentenceEmbeddings<Model>.Overrides, config: Config = Config()) throws {
        self.model = try SentenceEmbeddings<Model>(configuration: config.modelConfiguration, overrides: overrides)
        self.batchSize = max(1, config.batchSize)
        logComputeUnits()
    }

    package static func make(
        config: Config = Config(),
        overrides: SentenceEmbeddings<Model>.Overrides = .default,
        timeout: Duration,
        skipPrewarm: Bool = false,
        prewarmBatchSize: Int = 1
    ) async throws -> SentenceEmbedder {
        let model = try await SentenceEmbeddings<Model>.make(
            configuration: config.modelConfiguration,
            overrides: overrides,
            timeout: timeout
        )
        let embedder = SentenceEmbedder(model: model, batchSize: max(1, config.batchSize))
        if !skipPrewarm {
            try await AsyncTimeout.run(timeout: timeout, operation: "\(Model.name) embedder prewarm") {
                try await embedder.prewarm(batchSize: prewarmBatchSize)
            }
        }
        return embedder
    }

    // MARK: - Diagnostics

    package nonisolated func isUsingANE() -> Bool {
        return model.computeUnits == .all || model.computeUnits == .cpuAndNeuralEngine
    }

    package nonisolated func currentComputeUnits() -> MLComputeUnits {
        return model.computeUnits
    }

    private nonisolated func logComputeUnits() {
#if canImport(OSLog)
        let logger = Logger(subsystem: "com.wax.vectormodel", category: "SentenceEmbedder")
        let units = currentComputeUnits()
        let aneAvailable = isUsingANE()
        logger.info("\(Model.name, privacy: .public) embedder initialized with computeUnits: \(units.rawValue, privacy: .public)")
        logger.info("ANE configured: \(aneAvailable ? "Yes" : "No", privacy: .public)")
#endif
    }

    // MARK: - EmbeddingProvider

    /// Embed document text with the passage prefix.
    package func embed(_ text: String) async throws -> [Float] {
        try await encode(Model.passagePrefix + text)
    }

    // MARK: - QueryAwareEmbeddingProvider

    /// Embed a retrieval query with the query prefix.
    package func embedQuery(_ text: String) async throws -> [Float] {
        try await encode(Model.queryPrefix + text)
    }

    /// Encodes text that already carries its prefix.
    private func encode(_ prefixedText: String) async throws -> [Float] {
        guard let vector = try await model.encode(sentence: prefixedText) else {
            throw WaxError.io("\(Model.name) embedding failed to produce a vector.")
        }
        if vector.count != dimensions {
            throw WaxError.invalidEmbedding(reason: "\(Model.name) produced \(vector.count) dims, expected \(dimensions).")
        }
        return vector
    }

    // MARK: - BatchEmbeddingProvider

    /// Embed document texts, each with the passage prefix.
    package func embed(batch texts: [String]) async throws -> [[Float]] {
        guard !texts.isEmpty else { return [] }
        let texts = texts.map { Model.passagePrefix + $0 }
        let plannedBatches = Self.planBatchSizes(for: texts.count, maxBatchSize: batchSize)
        var results = Array(repeating: [Float](), count: texts.count)
        var startIndex = 0
        for size in plannedBatches {
            let batchStart = startIndex
            let batchEnd = batchStart + size
            let chunk = Array(texts[batchStart..<batchEnd])
            if size == 1 {
                results[batchStart] = try await encode(chunk[0])
            } else {
                let embeddings = try await embedBatchCoreML(texts: chunk)
                for (offset, vector) in embeddings.enumerated() {
                    results[batchStart + offset] = vector
                }
            }
            startIndex = batchEnd
        }

        return results
    }

    /// Core ML batch prediction path.
    ///
    /// Tokenization happens synchronously on the actor, then prediction is dispatched off the cooperative pool.
    private func embedBatchCoreML(texts: [String]) async throws -> [[Float]] {
        guard let vectors = try await model.encode(batch: texts) else {
            throw WaxError.io("\(Model.name) batch embedding failed.")
        }
        guard vectors.count == texts.count else {
            throw WaxError.io("\(Model.name) batch embedding count mismatch: expected \(texts.count), got \(vectors.count).")
        }
        for vector in vectors {
            if vector.count != dimensions {
                throw WaxError.invalidEmbedding(reason: "\(Model.name) produced \(vector.count) dims, expected \(dimensions).")
            }
        }
        return vectors
    }

    package func prewarm(batchSize: Int = 16) async throws {
        _ = try await embed(" ")

        let medium = String(repeating: "token ", count: 12)
        let longer = String(repeating: "token ", count: 30)
        let longest = String(repeating: "token ", count: 60)
        _ = try await embed(longer)
        _ = try await embed(longest)

        let clamped = max(1, min(batchSize, 32))
        if clamped > 1 {
            let batch = Array(repeating: medium, count: clamped)
            _ = try await embed(batch: batch)
        }
    }
}

@available(macOS 15.0, iOS 18.0, *)
extension SentenceEmbedder {
    /// Builds an embedder with CLI/MCP-friendly defaults and compute-unit fallback.
    package static func makeCommandLineEmbedder(
        prewarmBatchSize: Int = 1,
        skipPrewarm: Bool = false,
        computeUnitsOrder: [MLComputeUnits] = [],
        tuning: CommandLineEmbedderRuntimeTuning = .fromEnvironment()
    ) async throws -> SentenceEmbedder {
        var failures: [String] = []
        let resolvedUnits = resolveComputeUnitsOrder(explicit: computeUnitsOrder, tuning: tuning)
        for units in resolvedUnits {
            let matchingUnit = tuning.computeUnitsOrder.first(where: { $0.coreMLValue == units }) ?? .cpuOnly
            let modelConfiguration = tuning.modelConfiguration(for: matchingUnit)
            do {
                let embedder = try SentenceEmbedder(
                    config: Config(batchSize: tuning.batchSize, modelConfiguration: modelConfiguration)
                )
                // Probe immediately so failing / non-finite compute-unit paths fall through
                // to the next candidate instead of failing later on the first real save/search.
                _ = try await embedder.embed("wax")
                if !skipPrewarm {
                    try await embedder.prewarm(batchSize: prewarmBatchSize)
                }
                return embedder
            } catch {
                failures.append("\(describe(units)): \(error.localizedDescription)")
            }
        }

        throw WaxError.io(
            "\(Model.name) init failed for all compute units (\(failures.joined(separator: " | ")))."
        )
    }

    /// The fallback order when neither the caller nor `WAX_EMBEDDER_COMPUTE_UNITS` chose one.
    /// The Neural Engine path intermittently emits non-finite embeddings for Arctic, and a
    /// single startup probe cannot prove it finite for any model, so ANE is opt-in only.
    /// There is no GPU fallback: ``SentenceEmbeddings`` refuses `.cpuAndGPU`, whose load stalls.
    package static var defaultComputeUnitsOrder: [MLComputeUnits] { [.cpuOnly] }

    /// Explicit order wins, then a customized tuning order, then `defaultComputeUnitsOrder`.
    package static func resolveComputeUnitsOrder(
        explicit: [MLComputeUnits],
        tuning: CommandLineEmbedderRuntimeTuning
    ) -> [MLComputeUnits] {
        if !explicit.isEmpty { return explicit }
        if tuning.computeUnitsOrder != CommandLineEmbedderRuntimeTuning.defaultComputeUnitsOrder {
            return tuning.computeUnitsOrder.map(\.coreMLValue)
        }
        return defaultComputeUnitsOrder
    }

    /// Test helper for deterministic batch planning verification.
    package static func _planBatchSizesForTesting(totalCount: Int, maxBatchSize: Int) -> [Int] {
        planBatchSizes(for: totalCount, maxBatchSize: maxBatchSize)
    }
}

@available(macOS 15.0, iOS 18.0, *)
private extension SentenceEmbedder {
    static func describe(_ units: MLComputeUnits) -> String {
        switch units {
        case .all:
            return "all"
        case .cpuAndGPU:
            return "cpuAndGPU"
        case .cpuAndNeuralEngine:
            return "cpuAndNeuralEngine"
        case .cpuOnly:
            return "cpuOnly"
        @unknown default:
            return "unknown(\(units.rawValue))"
        }
    }

    static func planBatchSizes(for totalCount: Int, maxBatchSize: Int) -> [Int] {
        guard totalCount > 0 else { return [] }
        let clampedMax = Swift.max(1, Swift.min(maxBatchSize, maximumCoreMLPredictionBatchSize))

        if totalCount <= clampedMax {
            return [totalCount]
        }

        let fullBatchCount = totalCount / clampedMax
        let remainder = totalCount % clampedMax
        var sizes = Array(repeating: clampedMax, count: fullBatchCount)
        if remainder > 0 {
            sizes.append(remainder)
        }

        return sizes
    }
}
#endif // canImport(CoreML)
