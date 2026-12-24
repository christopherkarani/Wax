#if canImport(FoundationModels) && compiler(>=6.4)
import Foundation
import FoundationModels
import Synchronization
import Testing
import Wax

@Suite
struct WaxMemoryProfileModifierTests {
    @available(macOS 27.0, iOS 27.0, visionOS 27.0, *)
    private func withMemory(_ body: (Memory) async throws -> Void) async throws {
        try await TempFiles.withTempFile { url in
            let memory = try await Memory(at: url) { $0.enableVectorSearch = false }
            try await body(memory)
            try? await memory.close()
        }
    }

    private func savedTexts(_ memory: Memory, matching query: String) async throws -> [String] {
        var options = Memory.RecallOptions(topK: 20)
        options.mode = .textOnly
        return try await memory.recall(query, options: options).items.map(\.text)
    }

    @available(macOS 27.0, iOS 27.0, visionOS 27.0, *)
    @Test
    func modelSeesRecalledMemoryAndTranscriptStaysClean() async throws {
        try await withMemory { memory in
            try await memory.remember("The user's favorite editor is Helix.")
            let model = ScriptedModel(.text("Helix."))
            let session = LanguageModelSession(
                profile: LanguageModelSession.Profile { Instructions("Be brief.") }
                    .model(model)
                    .waxMemory(memory)
            )

            let answer = try await session.respond(to: "What is my favorite editor?")

            #expect(answer.content == "Helix.")
            let request = try #require(model.requests.first)
            let prompt = try #require(request.promptTexts.last)
            #expect(prompt.contains("<wax_memory>"))
            #expect(prompt.contains("favorite editor is Helix"))
            #expect(prompt.hasSuffix("What is my favorite editor?"))
            #expect(session.transcript.promptTexts == ["What is my favorite editor?"])
        }
    }

    @available(macOS 27.0, iOS 27.0, visionOS 27.0, *)
    @Test
    func savedTurnIsRecalledByALaterSessionOnAnotherModel() async throws {
        try await withMemory { memory in
            let first = LanguageModelSession(
                profile: LanguageModelSession.Profile {}
                    .model(ScriptedModel(.text("Sailing is a great weekend hobby.")))
                    .waxMemory(memory)
            )
            _ = try await first.respond(to: "My weekend hobby is sailing.")

            let laterModel = ScriptedModel(.text("Sailing."))
            let later = LanguageModelSession(
                profile: LanguageModelSession.Profile {}.model(laterModel).waxMemory(memory)
            )
            _ = try await later.respond(to: "What is my weekend hobby?")

            let prompt = try #require(laterModel.requests.first?.promptTexts.last)
            #expect(prompt.contains("The user said: My weekend hobby is sailing."))
            #expect(prompt.contains("The assistant said: Sailing is a great weekend hobby."))
        }
    }

    @available(macOS 27.0, iOS 27.0, visionOS 27.0, *)
    @Test
    func onlyTheCurrentPromptCarriesMemory() async throws {
        try await withMemory { memory in
            try await memory.remember("The user's favorite editor is Helix.")
            let model = ScriptedModel(.text("ok"))
            let session = LanguageModelSession(
                profile: LanguageModelSession.Profile {}.model(model).waxMemory(memory)
            )

            _ = try await session.respond(to: "What is my favorite editor?")
            _ = try await session.respond(to: "Which editor did I name as favorite?")

            let prompts = try #require(model.requests.last).promptTexts
            #expect(prompts.count == 2)
            #expect(prompts.first == "What is my favorite editor?")
            #expect(prompts.last?.contains("<wax_memory>") == true)
        }
    }

