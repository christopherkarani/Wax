#if canImport(CoreML)
@preconcurrency import CoreML
import Foundation
import WaxBertTokenizer
import WaxCore

/// Loads a bundled sentence model and turns text into its 384-dimensional vectors.
@available(macOS 15.0, iOS 18.0, *)
package final class SentenceEmbeddings<Model: SentenceEmbeddingModel> {
    package typealias ModelCache = SentenceModelCache

    package enum InitError: LocalizedError, Sendable {
        case missingModelResource
        case modelLoadFailed(String)
        case tokenizerLoadFailed(String)
        case unsupportedComputeUnits(String)

        package var errorDescription: String? {
            switch self {
            case .missingModelResource:
                return "Could not find the \(Model.name) Core ML model in its resource bundle."
            case .modelLoadFailed(let details):
                return "Failed to load the \(Model.name) Core ML model: \(details)"
            case .tokenizerLoadFailed(let details):
                return "Failed to initialize tokenizer: \(details)"
            case .unsupportedComputeUnits(let details):
                return "The \(Model.name) Core ML model cannot load with \(details) compute units: its range input shapes keep MPSGraph shape solving running for minutes. Use cpuOnly (the default), cpuAndNeuralEngine or all."
            }
        }
    }

    /// The Core ML output was not a finite sentence-embedding tensor of the expected layout.
    package enum OutputError: LocalizedError, Sendable, Equatable {
        case missingOutput(name: String)
        case unsupportedDataType(rawValue: Int)
        case unexpectedShape(shape: [Int], batchSize: Int, outputDimension: Int)
        case nonFiniteValue

        package var errorDescription: String? {
            switch self {
            case .missingOutput(let name):
                return "\(Model.name) Core ML prediction has no multi-array output named '\(name)'."
            case .unsupportedDataType(let rawValue):
                return "\(Model.name) Core ML output has unsupported data type \(rawValue); expected Float16 or Float32."
            case .unexpectedShape(let shape, let batchSize, let outputDimension):
                return "\(Model.name) Core ML output shape \(shape) does not match \(batchSize) x \(outputDimension) sentence embeddings."
            case .nonFiniteValue:
                return "\(Model.name) Core ML output contains a non-finite value."
            }
        }
    }

    package struct Overrides: Sendable {
        package var modelURLProvider: (@Sendable () -> URL?)?
        package var tokenizerFactory: (@Sendable () throws -> BertTokenizer)?
        package var usesBundleFallback = true
        package var blockingModelLoadDelay: Duration?

        package static var `default`: Overrides { Overrides() }

        package static var missingModel: Overrides {
            Overrides(modelURLProvider: { nil }, usesBundleFallback: false)
        }

        package static var missingTokenizer: Overrides {
            Overrides(tokenizerFactory: { throw InitError.tokenizerLoadFailed("override requested failure") })
        }
    }

    private let model: SentenceModel
    package let tokenizer: BertTokenizer
    package let inputDimension: Int = 512
    package let outputDimension: Int = 384
    private static var sequenceLengthBuckets: [Int] { [32, 64, 128, 256, 384, 512] }

    package var computeUnits: MLComputeUnits {
        model.computeUnits
    }

    package convenience init(configuration: MLModelConfiguration? = nil) throws {
        try self.init(configuration: configuration, overrides: .default)
    }

    package static func make(
        configuration: MLModelConfiguration? = nil,
        overrides: Overrides = .default,
        timeout: Duration
    ) async throws -> SentenceEmbeddings {
        // Before the timeout: a refusal must not wait on a busy cooperative pool.
        try refuseUnsupportedComputeUnits(configuration, overrides: overrides)
        return try await AsyncTimeout.run(timeout: timeout, operation: "\(Model.name) model load") {
            // The Core ML load blocks its thread, and keeps running after a timeout.
            try await BlockingWork.run { try SentenceEmbeddings(configuration: configuration, overrides: overrides) }
        }
    }

    package init(configuration: MLModelConfiguration? = nil, overrides: Overrides) throws {
        try Self.refuseUnsupportedComputeUnits(configuration, overrides: overrides)
        let config = configuration ?? {
            let defaultConfig = MLModelConfiguration()
            // CPU by default: the Neural Engine path intermittently returns non-finite
            // embeddings for Arctic. ANE stays available as an explicit opt-in.
            defaultConfig.computeUnits = .cpuOnly
            defaultConfig.allowLowPrecisionAccumulationOnGPU = true
            return defaultConfig
        }()

        let tokenizer: BertTokenizer
        do {
            if let factory = overrides.tokenizerFactory {
                tokenizer = try factory()
            } else {
                tokenizer = try BertTokenizer()
            }
        } catch {
            if let initError = error as? InitError {
                throw initError
            }
            throw InitError.tokenizerLoadFailed(error.localizedDescription)
        }

        let model: SentenceModel
        do {
            model = SentenceModel(core: try Self.loadModel(configuration: config, overrides: overrides))
        } catch {
            if let initError = error as? InitError {
                throw initError
            }
            throw InitError.modelLoadFailed(error.localizedDescription)
        }

        self.tokenizer = tokenizer
        self.model = model
    }

    // MARK: - Off-Pool Prediction

    /// Dispatches CoreML prediction to a dedicated non-cooperative queue to prevent
    /// starvation of the Swift concurrency cooperative thread pool.
    ///
    /// Prediction and decode errors propagate to the caller; they are never mapped to `nil`.
    package func batchPredictionOffPool(
        inputIds: MLMultiArray,
        attentionMask: MLMultiArray,
        batchSize: Int
    ) async throws -> [[Float]] {
        let localModel = model
        let outputDimension = self.outputDimension
        return try await withCheckedThrowingContinuation { continuation in
            Model.runtime.predictionQueue.async {
                do {
                    let prediction = try localModel.prediction(inputIds: inputIds, attentionMask: attentionMask)
                    guard let embeddings = prediction.featureValue(for: "embeddings")?.multiArrayValue else {
                        throw OutputError.missingOutput(name: "embeddings")
                    }
                    let decoded = try Self.decodeEmbeddings(
                        embeddings,
                        batchSize: batchSize,
                        outputDimension: outputDimension
                    )
                    continuation.resume(returning: decoded)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    // MARK: - Dense Embeddings

    /// Encode a single sentence to a 384-dimensional embedding vector.
    package func encode(sentence: String) async throws -> [Float]? {
        guard let batchInputs = try? tokenizer.buildBatchInputs(
            sentences: [sentence],
            sequenceLengthBuckets: Self.sequenceLengthBuckets
        ), batchInputs.sequenceLength > 0 else { return nil }

        let embeddings = try await batchPredictionOffPool(
            inputIds: batchInputs.inputIds,
            attentionMask: batchInputs.attentionMask,
            batchSize: 1
        )
        return embeddings.first
    }

    /// Encode a batch of sentences to embedding vectors, with optional buffer reuse for efficiency.
    package func encode(batch sentences: [String]) async throws -> [[Float]]? {
        var reuse: BatchInputBuffers?
        return try await encode(batch: sentences, reuseBuffers: &reuse)
    }

    package func encode(
        batch sentences: [String],
        reuseBuffers: inout BatchInputBuffers?
    ) async throws -> [[Float]]? {
        guard !sentences.isEmpty else { return [] }

        guard let batchInputs = try? tokenizer.buildBatchInputsWithReuse(
            sentences: sentences,
            sequenceLengthBuckets: Self.sequenceLengthBuckets,
            reuse: &reuseBuffers
        ), batchInputs.sequenceLength > 0 else { return [] }

        return try await batchPredictionOffPool(
            inputIds: batchInputs.inputIds,
            attentionMask: batchInputs.attentionMask,
            batchSize: sentences.count
        )
    }
}

@available(macOS 15.0, iOS 18.0, *)
private extension SentenceEmbeddings {
    static func loadModel(configuration: MLModelConfiguration, overrides: Overrides) throws -> MLModel {
        applyBlockingLoadDelay(overrides)

        if let modelURLProvider = overrides.modelURLProvider {
            guard let modelURL = modelURLProvider() else {
                throw InitError.missingModelResource
            }
            do {
                return try MLModel(contentsOf: modelURL, configuration: configuration)
            } catch {
                throw InitError.modelLoadFailed(error.localizedDescription)
            }
        }

        guard overrides.usesBundleFallback else {
            throw InitError.missingModelResource
        }

        do {
            return try Model.runtime.cache.model(configuration: configuration)
        } catch {
            throw InitError.modelLoadFailed(error.localizedDescription)
        }
    }

    /// The bundled graph has range input shapes (batch 1-64, sequence 32-512). With cpuAndGPU,
    /// MPSGraph shape solving outlasts any load timeout (still running after 120 s; over 10
    /// minutes reported), so it is refused instead of stalling. `.all` and `.cpuAndNeuralEngine`
    /// load in seconds. Only the bundled model is refused; a model from `modelURLProvider` may
    /// have fixed shapes. This runs before any load work, so a slow load cannot delay it.
    static func refuseUnsupportedComputeUnits(
        _ configuration: MLModelConfiguration?,
        overrides: Overrides
    ) throws {
        guard overrides.modelURLProvider == nil,
              overrides.usesBundleFallback,
              configuration?.computeUnits == .cpuAndGPU
        else { return }
        throw InitError.unsupportedComputeUnits("cpuAndGPU")
    }

    static func applyBlockingLoadDelay(_ overrides: Overrides) {
        guard let delay = overrides.blockingModelLoadDelay else { return }
        let components = delay.components
        let seconds = TimeInterval(components.seconds)
        let attoseconds = TimeInterval(components.attoseconds) / 1_000_000_000_000_000_000
        let interval = max(0, seconds + attoseconds)
        guard interval > 0 else { return }
        Thread.sleep(forTimeInterval: interval)
    }
}

/// A loaded Core ML model. Predictions are safe to run concurrently.
@available(macOS 15.0, iOS 18.0, *)
private struct SentenceModel: @unchecked Sendable {
    let core: MLModel

    var computeUnits: MLComputeUnits { core.configuration.computeUnits }

    func prediction(inputIds: MLMultiArray, attentionMask: MLMultiArray) throws -> any MLFeatureProvider {
        try core.prediction(from: SentenceModelInput(inputIds: inputIds, attentionMask: attentionMask))
    }
}

@available(macOS 15.0, iOS 18.0, *)
private final class SentenceModelInput: MLFeatureProvider {
    private let inputIds: MLMultiArray
    private let attentionMask: MLMultiArray

    init(inputIds: MLMultiArray, attentionMask: MLMultiArray) {
        self.inputIds = inputIds
        self.attentionMask = attentionMask
    }

    let featureNames: Set<String> = ["input_ids", "attention_mask"]

    func featureValue(for featureName: String) -> MLFeatureValue? {
        switch featureName {
        case "input_ids": MLFeatureValue(multiArray: inputIds)
        case "attention_mask": MLFeatureValue(multiArray: attentionMask)
        default: nil
        }
    }
}
#endif // canImport(CoreML)
