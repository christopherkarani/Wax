// Dynamic profiles and the `LanguageModel` protocol ship in the OS 27 SDKs (Xcode 27, Swift 6.4).
#if canImport(FoundationModels) && compiler(>=6.4)
import Foundation
import FoundationModels

@available(macOS 27.0, iOS 27.0, visionOS 27.0, *)
@available(tvOS, unavailable)
@available(watchOS, unavailable)
public extension LanguageModelSession.DynamicProfile {
    /// Gives this profile lasting memory, whichever model it runs on.
    ///
    /// Before each prompt, Wax recalls what the store knows about it and shows that to the
    /// model next to the prompt. After each response, Wax saves both sides of the turn.
    ///
    /// ```swift
    /// let memory = try await Memory(at: storeURL)
    /// let session = LanguageModelSession(
    ///     profile: LanguageModelSession.Profile {
    ///         Instructions("You are a helpful assistant.")
    ///     }
    ///     .model(model) // any `LanguageModel`
    ///     .waxMemory(memory)
    /// )
    /// ```
    ///
    /// Recalled memory is added only to the request the model sees. It never enters
    /// `session.transcript`, so it does not pile up over a long chat.
    ///
    /// A failed recall or save does not fail the response: the model answers without memory,
    /// or the turn is not saved, and `onError` gets the error. Cancellation still propagates.
    ///
    /// Recalled memory is part of the request, so with a server model it leaves the device.
    ///
    /// - Parameters:
    ///   - memory: The store to recall from and save to. The caller keeps it open while the
    ///     session is in use, and closes it.
    ///   - configuration: Recall limits, persistence and metadata. A modifier cannot add
    ///     tools, so `includeMemoryTools` and `toolKit` are ignored; list
    ///     ``Memory/foundationModelsTools(kit:config:)`` in the profile instead.
    ///   - onError: Called when a recall or save fails. When `nil`, the failure is logged.
    func waxMemory(
        _ memory: Memory,
        configuration: FoundationModelsMemorySessionConfig = .default,
        onError: (@Sendable (any Error) -> Void)? = nil
    ) -> some LanguageModelSession.DynamicProfile {
        modifier(
            WaxMemoryProfileModifier(
                turns: WaxMemoryTurnRecorder(
                    memory: memory,
                    configuration: configuration,
                    onError: onError
                )
            )
        )
    }
}

/// What one session is holding between a prompt and its response.
@available(macOS 27.0, iOS 27.0, visionOS 27.0, *)
@available(tvOS, unavailable)
@available(watchOS, unavailable)
struct WaxMemoryPendingTurn: Sendable {
    /// Recalled memory for the prompt being answered.
    var memoryBlock: String?
    /// Prompt text that is saved once a response arrives.
    var unsavedPrompt: String?
}

@available(macOS 27.0, iOS 27.0, visionOS 27.0, *)
@available(tvOS, unavailable)
@available(watchOS, unavailable)
extension SessionPropertyValues {
    /// Pending turns by store, so a profile can use several stores. Session-scoped because the
    /// framework rebuilds modifiers before every request and one profile can serve many sessions.
    @SessionPropertyEntry
    var waxPendingTurns: [ObjectIdentifier: WaxMemoryPendingTurn] = [:]
}

@available(macOS 27.0, iOS 27.0, visionOS 27.0, *)
@available(tvOS, unavailable)
@available(watchOS, unavailable)
private struct WaxMemoryProfileModifier: LanguageModelSession.DynamicProfileModifier {
    let turns: WaxMemoryTurnRecorder

    @SessionProperty(\.waxPendingTurns)
    var pendingTurns

    func body(content: Content) -> some LanguageModelSession.DynamicProfile {
        content
            .onPrompt { prompt in
                // Drop the last turn's memory first, so a failed recall cannot show stale memory.
                pendingTurns[turns.storeID] = nil
                pendingTurns[turns.storeID] = try await turns.begin(promptText: prompt.segments.waxText)
            }
            .historyTransform { history in
                guard let block = pendingTurns[turns.storeID]?.memoryBlock else { return history }
                return history.addingWaxMemory(block)
            }
            .onResponse { response in
                let prompt = pendingTurns[turns.storeID]?.unsavedPrompt
                pendingTurns[turns.storeID]?.unsavedPrompt = nil
                await turns.finish(promptText: prompt, response: response.segments)
            }
    }
}

