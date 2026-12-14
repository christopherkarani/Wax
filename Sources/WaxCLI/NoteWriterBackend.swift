import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(FoundationModels)
import FoundationModels
#endif

/// What one model call returned, with whatever accounting the backend reports.
struct NoteWriterCompletion: Sendable {
    var text: String
    var inputTokens: Int?
    var outputTokens: Int?
    /// Only the Claude CLI reports a dollar cost (`total_cost_usd`). On a
    /// subscription login it is the API-equivalent price, not a charge.
    var costUSD: Double?
}

/// A model that turns a session digest into notes. Wax stays host-agnostic:
/// the backend is chosen by the person, independent of which host produced
/// the session.
protocol NoteWriterBackend: Sendable {
    /// `claude`, `apple` or `openai`.
    var kind: String { get }
    var model: String { get }
    /// How much digest text fits the model's context next to the system prompt.
    var maxDigestCharacters: Int { get }
    func complete(system: String, user: String) async throws -> NoteWriterCompletion
}

enum NoteWriterBackendError: Error, LocalizedError {
    case unavailable(String)
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .unavailable(let message), .failed(let message): return message
        }
    }
}

// MARK: - Claude (the person's Claude Code login or API key)

/// Runs `claude -p` with no tools, no MCP servers and hooks disabled, from an
/// empty directory, so the call cannot recurse into Wax capture or load a
/// project's CLAUDE.md. Uses whatever login Claude Code already has, so a
/// subscription pays for it instead of an API key.
struct ClaudeCLINoteWriterBackend: NoteWriterBackend {
    var kind: String { "claude" }
    var model: String
    var executable: String = "claude"
    var timeoutSeconds: TimeInterval = 180
    var maxDigestCharacters: Int { 48_000 }

    func arguments(system: String) -> [String] {
        [
            "-p",
            "--model", model,
            "--output-format", "json",
            "--system-prompt", system,
            "--tools", "",
            "--strict-mcp-config",
            "--settings", #"{"disableAllHooks":true}"#,
            "--disable-slash-commands",
            "--no-session-persistence",
            "--max-turns", "1",
        ]
    }

    func complete(system: String, user: String) async throws -> NoteWriterCompletion {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-note-writer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        var environment = ProcessInfo.processInfo.environment
        // Marks the child so a future capture hook can skip it (disableAllHooks already does today).
        environment["WAX_NOTE_WRITER_CHILD"] = "1"
        let output = try ProcessRunner.runCaptured(
            command: executable,
            arguments: arguments(system: system),
            environment: environment,
            input: user,
            timeoutSeconds: timeoutSeconds,
            currentDirectory: scratch
        )
        return try Self.parse(stdout: output.stdout, stderr: output.stderr, status: output.status)
    }

    static func parse(stdout: String, stderr: String, status: Int32) throws -> NoteWriterCompletion {
        guard let data = stdout.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else {
            let detail = (stderr.isEmpty ? stdout : stderr).prefix(400)
            throw NoteWriterBackendError.failed("claude -p exited \(status): \(detail)")
        }
        if object["is_error"] as? Bool == true {
            throw NoteWriterBackendError.failed("claude -p error: \(object["result"] as? String ?? "unknown")")
        }
        let usage = object["usage"] as? [String: Any] ?? [:]
        func int(_ key: String) -> Int? { (usage[key] as? NSNumber)?.intValue }
        let input = [int("input_tokens"), int("cache_read_input_tokens"), int("cache_creation_input_tokens")]
            .compactMap { $0 }
        return NoteWriterCompletion(
            text: object["result"] as? String ?? "",
            inputTokens: input.isEmpty ? nil : input.reduce(0, +),
            outputTokens: int("output_tokens"),
            costUSD: (object["total_cost_usd"] as? NSNumber)?.doubleValue
        )
    }
}

// MARK: - OpenAI-compatible endpoint (Ollama, LM Studio, OpenRouter, OpenAI…)

