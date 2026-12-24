#if canImport(CoreML)
@preconcurrency import CoreML
import Foundation
import WaxCore
import WaxVectorSearch

/// What sets one bundled sentence model apart from the others.
///
/// Every such model is a BERT encoder with 384 dimensions whose Core ML graph pools and
/// L2-normalizes, so its `embeddings` output is the final vector. MiniLM's graph leaves the
/// normalization to its embedder, which is why it doesn't use this.
@available(macOS 15.0, iOS 18.0, *)
package protocol SentenceEmbeddingModel: Sendable {
    /// What errors and logs call the model.
    static var name: String { get }
    /// The identity a store records for vectors from this model.
    static var identity: EmbeddingIdentity { get }
    /// What the model expects before a search query.
    static var queryPrefix: String { get }
    /// What the model expects before a document.
    static var passagePrefix: String { get }
    /// The compiled model in the resources of the model's own target.
    static var bundledModelURL: URL? { get }
    /// Shared by every embedder of this model in the process.
    static var runtime: SentenceModelRuntime { get }
}

/// The loaded copies of one model and the queue their predictions run on.
@available(macOS 15.0, iOS 18.0, *)
package final class SentenceModelRuntime: Sendable {
    /// Dedicated queue for CoreML prediction calls. CoreML's `model.prediction()` is synchronous
    /// and can block for seconds during sequence-length recompilation. Running it on a dedicated
    /// (non-cooperative) queue prevents starvation of the Swift concurrency cooperative thread pool,
    /// which the MCP server's transport readLoop and send operations depend on for progress.
    ///
    /// `.workItem` drains the autorelease pool after every prediction. CoreML autoreleases
    /// IOSurface-backed outputs, and a GCD thread otherwise drains only when it goes idle, so
    /// back-to-back predictions from concurrent callers grow memory until IOSurface allocation
    /// fails with an uncaught NSException ("Failed to allocate E5 buffer object").
    let predictionQueue: DispatchQueue
    let cache: SentenceModelCache

    package init<Model: SentenceEmbeddingModel>(for model: Model.Type, queueLabel: String) {
        predictionQueue = DispatchQueue(
            label: queueLabel,
            qos: .userInitiated,
            autoreleaseFrequency: .workItem
        )
        cache = SentenceModelCache { configuration in
            guard let url = Model.bundledModelURL else {
                throw SentenceEmbeddings<Model>.InitError.missingModelResource
            }
            return try MLModel(contentsOf: url, configuration: configuration)
        }
    }
}

/// Process-wide cache of loaded models, one per compute-unit configuration.
///
/// Callers asking for the same configuration share one load, so one configuration is never
/// compiled twice at once. A load for one configuration never waits for a load of another: a
/// GPU load of a model with range input shapes can spend many minutes in MPSGraph shape
/// solving, and it must not stall the CPU load.
@available(macOS 15.0, iOS 18.0, *)
package final class SentenceModelCache: Sendable {
    private struct Key: Hashable {
        let computeUnits: MLComputeUnits
        let allowLowPrecisionAccumulationOnGPU: Bool
    }

    private let models = KeyedLoadCache<Key, MLModel>()
    private let loader: @Sendable (MLModelConfiguration) throws -> MLModel

    package init(loader: @escaping @Sendable (MLModelConfiguration) throws -> MLModel) {
        self.loader = loader
    }

    package func model(configuration: MLModelConfiguration) throws -> MLModel {
        let hasParameters = !(configuration.parameters?.isEmpty ?? true)
        if configuration.preferredMetalDevice != nil || hasParameters {
            return try loader(configuration)
        }
        let key = Key(
            computeUnits: configuration.computeUnits,
            allowLowPrecisionAccumulationOnGPU: configuration.allowLowPrecisionAccumulationOnGPU
        )
        return try models.value(for: key) { try loader(configuration) }
    }
}
#endif // canImport(CoreML)
