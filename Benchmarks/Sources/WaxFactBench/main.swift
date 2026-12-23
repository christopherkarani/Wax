import Foundation

// wax-fact-bench --input windows.jsonl --output facts.raw.jsonl [--limit N] [--reply guided|text|auto|plain]
//
// Asks Apple's on-device model for the facts in each window that scripts/locomo_facts.py
// wrote, one JSON line per window. Windows already in the output without an error are
// skipped, so an interrupted run continues where it stopped.
//
// The permissive guardrails only cover plain string replies, so guided generation still refuses
// some harmless chats. `--reply text` asks for lines instead; `auto` (default) tries guided
// generation and falls back to lines when that fails. `plain` sends each prompt as it is, for
// other questions than writing facts, such as `locomo_facts.py verify`.

#if canImport(FoundationModels) && compiler(>=6.4)
import FoundationModels

@available(macOS 27.0, *)
@Generable
struct WrittenFact {
    @Guide(description: "Number of the new message that states the fact")
    var message: Int
    @Guide(description: "The exact words copied from that message")
    var quote: String
    @Guide(description: "One short sentence that starts with the person's name")
    var fact: String
}

@available(macOS 27.0, *)
@Generable
struct WrittenFacts {
    @Guide(description: "Facts stated in the new messages; empty when there are none", .maximumCount(20))
    var facts: [WrittenFact]
}

struct Window: Decodable {
    let id: String
    let system: String
    let prompt: String
}

struct Row: Codable {
    struct Fact: Codable {
        let message: Int
        let quote: String
        let fact: String
    }

    let id: String
    let model: String
    var facts: [Fact]?
    /// The raw reply when it was asked for as lines.
    var response: String?
    var error: String?
    var ms = 0.0
}

struct LinesWanted: Error {}

/// Read by `parse_facts` in scripts/locomo_facts.py.
let linesFormat = """


    Write one line per fact and nothing else, in this form:
    message number | exact words from that message | fact
    For example, if message 3 is "Ana: I adopted a cat yesterday!", write:
    3 | I adopted a cat yesterday! | Ana adopted a cat yesterday.
    Every line needs all three parts. Write NONE if there are no facts.
    """

func option(_ name: String) -> String? {
    let arguments = CommandLine.arguments
    guard let index = arguments.firstIndex(of: "--" + name), index + 1 < arguments.count else { return nil }
    return arguments[index + 1]
}

func lines<T: Decodable>(_ type: T.Type, at path: String) throws -> [T] {
    try String(contentsOfFile: path, encoding: .utf8)
        .split(separator: "\n")
        .map { try JSONDecoder().decode(type, from: Data($0.utf8)) }
}

@available(macOS 27.0, *)
func run() async throws {
    guard let input = option("input"), let output = option("output") else {
        print("usage: wax-fact-bench --input windows.jsonl --output facts.raw.jsonl [--limit N] [--reply guided|text|auto|plain]")
        exit(2)
    }
    let reply = option("reply") ?? "auto"
    guard ["guided", "text", "auto", "plain"].contains(reply) else {
        print("--reply must be guided, text, auto or plain")
        exit(2)
    }
    let model = SystemLanguageModel(guardrails: .permissiveContentTransformations)
    guard case .available = model.availability else {
        print("the on-device model is unavailable: \(model.availability)")
        exit(1)
    }
    let name = model.variant.displayName
    print("\(name), context window \(model.contextSize) tokens")

    let done = Set(((try? lines(Row.self, at: output)) ?? []).filter { $0.error == nil }.map(\.id))
    var windows = try lines(Window.self, at: input).filter { !done.contains($0.id) }
    if let limit = option("limit").flatMap(Int.init) { windows = Array(windows.prefix(limit)) }
    if !FileManager.default.fileExists(atPath: output) {
        FileManager.default.createFile(atPath: output, contents: nil)
    }
    let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: output))
    try handle.seekToEnd()

    for (index, window) in windows.enumerated() {
        var row = Row(id: window.id, model: name)
        let started = Date()
        do {
            do {
                guard reply != "text", reply != "plain" else { throw LinesWanted() }
                let session = LanguageModelSession(model: model, instructions: window.system)
                let facts = try await session.respond(
                    to: window.prompt,
                    generating: WrittenFacts.self,
                    options: GenerationOptions(sampling: .greedy)
                ).content.facts
                row.facts = facts.map { .init(message: $0.message, quote: $0.quote, fact: $0.fact) }
            } catch where reply != "guided" {
                let session = LanguageModelSession(model: model, instructions: window.system)
                row.response = try await session.respond(
                    to: reply == "plain" ? window.prompt : window.prompt + linesFormat,
                    options: GenerationOptions(sampling: .greedy)
                ).content
            }
        } catch {
            row.error = String(describing: error)
        }
        row.ms = Date().timeIntervalSince(started) * 1_000
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try handle.write(contentsOf: encoder.encode(row) + Data("\n".utf8))
        if (index + 1) % 50 == 0 || index + 1 == windows.count { print("\(index + 1)/\(windows.count)") }
    }
}

if #available(macOS 27.0, *) {
    try await run()
} else {
    print("wax-fact-bench needs macOS 27")
    exit(1)
}
#else
print("wax-fact-bench needs Xcode 27")
exit(1)
#endif