    @available(macOS 27.0, iOS 27.0, visionOS 27.0, *)
    @Test
    func memoryStaysThroughAToolCallAndTheTurnIsSavedOnce() async throws {
        try await withMemory { memory in
            try await memory.remember("The user's favorite editor is Helix.")
            let model = ScriptedModel(
                .toolCall(name: "waxRemember", arguments: #"{"content":"Uses a split keyboard."}"#),
                .text("Saved your keyboard.")
            )
            let session = LanguageModelSession(
                profile: LanguageModelSession.Profile {
                    Instructions("Be brief.")
                    memory.foundationModelsTools(kit: .compact)
                }
                .model(model)
                .waxMemory(memory)
            )

            _ = try await session.respond(to: "My favorite editor needs a zebra theme.")

            #expect(model.requests.count == 2)
            for request in model.requests {
                #expect(request.promptTexts.last?.contains("favorite editor is Helix") == true)
            }
            let prompts = try await savedTexts(memory, matching: "zebra")
            #expect(prompts == ["My favorite editor needs a zebra theme."])
            #expect(try await savedTexts(memory, matching: "Saved your keyboard").contains("Saved your keyboard."))
            #expect(try await savedTexts(memory, matching: "split keyboard").contains("Uses a split keyboard."))
        }
    }

    @available(macOS 27.0, iOS 27.0, visionOS 27.0, *)
    @Test
    func streamedTurnIsSaved() async throws {
        try await withMemory { memory in
            let session = LanguageModelSession(
                profile: LanguageModelSession.Profile {}
                    .model(ScriptedModel(.text("Giraffes are tall.")))
                    .waxMemory(memory)
            )

            _ = try await session.streamResponse(to: "Tell me about giraffes.").collect()

            let saved = try await savedTexts(memory, matching: "giraffes")
            #expect(Set(saved) == ["Tell me about giraffes.", "Giraffes are tall."])
        }
    }

    @available(macOS 27.0, iOS 27.0, visionOS 27.0, *)
    @Test
    func failedGenerationSavesNothing() async throws {
        try await withMemory { memory in
            let session = LanguageModelSession(
                profile: LanguageModelSession.Profile {}
                    .model(ScriptedModel(.failure, .text("unused")))
                    .waxMemory(memory)
            )

            await #expect(throws: (any Error).self) {
                try await session.respond(to: "Remember the walrus.")
            }

            let saved = try await savedTexts(memory, matching: "walrus")
            #expect(saved.isEmpty)
        }
    }

    @available(macOS 27.0, iOS 27.0, visionOS 27.0, *)
    @Test
    func brokenStoreDoesNotFailTheResponse() async throws {
        try await withMemory { memory in
            try await memory.close()
            let errors = Mutex(0)
            let session = LanguageModelSession(
                profile: LanguageModelSession.Profile {}
                    .model(ScriptedModel(.text("Still here.")))
                    .waxMemory(memory, onError: { _ in errors.withLock { $0 += 1 } })
            )

            let answer = try await session.respond(to: "Are you there?")

            #expect(answer.content == "Still here.")
            // Both saves fail; searching a closed store returns nothing instead of throwing.
            #expect(errors.withLock { $0 } == 2)
        }
    }

    @available(macOS 27.0, iOS 27.0, visionOS 27.0, *)
    @Test
    func configurationTurnsOffRecallAndSaving() async throws {
        try await withMemory { memory in
            try await memory.remember("The user's favorite editor is Helix.")
            let model = ScriptedModel(.text("Platypus."))
            let configuration = FoundationModelsMemorySessionConfig(
                persistencePolicy: .none,
                contextStrategy: .tools
            )
            let session = LanguageModelSession(
                profile: LanguageModelSession.Profile {}
                    .model(model)
                    .waxMemory(memory, configuration: configuration)
            )

            _ = try await session.respond(to: "What is my favorite editor?")

            #expect(model.requests.first?.promptTexts == ["What is my favorite editor?"])
            #expect(try await savedTexts(memory, matching: "Platypus").isEmpty)
        }
    }

    @available(macOS 27.0, iOS 27.0, visionOS 27.0, *)
    @Test
    func twoStoresBothReachTheModel() async throws {
        try await withMemory { personal in
            try await withMemory { project in
                try await personal.save("Deploy preference: the user deploys on Mondays.")
                try await project.save("Deploy target for this project is Fly.")
                let model = ScriptedModel(.text("ok"))
                let session = LanguageModelSession(
                    profile: LanguageModelSession.Profile {}
                        .model(model)
                        .waxMemory(personal)
                        .waxMemory(project)
                )

                _ = try await session.respond(to: "How should I deploy?")

                let prompt = try #require(model.requests.first?.promptTexts.last)
                #expect(prompt.contains("deploys on Mondays"))
                #expect(prompt.contains("project is Fly"))
            }
        }
    }

