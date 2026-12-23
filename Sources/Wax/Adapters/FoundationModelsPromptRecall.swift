import Foundation

package extension FoundationModelsMemorySessionConfig {
    /// Recalls what goes in front of `prompt`, best first and at most `promptBuilder.maxItems`.
    ///
    /// Shared by ``WaxFoundationModelSession`` and the `waxMemory` profile modifier.
    func recall(for prompt: String, from memory: Memory) async throws -> RAGContext {
        let limit = max(1, promptBuilder.maxItems)
        // A chat's own questions and replies often match a prompt better than the fact that
        // answers it, so look past them before cutting to the limit.
        var context = try await WaxMemoryToolExecutor.searchWithFallback(
            memory: memory,
            config: toolConfig,
            query: prompt,
            topK: max(limit, 20),
            embeddingPolicy: embeddingPolicy
        )
        context.items = Array(context.items.statementsFirst().prefix(limit))
        return context
    }
}

package extension [RAGContext.Item] {
    /// Moves saved chat turns that rarely hold a fact behind everything else, keeping the
    /// search order within each group: first the model's own replies, then questions the user
    /// asked. Text that isn't a chat turn stays where it ranks.
    func statementsFirst() -> [RAGContext.Item] {
        // TEMPORARY, for the experiment only: compare orders without rebuilding.
        let order = ProcessInfo.processInfo.environment["WAX_EXP_ORDER"] ?? "rank"
        if order == "base" { return self }
        var statements: [RAGContext.Item] = []
        var replies: [RAGContext.Item] = []
        var questions: [RAGContext.Item] = []
        var keptReply = false
        for item in self {
            switch item.metadata["wax.role"] {
            case "assistant" where order == "one" && !keptReply:
                keptReply = true
                statements.append(item)
            case "assistant":
                replies.append(item)
            case "user" where item.text.asksOnly:
                questions.append(item)
            default:
                statements.append(item)
            }
        }
        return statements + replies + questions
    }
}

private extension String {
    /// Whether every sentence is a question. "I moved to Utrecht. Any tips?" is not.
    var asksOnly: Bool {
        let sentenceEnds: Set<Character> = [".", "!", "?", "。", "！", "？", "؟", "\n"]
        let questionMarks: Set<Character> = ["?", "？", "؟"]
        var asked = false
        var sentenceHasText = false
        for (character, next) in zip(self, dropFirst().map(Optional.some) + [nil]) {
            let endsSentence = sentenceEnds.contains(character)
                && (next == nil || next!.isWhitespace || !character.isASCII || character.isNewline)
            guard endsSentence else {
                if character.isLetter || character.isNumber { sentenceHasText = true }
                continue
            }
            guard sentenceHasText else { continue }
            guard questionMarks.contains(character) else { return false }
            asked = true
            sentenceHasText = false
        }
        return asked && !sentenceHasText
    }
}
