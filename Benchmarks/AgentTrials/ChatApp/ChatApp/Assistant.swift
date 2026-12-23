import Foundation

/// Stands in for a language model, so the app runs offline and answers predictably.
struct Assistant {
    /// Answers `message` using only the memories it is given.
    func reply(to message: String, memories: [String]) async -> String {
        guard !memories.isEmpty else { return "I don't know anything about that yet." }
        return "Here's what I remember: " + memories.joined(separator: " | ")
    }
}
