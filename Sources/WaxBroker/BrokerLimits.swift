import Foundation

/// Shared broker argument limits used by decode and handlers.
///
/// Kept independent of ``AgentBrokerService`` so ``BrokerCommand`` decode
/// does not depend on the service actor.
package enum BrokerLimits {
    package static let maxContentBytes = 128 * 1024
    package static let maxTopK = 200
    package static let maxRecallLimit = 100
    /// Most memory IDs one `recall(ids:)` fetch returns. Matches
    /// ``maxRecallLimit``, so every id of the largest recall fits one fetch.
    package static let maxRecallFetchIDs = 100
    /// Most hits a `recall(file:)` lookup returns.
    package static let maxRecallFileLimit = 20
    package static let maxGraphLimit = 500
    package static let maxEntityResolveLimit = 100
    package static let maxGraphIdentifierBytes = 256
    package static let maxGraphKindBytes = 64
    package static let maxMemoryIDBytes = 512
    package static let maxPathBytes = 4096
    package static let maxCompactContextTokenBudget = 32_000
    package static let maxCompactContextItems = 64
    /// Bounds for the handoff projection returned by `session_open`.
    ///
    /// The token limit is enforced with the shared deterministic BPE tokenizer
    /// while the byte limit keeps the bootstrap payload bounded before counting.
    package static let maxSessionOpenHandoffContentBytes = 2_048
    package static let maxSessionOpenHandoffContentTokens = 256
    package static let maxSessionOpenPendingTasks = 3
    package static let maxSessionOpenPendingTaskBytes = 256

    /// Longest a broker request waits for a loading embedder before remember
    /// fails or recall degrades to text.
    package static let embedderReadyWaitSeconds: Double = 30
    /// Headroom the client keeps past the broker's embedder wait so it does not
    /// give up at the same instant the broker commits.
    package static let clientResponseHeadroomSeconds: Double = 15
    /// Default client response timeout; strictly greater than the broker-side wait.
    package static let defaultClientResponseTimeoutSeconds =
        embedderReadyWaitSeconds + clientResponseHeadroomSeconds
}
