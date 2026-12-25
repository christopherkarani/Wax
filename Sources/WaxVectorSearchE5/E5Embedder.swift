#if canImport(CoreML)
import CoreML
import Foundation
import WaxCore
import WaxSentenceEmbedding
import WaxVectorSearch

/// On-device `intfloat/e5-small-v2`, which uses the same bert-base-uncased WordPiece vocabulary
/// as MiniLM and Arctic. Its CoreML graph mean-pools over the attention mask and L2-normalizes.
@available(macOS 15.0, iOS 18.0, *)
package enum E5SmallV2: SentenceEmbeddingModel {
    package static let name = "E5"

    package static let identity = EmbeddingIdentity(
        provider: "Wax",
        // The suffix marks query/passage-prefixed vectors, so a store written by the earlier
        // unprefixed e5 build refuses to open instead of mixing two embedding spaces.
        model: "E5SmallV2-prefixed",
        dimensions: 384,
        normalized: true
    )

    /// The prefixes e5 was trained with: `"query: "` for retrieval queries and
    /// `"passage: "` for the documents they search.
    package static let queryPrefix = "query: "
    package static let passagePrefix = "passage: "

    package static var bundledModelURL: URL? {
        WaxBundleResolver.resolveModule(named: "Wax_WaxVectorSearchE5.bundle", moduleFallback: .module)
            .url(forResource: "e5-small-v2", withExtension: "mlmodelc")
    }

    package static let runtime = SentenceModelRuntime(for: E5SmallV2.self, queueLabel: "wax.e5.coreml-prediction")
}

@available(macOS 15.0, iOS 18.0, *)
package typealias E5Embeddings = SentenceEmbeddings<E5SmallV2>

@available(macOS 15.0, iOS 18.0, *)
package typealias E5Embedder = SentenceEmbedder<E5SmallV2>
#endif // canImport(CoreML)