    @available(macOS 27.0, iOS 27.0, visionOS 27.0, *)
    @Test
    func wrapperSessionRunsOnAnyModelAndKeepsItAfterReset() async throws {
        try await withMemory { memory in
            try await memory.remember("The user's favorite editor is Helix.")
            let model = ScriptedModel(.text("Helix."))
            let session = memory.foundationModelsSession(model: model, instructions: "Be brief.")

            let detailed = try await session.respondDetailed(to: "What is my favorite editor?")
            #expect(detailed.content == "Helix.")
            #expect(detailed.includedItemCount >= 1)
            #expect(detailed.didPersistUser && detailed.didPersistAssistant)

            let fresh = await session.resetConversationPreservingMemory()
            #expect(try await fresh.respond(to: "And my favorite editor again?") == "Helix.")
            #expect(model.requests.count == 2)
            #expect(model.requests.last?.promptTexts.count == 1)
        }
    }
}

// MARK: - Test model

/// A `LanguageModel` that plays back scripted steps and records the transcripts it was sent.
/// The script restarts with every prompt.
@available(macOS 27.0, iOS 27.0, visionOS 27.0, *)
private struct ScriptedModel: LanguageModel {
    enum Step: Hashable {
        case text(String)
        case toolCall(name: String, arguments: String)
        case failure
    }

    struct ScriptedFailure: Error {}

    final class Log: Sendable, Hashable {
        let requests = Mutex<[Transcript]>([])
        static func == (lhs: Log, rhs: Log) -> Bool { lhs === rhs }
        func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
    }

    struct Executor: LanguageModelExecutor {
        typealias Model = ScriptedModel
        struct Configuration: Hashable, Sendable {
            var steps: [Step]
            var log: Log
        }

        let configuration: Configuration

        init(configuration: Configuration) throws {
            self.configuration = configuration
        }

        func respond(
            to request: LanguageModelExecutorGenerationRequest,
            model: ScriptedModel,
            streamingInto channel: LanguageModelExecutorGenerationChannel
        ) async throws {
            configuration.log.requests.withLock { $0.append(request.transcript) }
            var stepsTaken = 0
            for entry in request.transcript {
                switch entry {
                case .prompt: stepsTaken = 0
                case .toolCalls, .response: stepsTaken += 1
                default: break
                }
            }
            switch configuration.steps[min(stepsTaken, configuration.steps.count - 1)] {
            case .text(let text):
                await channel.send(
                    .response(entryID: UUID().uuidString, action: .appendText(text, tokenCount: 1))
                )
            case .toolCall(let name, let arguments):
                await channel.send(
                    .toolCalls(
                        entryID: UUID().uuidString,
                        action: .toolCall(
                            id: UUID().uuidString,
                            name: name,
                            action: .appendArguments(arguments, tokenCount: 1)
                        )
                    )
                )
            case .failure:
                throw ScriptedFailure()
            }
        }
    }

    let steps: [Step]
    let log = Log()

    init(_ steps: Step...) {
        self.steps = steps
    }

    var requests: [Transcript] { log.requests.withLock { $0 } }
    var capabilities: LanguageModelCapabilities { LanguageModelCapabilities([.toolCalling]) }
    var executorConfiguration: Executor.Configuration { .init(steps: steps, log: log) }
}

@available(macOS 27.0, iOS 27.0, visionOS 27.0, *)
private extension Transcript {
    /// The text of each prompt entry, in order.
    var promptTexts: [String] {
        compactMap { entry in
            guard case .prompt(let prompt) = entry else { return nil }
            return prompt.segments.compactMap { segment in
                guard case .text(let text) = segment else { return nil }
                return text.content
            }.joined()
        }
    }
}
#endif
