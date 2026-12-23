import Foundation

/// A language model that a ``FactWriter`` asks to read chats.
package protocol FactModel: Sendable {
    /// Recorded with every fact it writes, such as `apple-3b`.
    var name: String { get }

    /// The model's plain text reply.
    ///
    /// - Throws: ``FactModelRefusal`` when asking about this text again cannot help. Any other
    ///   error stops the run, which later continues at the same place.
    func reply(instructions: String, prompt: String) async throws -> String
}

/// The model will not answer about this text.
package struct FactModelRefusal: Error {
    package var reason: String

    package init(reason: String) {
        self.reason = reason
    }
}
