import Foundation
import FoundationModels
import Observation
import Wax

/// Answers with Apple's on-device model, given what the person said in earlier conversations.
@MainActor
@Observable
final class Companion {
    struct Line: Identifiable {
        let id = UUID()
        let isPerson: Bool
        let text: String
    }

    private(set) var lines: [Line] = []
    private(set) var isAnswering = false

    func send(_ message: String) async {
        lines.append(Line(isPerson: true, text: message))
        isAnswering = true
        defer { isAnswering = false }
        // Look up first, so the message doesn't find itself.
        let memories = await recall(message)
        await remember(message)
        lines.append(Line(isPerson: false, text: await answer(message, knowing: memories)))
    }

    private func recall(_ message: String) async -> [String] {
        do {
            let memory = try await AppMemory.shared.value
            return try await memory.search(message) { $0.topK = 5 }.items.map(\.text)
        } catch {
            // The conversation goes on without its memory.
            print("Recall failed: \(error)")
            return []
        }
    }

    /// Saves the person's words only. A saved answer could repeat a memory after they delete it.
    private func remember(_ message: String) async {
        do {
            try await AppMemory.shared.value.remember(message)
        } catch {
            print("Remembering failed: \(error)")
        }
    }

    private func answer(_ message: String, knowing memories: [String]) async -> String {
        guard case .available = SystemLanguageModel.default.availability else {
            return answerWithoutModel(memories, otherwise: "I'll remember that. Turn on Apple Intelligence and I can answer too.")
        }
        // A new session each time: a deleted memory can't linger in an old transcript.
        let session = LanguageModelSession {
            "You are a friendly companion. Answer in one or two sentences."
            if !memories.isEmpty {
                "The person told you this before, and it may help:"
                memories.map { "- \($0)" }.joined(separator: "\n")
            }
        }
        do {
            return try await session.respond(to: message).content
        } catch {
            print("Answering failed: \(error)")
            return answerWithoutModel(memories, otherwise: "I can't answer that right now, but I'll remember it.")
        }
    }

    private func answerWithoutModel(_ memories: [String], otherwise reply: String) -> String {
        memories.isEmpty ? reply : "You told me: " + memories.joined(separator: " ")
    }
}
