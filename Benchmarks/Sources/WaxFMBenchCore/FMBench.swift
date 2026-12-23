#if canImport(FoundationModels) && compiler(>=6.4)
import Foundation
import FoundationModels
import Synchronization
import Wax

/// How a question reaches the model.
enum Condition: String {
    /// No memory: what the model says on its own.
    case none
    /// `.waxMemory` over both sides of every earlier turn, the default.
    case full
    /// `.waxMemory` over the user's side only (`persistencePolicy: .userOnly`).
    case userOnly = "user-only"
    /// `.waxMemory` over a store that holds only the facts that answer the question: the ceiling.
    case gold
    /// No recall before the prompt; the model gets `WaxRecallTool` and decides when to use it.
    case tool
}

struct AnswerRow: Encodable {
    let id: String
    let category: String
    let condition: String
    let model: String
    let noise: Int
    let sampling: String
    /// Limits on the memory block.
    let characters: Int
    let items: Int
    let pass: Int
    let question: String
    var answer = ""
    var error: String?
    /// The memory block or tool output the model saw.
    var shown = ""
    /// Tokens `shown` takes from the on-device model's context window.
    var shownTokens = 0
    /// Facts that answer the question, and the ones whose evidence the model saw.
    let gold: [String]
    var goldShown: [String] = []
    /// 1-based position of each gold fact in a top-10 `Memory.search`; 0 when absent.
    var goldRanks: [Int] = []
    var searchMs = 0.0
    var totalMs = 0.0

    enum CodingKeys: String, CodingKey {
        case id, category, condition, model, noise, sampling, pass, question, answer, error, shown, gold
        case goldShown = "gold_shown"
        case goldRanks = "gold_ranks"
        case shownTokens = "shown_tokens"
        case characters, items
        case searchMs = "search_ms"
        case totalMs = "total_ms"
    }
}

/// One line of the `prompts` command's input.
struct StoredPrompt: Decodable {
    let id: String
    let system: String
    let prompt: String
}

/// One line of the `prompts` command's output.
struct ReplyRow: Encodable {
    let id: String
    let model: String
    var reply = ""
    var error: String?
    var ms = 0.0
}

@available(macOS 27.0, iOS 27.0, *)
struct FMBench {
    static let instructions = "You are a helpful personal assistant. Answer in one or two short sentences."

    let command: String
    private let options: [String: String]
    private let data: Dataset

    init(arguments: [String]) throws {
        guard let command = arguments.first, arguments.count % 2 == 1 else {
            throw BenchError("usage: wax-fm-bench teach|answer|chat|concurrent|prompts --option value ...")
        }
        self.command = command
        var options: [String: String] = [:]
        for index in stride(from: 1, to: arguments.count, by: 2) {
            guard arguments[index].hasPrefix("--") else { throw BenchError("not an option: \(arguments[index])") }
            options[String(arguments[index].dropFirst(2))] = arguments[index + 1]
        }
        let known = [
            "data", "out", "taught", "condition", "model", "noise", "sampling", "passes",
            "persist", "items", "characters", "session", "turns", "sessions", "prompts",
        ]
        if let unknown = options.keys.first(where: { !known.contains($0) }) {
            throw BenchError("unknown option --\(unknown)")
        }
        self.options = options
        data = try JSONDecoder().decode(
            Dataset.self,
            from: Data(contentsOf: URL(fileURLWithPath: try Self.required("data", in: options)))
        )
    }

    func run() async throws {
        switch command {
        case "teach": try await teach()
        case "answer": try await answer()
        case "chat": try await chat()
        case "concurrent": try await concurrent()
        case "prompts": try await replay()
        default: throw BenchError("unknown command \(command)")
        }
    }

    // MARK: - Commands

    /// Tells the model every fact, each in a new session on one store.
    private func teach() async throws {
        let model = try languageModel()
        let output = try LineWriter(path: Self.required("out", in: options))
        try await withStore { memory in
            for fact in data.facts {
                let reply = try await makeSession(model: model, memory: memory, configuration: .default)
                    .respond(to: fact.text).content
                try output.write(Turn(id: fact.id, user: fact.text, assistant: reply))
            }
        }
    }

