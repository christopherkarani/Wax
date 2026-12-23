import Foundation
import WaxCore

/// The part of a chat that a model reads at once.
struct FactWindow: Sendable, Equatable {
    struct Message: Sendable, Equatable {
        var id: MemoryID
        /// Who said it, as written in front of the message; `nil` when the text names them itself.
        var speaker: String?
        /// The stored text.
        var text: String
        var savedAtMs: Int64
        /// Facts come only from what people say. Replies of an assistant are there to
        /// understand them.
        var isFromPerson: Bool

        var line: String {
            speaker.map { "\($0): \(text)" } ?? text
        }
    }

    /// What someone is called whose name the store does not know.
    static let unnamedPerson = "User"

    struct Limits: Sendable {
        var messages = 10
        var earlierMessages = 4
        /// Of the new messages together. Fits a 4,096-token window with room for the reply.
        var characters = 5_000
        /// A longer pause starts a new window.
        var pauseMs: Int64 = 3_600_000
    }

    var user: String?
    /// Read before; only for context.
    var earlier: [Message]
    var messages: [Message]

    /// The name in "Caroline: I went…", as chat exports are saved.
    static func namedSpeaker(in text: String) -> String? {
        guard let colon = text.prefix(40).firstIndex(of: ":") else { return nil }
        let name = text[..<colon]
        let words = name.split(separator: " ")
        guard (1...3).contains(words.count), words.allSatisfy({ $0.first?.isUppercase == true }) else { return nil }
        return String(name)
    }

    /// The first window of `pending`, which is not empty and in the order it was saved.
    static func next(
        in pending: [(user: String?, message: Message)],
        after read: [(user: String?, message: Message)],
        limits: Limits
    ) -> FactWindow {
        let first = pending[0]
        var window = FactWindow(user: first.user, earlier: [], messages: [first.message])
        var characters = first.message.text.count
        for next in pending.dropFirst() {
            characters += next.message.text.count
            guard next.user == first.user,
                  window.messages.count < limits.messages,
                  characters <= limits.characters,
                  let last = window.messages.last,
                  next.message.savedAtMs - last.savedAtMs <= limits.pauseMs else { break }
            window.messages.append(next.message)
        }
        var oldest = first.message
        var room = limits.characters / 3
        for previous in read.reversed() {
            room -= previous.message.text.count
            guard previous.user == first.user,
                  window.earlier.count < limits.earlierMessages,
                  room >= 0,
                  oldest.savedAtMs - previous.message.savedAtMs <= limits.pauseMs else { break }
            window.earlier.insert(previous.message, at: 0)
            oldest = previous.message
        }
        return window
    }
}
