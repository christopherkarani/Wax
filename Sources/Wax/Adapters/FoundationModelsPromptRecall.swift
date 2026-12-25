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
    /// search order within each group: every model reply but the best match, then questions
    /// the user asked. Text that isn't a chat turn stays where it ranks.
    ///
    /// One reply keeps its place because it may be what the user asks about ("Which book did
    /// you suggest?"). More of them bring back the model's old refusals and mistakes.
    func statementsFirst() -> [RAGContext.Item] {
        var leading: [RAGContext.Item] = []
        var replies: [RAGContext.Item] = []
        var questions: [RAGContext.Item] = []
        var hasReply = false
        for item in self {
            switch item.metadata["wax.role"] {
            case "assistant" where hasReply:
                replies.append(item)
            case "assistant":
                hasReply = true
                leading.append(item)
            case "user" where item.text.asksOnly:
                questions.append(item)
            default:
                leading.append(item)
            }
        }
        return leading + replies + questions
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
