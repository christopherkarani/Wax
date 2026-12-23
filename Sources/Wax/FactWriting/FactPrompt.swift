import Foundation

/// What the model is asked, and how its reply is read.
///
/// Replies are plain lines and not guided generation: Apple's permissive guardrails apply only
/// to string replies, and the default ones refuse harmless chats about health or identity.
enum FactPrompt {
    /// Part of the writer name stored with each fact. Raise it when the wording changes.
    static let version = 3

    static let instructions = """
        You turn a chat into short facts for a memory. Write down only what a speaker says about \
        their own life, plans, past, people, things, opinions and feelings.
        Rules:
        - quote: copy the exact words from ONE message that state the fact. Do not change them.
        - fact: one short sentence that makes sense on its own. Start with the person's name. \
        Replace "I", "it", "they" and "that" with what they stand for.
        - Keep every specific detail: names, places, numbers, titles, reasons.
        - Keep words such as "yesterday" or "last week" exactly as said. Do not work out dates.
        - If a message only asks, greets, thanks or praises, write nothing for it.
        - Never guess. If the chat does not say it, leave it out.
        - One fact per detail. Do not repeat a fact.
        """

    /// Ends the prompt: Apple's model ignores a reply format that is only in the instructions.
    /// The example has the speaker of this chat, or the model calls a "User" "the person".
    private static func format(speaker: String) -> String {
        """
        Write one line per fact and nothing else, in this form:
        message number | exact words from that message | fact
        For example, if message 3 is "\(speaker): I adopted a cat yesterday!", write:
        3 | I adopted a cat yesterday! | \(speaker) adopted a cat yesterday.
        Every line needs all three parts. Write NONE if there are no facts.
        """
    }

    static func prompt(for window: FactWindow) -> String {
        var lines: [String] = []
        if !window.earlier.isEmpty {
            lines.append("Earlier messages, only to understand the new ones:")
            lines += window.earlier.map(\.line)
            lines.append("")
        }
        lines.append("New messages:")
        lines += window.messages.enumerated().map { "[\($0.offset + 1)] \($0.element.line)" }
        lines.append("")
        lines.append("Write the facts in the new messages.")
        lines.append("")
        let speaker = window.messages.first(where: \.isFromPerson)?.speaker
        lines.append(format(speaker: speaker ?? "Ana"))
        return lines.joined(separator: "\n")
    }

    struct Line: Equatable {
        /// 1-based, as the model gave it.
        var message: Int
        var quote: String
        var statement: String
    }

    static func lines(in reply: String) -> [Line] {
        reply.split(whereSeparator: \.isNewline).compactMap { line in
            let parts = line.split(separator: "|", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count >= 3, let number = Int(parts[0].filter(\.isNumber)) else { return nil }
            return Line(message: number, quote: parts[1], statement: parts[2])
        }
    }
}
