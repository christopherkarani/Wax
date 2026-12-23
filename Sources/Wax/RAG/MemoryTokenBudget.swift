/// How much of a model's prompt recalled memory may take, in tokens.
public enum MemoryTokenBudget: Sendable, Equatable {
    /// A quarter of the model's context window, and never more than 2,000 tokens. The window is
    /// read from Apple's on-device model; for a model that does not report one, 4,096 tokens
    /// is assumed.
    case automatic
    /// Like ``automatic``, for a model whose context window you know.
    case automaticForWindow(Int)
    /// An exact limit.
    case tokens(Int)

    static let largestAutomaticLimit = 2_000
    static let assumedWindow = 4_096

    /// The most tokens recalled memory may take, headings and tags included.
    ///
    /// - Parameter contextSize: The context window the model reports, used by ``automatic``.
    public func limit(contextSize: Int? = nil) -> Int {
        let window: Int
        switch self {
        case .tokens(let limit):
            return max(0, limit)
        case .automatic:
            window = contextSize ?? Self.assumedWindow
        case .automaticForWindow(let size):
            window = size
        }
        return min(Self.largestAutomaticLimit, max(0, window) / 4)
    }
}