    private func answer() async throws {
        let model = try languageModel()
        guard let condition = Condition(rawValue: options["condition"] ?? "full") else {
            throw BenchError("unknown condition")
        }
        let taught = try taughtTurns()
        let noise = try integer("noise", default: 0)
        let output = try LineWriter(path: Self.required("out", in: options))
        let passes = try integer("passes", default: 1)

        if condition == .gold {
            for pass in 1...passes {
                for question in data.questions {
                    try await withStore { memory in
                        try await save(taught.filter { question.gold.contains($0.id) }, userOnly: true, to: memory)
                        try output.write(try await ask(question, pass: pass, condition: condition, noise: 0, model: model, memory: memory))
                    }
                }
            }
            return
        }

        try await withStore { memory in
            if condition != .none {
                try await fill(memory, taught: taught, noise: noise, userOnly: condition == .userOnly)
            }
            for pass in 1...passes {
                for question in data.questions {
                    try output.write(try await ask(question, pass: pass, condition: condition, noise: noise, model: model, memory: memory))
                }
            }
        }
    }

    /// Asks the questions in one long session until the model runs out of context.
    private func chat() async throws {
        let model = try languageModel()
        let kind = options["session"] ?? "modifier"
        let turns = try integer("turns", default: 150)
        try await withStore { memory in
            try await fill(memory, taught: taughtTurns(), noise: integer("noise", default: 0), userOnly: false)
            let plain = makeSession(model: model, memory: nil, configuration: .default)
            let modifier = makeSession(model: model, memory: memory, configuration: .default)
            let wrapper = memory.foundationModelsSession(
                model: model,
                instructions: Self.instructions,
                configuration: .promptOnlyLight
            )
            var completed = 0
            var failure = "none"
            for turn in 0..<turns {
                let prompt = data.questions[turn % data.questions.count].question
                do {
                    switch kind {
                    case "plain": _ = try await plain.respond(to: prompt)
                    case "modifier": _ = try await modifier.respond(to: prompt)
                    case "wrapper": _ = try await wrapper.respond(to: prompt)
                    default: throw BenchError("unknown session \(kind)")
                    }
                    completed += 1
                } catch let error as BenchError {
                    throw error
                } catch {
                    failure = String(describing: error)
                    break
                }
            }
            print("chat session=\(kind) completed_turns=\(completed) stopped_by=\(failure)")
        }
    }

    /// Runs many sessions on one store at once and checks each answer and that each prompt was saved.
    private func concurrent() async throws {
        let model = try languageModel()
        let count = try integer("sessions", default: 8)
        try await withStore { memory in
            try await fill(memory, taught: taughtTurns(), noise: integer("noise", default: 0), userOnly: false)
            let storeErrors = Mutex(0)
            let results = await withTaskGroup(of: (marker: String, answer: String, error: String?).self) { group in
                for index in 0..<count {
                    group.addTask {
                        let marker = "parcel-\(1000 + index)"
                        let chat = makeSession(model: model, memory: memory, configuration: .default, onError: { _ in
                            storeErrors.withLock { $0 += 1 }
                        })
                        do {
                            let answer = try await chat.respond(to: "My package \(marker) arrives soon. What is my dog called?").content
                            return (marker, answer, nil)
                        } catch {
                            return (marker, "", String(describing: error))
                        }
                    }
                }
                return await group.reduce(into: []) { $0.append($1) }
            }
            var missing = 0
            for result in results where result.error == nil {
                let hits = try await memory.search(result.marker, options: .init(topK: 20, mode: .textOnly))
                if !hits.items.contains(where: { $0.text.contains(result.marker) }) { missing += 1 }
            }
            let errors = results.compactMap(\.error)
            let wrong = results.count { $0.error == nil && !$0.answer.contains("Biscuit") }
            print("concurrent sessions=\(count) failed_responses=\(errors.count) store_errors=\(storeErrors.withLock { $0 }) missing_turns=\(missing) wrong_answers=\(wrong)")
            for error in Set(errors) { print("  error: \(error)") }
        }
    }

    /// Runs prompts from a file on the on-device model, one new session each, without Wax.
    private func replay() async throws {
        _ = try languageModel()
        let model = SystemLanguageModel(guardrails: .permissiveContentTransformations)
        let prompts = try decodeLines(StoredPrompt.self, of: "prompts")
        let output = try LineWriter(path: Self.required("out", in: options))
        for prompt in prompts {
            var row = ReplyRow(id: prompt.id, model: SystemLanguageModel.default.variant.displayName)
            let started = ContinuousClock.now
            do {
                row.reply = try await LanguageModelSession(model: model, instructions: prompt.system)
                    .respond(to: prompt.prompt, options: GenerationOptions(sampling: .greedy)).content
            } catch {
                row.error = String(describing: error)
            }
            row.ms = started.milliseconds
            try output.write(row)
        }
    }

