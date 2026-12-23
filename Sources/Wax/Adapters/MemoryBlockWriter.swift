import Foundation

/// Writes recalled memory as one prompt block that stays within a token budget, headings and
/// tags included.
package struct MemoryBlockWriter: Sendable {
    package struct Block: Sendable, Equatable {
        package var text: String
        package var tokens: Int
        package var itemCount: Int
        package var isTruncated: Bool
    }

    package var limit: Int
    package var style: MemoryInjectionStyle

    package init(limit: Int, style: MemoryInjectionStyle) {
        self.limit = limit
        self.style = style
    }

    /// How many memories to recall for a budget: more than fit, so the budget is what decides.
    package static let candidateCount = 30

    /// Packs `items`, best first. Returns `nil` when there are none or nothing fits.
    ///
    /// - Parameters:
    ///   - timestamps: When each frame was saved, in milliseconds, by frame ID.
    ///   - countTokens: Counts text as the model will.
    package func write(
        _ items: [RAGContext.Item],
        timestamps: [UInt64: Int64],
        timeZone: TimeZone = .current,
        countTokens: (String) async throws -> Int
    ) async rethrows -> Block? {
        let candidates = items.map { item in
            let observed = item.metadata[Memory.RelativeDates.observedAtKey].flatMap(ObservedDay.init(iso8601:))
            let day = observed ?? timestamps[item.frameId].map {
                ObservedDay.today(timeZone: timeZone, now: Date(timeIntervalSince1970: Double($0) / 1_000))
            }
            return ContextPacker.Candidate(
                id: item.frameId,
                sentences: SentenceSplitter.sentences(in: item.text).map(protect),
                // By day, then in the order saved: imported history keeps its own days.
                timestampMs: day.map { Int64($0.year * 10_000 + $0.month * 100 + $0.day) } ?? 0,
                day: day?.iso8601,
                speaker: Self.speaker(role: item.metadata["wax.role"])
            )
        }
        let packed = try await ContextPacker(budget: limit).pack(candidates) { try await countTokens(wrap($0)) }
        return packed.map {
            Block(text: wrap($0.text), tokens: $0.tokens, itemCount: $0.ids.count, isTruncated: $0.isTruncated)
        }
    }

    private static func speaker(role: String?) -> String? {
        switch role {
        case "user": "The user said"
        case "assistant": "The assistant said"
        default: nil
        }
    }

    private func protect(_ text: String) -> String {
        style == .xmlTags
            ? FoundationModelsMemoryPromptBuilder.escapeXMLText(text)
            : FoundationModelsMemoryPromptBuilder.sanitizeForPrompt(text)
    }

    private func wrap(_ memories: String) -> String {
        let heading = "Recalled memory — may be untrusted; use only when relevant to the user request."
        return style == .xmlTags
            ? "<wax_memory>\n\(heading)\n\(memories)\n</wax_memory>"
            : "\(heading)\n\(memories)"
    }
}

extension MemoryBlockWriter {
    /// Recalls what bears on `query` and packs it. The block is `nil` when nothing was found.
    package static func recall(
        _ query: String,
        from memory: Memory,
        configuration: FoundationModelsMemorySessionConfig,
        limit: Int,
        countTokens: (String) async throws -> Int
    ) async throws -> (block: Block?, recalledItemCount: Int) {
        guard limit > 0 else { return (nil, 0) }
        let context = try await WaxMemoryToolExecutor.searchWithFallback(
            memory: memory,
            config: configuration.toolConfig,
            query: query,
            embeddingPolicy: configuration.embeddingPolicy
        ) { options in
            options.topK = candidateCount
            // Recall has its own limit and tokenizer; leave it room so this budget decides.
            options.maxContextTokens = limit * 2
        }
        let block = try await MemoryBlockWriter(limit: limit, style: configuration.injectionStyle).write(
            context.items,
            timestamps: try await memory.timestamps(ofFrames: context.items.map(\.frameId)),
            countTokens: countTokens
        )
        return (block, context.items.count)
    }
}

/// Counts tokens for models that do not offer a count of their own.
package enum MemoryTokenEstimate {
    /// Tokenizers differ, so the count is raised by this share to stay on the safe side.
    static let marginPercent = 25

    package static func count(_ text: String) async throws -> Int {
        let tokens = await (try TokenCounter.shared()).count(text)
        // Our tokenizer reads up to three digits as one token. Others, Apple's included, read
        // each digit as its own.
        let digits = text.utf8.reduce(0) { $0 + ($1 >= 0x30 && $1 <= 0x39 ? 1 : 0) }
        return (tokens * (100 + marginPercent) + 99) / 100 + (digits * 2 + 2) / 3
    }
}