struct OpenAICompatibleNoteWriterBackend: NoteWriterBackend {
    var kind: String { "openai" }
    var model: String
    /// Base URL ending before `/chat/completions`, e.g. `http://localhost:11434/v1`.
    var endpoint: URL
    var apiKey: String?
    var timeoutSeconds: TimeInterval = 180
    var maxDigestCharacters: Int = 24_000

    func request(system: String, user: String) throws -> URLRequest {
        var request = URLRequest(url: endpoint.appendingPathComponent("chat/completions"))
        request.httpMethod = "POST"
        request.timeoutInterval = timeoutSeconds
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let apiKey, !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        let body: [String: Any] = [
            "model": model,
            "temperature": 0,
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": user],
            ],
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    func complete(system: String, user: String) async throws -> NoteWriterCompletion {
        let request = try request(system: system, user: user)
        let (data, status): (Data, Int) = try await withCheckedThrowingContinuation { continuation in
            URLSession.shared.dataTask(with: request) { data, response, error in
                if let error {
                    continuation.resume(throwing: NoteWriterBackendError.failed(error.localizedDescription))
                    return
                }
                continuation.resume(returning: (data ?? Data(), (response as? HTTPURLResponse)?.statusCode ?? 0))
            }.resume()
        }
        return try Self.parse(data: data, status: status)
    }

    static func parse(data: Data, status: Int) throws -> NoteWriterCompletion {
        guard (200..<300).contains(status),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let choices = object["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any]
        else {
            let detail = String(decoding: data.prefix(400), as: UTF8.self)
            throw NoteWriterBackendError.failed("endpoint returned \(status): \(detail)")
        }
        let usage = object["usage"] as? [String: Any] ?? [:]
        return NoteWriterCompletion(
            text: message["content"] as? String ?? "",
            inputTokens: (usage["prompt_tokens"] as? NSNumber)?.intValue,
            outputTokens: (usage["completion_tokens"] as? NSNumber)?.intValue,
            costUSD: nil
        )
    }
}

// MARK: - Apple on-device Foundation Models (free, private, macOS 26+)

/// The on-device model has a 4,096-token context, so the digest is cut hard.
struct AppleFoundationModelsNoteWriterBackend: NoteWriterBackend {
    var kind: String { "apple" }
    var model: String { "apple-on-device" }
    var maxDigestCharacters: Int { 7_000 }

    func complete(system: String, user: String) async throws -> NoteWriterCompletion {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let model = SystemLanguageModel.default
            guard case .available = model.availability else {
                throw NoteWriterBackendError.unavailable(
                    "Apple Foundation Models unavailable: \(String(describing: model.availability))"
                )
            }
            let session = LanguageModelSession(model: model, instructions: system)
            let response = try await session.respond(
                to: user,
                options: GenerationOptions(temperature: 0)
            )
            return NoteWriterCompletion(text: response.content, inputTokens: nil, outputTokens: nil, costUSD: nil)
        }
        #endif
        throw NoteWriterBackendError.unavailable("Apple Foundation Models need macOS 26 with Apple Intelligence")
    }
}

enum NoteWriterBackends {
    static func make(
        kind: String,
        model: String?,
        endpoint: String?,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> any NoteWriterBackend {
        switch kind.lowercased() {
        case "claude":
            return ClaudeCLINoteWriterBackend(model: model ?? "haiku")
        case "apple":
            return AppleFoundationModelsNoteWriterBackend()
        case "openai", "openai-compatible":
            let raw = endpoint ?? environment["WAX_NOTE_WRITER_ENDPOINT"] ?? "http://localhost:11434/v1"
            guard let url = URL(string: raw), url.scheme != nil else {
                throw NoteWriterBackendError.unavailable("invalid endpoint: \(raw)")
            }
            let key = environment["WAX_NOTE_WRITER_API_KEY"] ?? environment["OPENAI_API_KEY"]
            guard let model, !model.isEmpty else {
                throw NoteWriterBackendError.unavailable("--model is required for the openai backend")
            }
            return OpenAICompatibleNoteWriterBackend(model: model, endpoint: url, apiKey: key)
        default:
            throw NoteWriterBackendError.unavailable("unknown backend \(kind) (use claude, apple or openai)")
        }
    }
}