    // MARK: - One question

    private func ask(
        _ question: Dataset.Question,
        pass: Int,
        condition: Condition,
        noise: Int,
        model: any LanguageModel,
        memory: Memory
    ) async throws -> AnswerRow {
        let characters = try integer("characters", default: 1_200)
        let items = try integer("items", default: 4)
        var row = AnswerRow(
            id: question.id,
            category: question.category,
            condition: condition.rawValue,
            model: options["model"] ?? SystemLanguageModel.default.variant.displayName,
            noise: noise,
            sampling: options["sampling"] ?? "greedy",
            characters: characters,
            items: items,
            pass: pass,
            question: question.question,
            gold: question.gold
        )
        let gold = data.facts.filter { question.gold.contains($0.id) }

        if condition != .none {
            let started = ContinuousClock.now
            let hits = (try? await memory.search(question.question, options: .init(topK: 10)))?.items ?? []
            row.searchMs = started.milliseconds
            row.goldRanks = gold.map { fact in
                (hits.firstIndex { $0.text.contains(fact.evidence) } ?? -1) + 1
            }
        }

        var configuration = FoundationModelsMemorySessionConfig.default
        if options["persist"] != "yes" { configuration.persistencePolicy = .none }
        else if condition == .userOnly { configuration.persistencePolicy = .userOnly }
        configuration.memoryCharacterBudget = characters
        configuration.promptBuilder.maxItems = items
        do {
            let seen = Mutex<[String]>([])
            let record: @Sendable (String) -> Void = { text in seen.withLock { $0.append(text) } }
            let chat = makeSession(
                model: model,
                memory: condition == .none || condition == .tool ? nil : memory,
                tools: condition == .tool ? [WaxRecallTool(memory: memory)] : [],
                configuration: configuration,
                onRequest: record
            )
            let started = ContinuousClock.now
            defer {
                row.totalMs = started.milliseconds
                row.shown = Set(seen.withLock { $0 }).sorted().joined(separator: "\n")
                row.goldShown = gold.filter { row.shown.contains($0.evidence) }.map(\.id)
            }
            row.answer = try await chat.respond(to: question.question).content
        } catch {
            row.error = String(describing: error)
        }
        if !row.shown.isEmpty {
            row.shownTokens = (try? await SystemLanguageModel.default.tokenCount(for: Prompt(row.shown))) ?? 0
        }
        return row
    }

    /// `onRequest` gets the recalled memory and tool output in each request the model sees.
    private func makeSession(
        model: any LanguageModel,
        memory: Memory?,
        tools: [any Tool] = [],
        configuration: FoundationModelsMemorySessionConfig,
        onRequest: @escaping @Sendable (String) -> Void = { _ in },
        onError: @escaping @Sendable (any Error) -> Void = { print("store error: \($0)") }
    ) -> LanguageModelSession {
        let profile = LanguageModelSession.Profile {
            Instructions(Self.instructions)
            tools
        }
        .model(model)
        .samplingMode(options["sampling"] == "default" ? nil : .greedy)
        .historyTransform { history in
            onRequest(history.recalledText)
            return history
        }
        guard let memory else { return LanguageModelSession(profile: profile) }
        return LanguageModelSession(
            profile: profile.waxMemory(memory, configuration: configuration, onError: onError)
        )
    }

    // MARK: - Store

    private func withStore(_ body: (Memory) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "wax-fm-bench-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // `.builtIn` waits for the embedder `.automatic` would load in the background.
        let memory = try await Memory(at: folder.appending(path: "store.wax")) { $0.embedding = .builtIn(.e5) }
        do {
            try await body(memory)
        } catch {
            try? await memory.close()
            throw error
        }
        try await memory.close()
    }

