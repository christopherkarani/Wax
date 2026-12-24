#if canImport(CoreML)
import CoreML
import Foundation
import WaxCore
import WaxSentenceEmbedding
import WaxVectorSearch

/// On-device Snowflake Arctic Embed Small, which uses the same BERT WordPiece tokenizer as
/// MiniLM. Its CoreML graph extracts the CLS vector and L2-normalizes.
@available(macOS 15.0, iOS 18.0, *)
package enum ArcticEmbedSmall: SentenceEmbeddingModel {
    package static let name = "Arctic"

    package static let identity = EmbeddingIdentity(
        provider: "Wax",
        model: "ArcticEmbedS",
        dimensions: 384,
        normalized: true
    )

    /// The query prefix recommended by Snowflake for Arctic retrieval tasks. Documents take none.
    package static let queryPrefix = "Represent this sentence for searching relevant passages: "
    package static let passagePrefix = ""

    package static var bundledModelURL: URL? {
        WaxBundleResolver.resolveModule(named: "Wax_WaxVectorSearchArctic.bundle", moduleFallback: .module)
            .url(forResource: "snowflake-arctic-embed-s", withExtension: "mlmodelc")
    }

    package static let runtime = SentenceModelRuntime(
        for: ArcticEmbedSmall.self,
        queueLabel: "wax.arctic.coreml-prediction"
    )
}

@available(macOS 15.0, iOS 18.0, *)
package typealias ArcticEmbeddings = SentenceEmbeddings<ArcticEmbedSmall>

@available(macOS 15.0, iOS 18.0, *)
package typealias ArcticEmbedder = SentenceEmbedder<ArcticEmbedSmall>
#endif // canImport(CoreML)