/// Recalls and saves for ``FoundationModels/LanguageModelSession/DynamicProfile/waxMemory(_:configuration:onError:)``.
@available(macOS 27.0, iOS 27.0, visionOS 27.0, *)
@available(tvOS, unavailable)
@available(watchOS, unavailable)
struct WaxMemoryTurnRecorder: Sendable {
    let memory: Memory
    let configuration: FoundationModelsMemorySessionConfig
    let onError: (@Sendable (any Error) -> Void)?

    var storeID: ObjectIdentifier { ObjectIdentifier(memory) }

    func begin(promptText: String) async throws -> WaxMemoryPendingTurn {
        let text = promptText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return WaxMemoryPendingTurn() }

        var turn = WaxMemoryPendingTurn(unsavedPrompt: text)
        guard configuration.shouldAugmentPrompt else { return turn }

        var builder = configuration.promptBuilder
        builder.injectionStyle = configuration.injectionStyle
        builder.maxMemoryCharacters = configuration.memoryCharacterBudget
        do {
            if let budget = configuration.memoryTokenBudget {
                // A profile does not say which model it runs on, so the count is an estimate.
                turn.memoryBlock = try await MemoryBlockWriter.recall(
                    text,
                    from: memory,
                    configuration: configuration,
                    limit: budget.limit(),
                    countTokens: MemoryTokenEstimate.count
                ).block?.text
                return turn
            }
            let context = try await WaxMemoryToolExecutor.searchWithFallback(
                memory: memory,
                config: configuration.toolConfig,
                query: text,
                topK: max(1, builder.maxItems),
                embeddingPolicy: configuration.embeddingPolicy
            )
            turn.memoryBlock = builder.memoryBlock(context: context)
        } catch {
            try Task.checkCancellation()
            report(error, doing: "recall before prompt", fallback: "answer without memory")
        }
        return turn
    }

    /// Saves the turn. `promptText` is `nil` when an earlier response already saved the prompt.
    func finish(promptText: String?, response: [Transcript.Segment]) async {
        if configuration.persistencePolicy.shouldPersistUser, let promptText {
            await save(promptText, metadata: configuration.userMetadata)
        }
        if configuration.persistencePolicy.shouldPersistAssistant {
            let text = response
                .waxText(includingStructured: configuration.structuredPersistence != .disabled)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                await save(text, metadata: configuration.assistantMetadata)
            }
        }
    }

    private func save(_ text: String, metadata: [String: String]) async {
        do {
            try await memory.save(text, metadata: metadata)
        } catch {
            report(error, doing: "save turn", fallback: "turn not saved")
        }
    }

    private func report(_ error: any Error, doing context: StaticString, fallback: StaticString) {
        if let onError {
            onError(error)
        } else {
            WaxDiagnostics.logSwallowed(error, context: context, fallback: fallback)
        }
    }
}

@available(macOS 27.0, iOS 27.0, visionOS 27.0, *)
@available(tvOS, unavailable)
@available(watchOS, unavailable)
extension [Transcript.Entry] {
    /// Puts `block` in front of the prompt being answered, leaving its own segments untouched.
    func addingWaxMemory(_ block: String) -> [Transcript.Entry] {
        var promptIndex: Int?
        for (index, entry) in enumerated() {
            if case .prompt = entry { promptIndex = index }
        }
        guard let promptIndex, case .prompt(var prompt) = self[promptIndex] else { return self }

        prompt.segments.insert(.text(Transcript.TextSegment(content: block + "\n\n")), at: 0)
        var entries = self
        entries[promptIndex] = .prompt(prompt)
        return entries
    }
}

@available(macOS 27.0, iOS 27.0, visionOS 27.0, *)
@available(tvOS, unavailable)
@available(watchOS, unavailable)
extension [Transcript.Segment] {
    /// The text segments, without images, attachments or structured content.
    var waxText: String { waxText(includingStructured: false) }

    func waxText(includingStructured: Bool) -> String {
        compactMap { segment in
            switch segment {
            case .text(let text):
                text.content
            case .structure(let structured) where includingStructured:
                structured.content.jsonString
            default:
                nil
            }
        }
        .joined(separator: "\n")
    }
}
#endif