    /// Earlier turns in the middle of the noise.
    private func fill(_ memory: Memory, taught: [Turn], noise: Int, userOnly: Bool) async throws {
        var generator = NoiseGenerator(seed: 27)
        let noiseTurns = generator.turns(noise)
        try await save(Array(noiseTurns.prefix(noise / 2)), userOnly: userOnly, to: memory)
        try await save(taught, userOnly: userOnly, to: memory)
        try await save(Array(noiseTurns.dropFirst(noise / 2)), userOnly: userOnly, to: memory)
    }

    /// Saves turns with the metadata `.waxMemory` gives them.
    private func save(_ turns: [Turn], userOnly: Bool, to memory: Memory) async throws {
        let configuration = FoundationModelsMemorySessionConfig.default
        let documents = turns.flatMap { turn in
            [(text: turn.user, metadata: configuration.userMetadata)]
                + (userOnly ? [] : [(text: turn.assistant, metadata: configuration.assistantMetadata)])
        }
        guard !documents.isEmpty else { return }
        _ = try await memory.save(contentsOf: documents)
    }

    // MARK: - Options

    private func languageModel() throws -> any LanguageModel {
        switch options["model"] ?? "system" {
        case "system":
            guard case .available = SystemLanguageModel.default.availability else {
                throw BenchError("the on-device model is unavailable: \(SystemLanguageModel.default.availability)")
            }
            print("\(SystemLanguageModel.default.variant.displayName), context window \(SystemLanguageModel.default.contextSize) tokens")
            return SystemLanguageModel.default
        case "stub":
            return StubModel()
        case let name:
            throw BenchError("unknown model \(name)")
        }
    }

    private func taughtTurns() throws -> [Turn] {
        try decodeLines(Turn.self, of: "taught")
    }

    private func decodeLines<Line: Decodable>(_ type: Line.Type, of option: String) throws -> [Line] {
        let text = try String(contentsOfFile: Self.required(option, in: options), encoding: .utf8)
        return try text.split(separator: "\n").map { try JSONDecoder().decode(type, from: Data($0.utf8)) }
    }

    private func integer(_ name: String, default value: Int) throws -> Int {
        guard let text = options[name] else { return value }
        guard let number = Int(text), number >= 0 else { throw BenchError("--\(name) needs a number") }
        return number
    }

    private static func required(_ name: String, in options: [String: String]) throws -> String {
        guard let value = options[name] else { throw BenchError("--\(name) is required") }
        return value
    }
}

/// Writes one JSON object per line as results arrive, so an interrupted run keeps its rows.
struct LineWriter {
    private let handle: FileHandle

    init(path: String) throws {
        FileManager.default.createFile(atPath: path, contents: nil)
        handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
    }

    func write(_ value: some Encodable) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try handle.write(contentsOf: encoder.encode(value) + Data("\n".utf8))
    }
}

extension ContinuousClock.Instant {
    var milliseconds: Double {
        let elapsed = duration(to: .now).components
        return Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15
    }
}

@available(macOS 27.0, iOS 27.0, *)
extension [Transcript.Entry] {
    /// The last prompt's memory block and any tool output.
    var recalledText: String {
        var texts: [String] = []
        for entry in self {
            switch entry {
            case .prompt(let prompt):
                texts = prompt.segments.compactMap(\.text).filter { $0.hasPrefix("<wax_memory>") }
            case .toolOutput(let output):
                texts += output.segments.compactMap(\.text)
            default:
                break
            }
        }
        return texts.joined(separator: "\n")
    }
}

@available(macOS 27.0, iOS 27.0, *)
extension Transcript.Segment {
    var text: String? {
        guard case .text(let segment) = self else { return nil }
        return segment.content
    }
}

/// Answers "ok" at once, to measure what Wax puts in front of a model without running one.
@available(macOS 27.0, iOS 27.0, *)
struct StubModel: LanguageModel {
    struct Executor: LanguageModelExecutor {
        typealias Model = StubModel
        struct Configuration: Hashable, Sendable {}

        init(configuration: Configuration) throws {}

        func respond(
            to request: LanguageModelExecutorGenerationRequest,
            model: StubModel,
            streamingInto channel: LanguageModelExecutorGenerationChannel
        ) async throws {
            await channel.send(.response(entryID: UUID().uuidString, action: .appendText("ok", tokenCount: 1)))
        }
    }

    var capabilities: LanguageModelCapabilities { LanguageModelCapabilities([]) }
    var executorConfiguration: Executor.Configuration { .init() }
}
#endif
