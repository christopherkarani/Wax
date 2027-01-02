import Foundation
import Wax

// wax-ondevice-find RUN
//
// What Wax 1 finds for each question of OnDevice/: reads messages.jsonl and questions.jsonl in the folder RUN and
// writes found-wax-1.jsonl there, for `memory.py take`. The store stays in RUN/wax-1.

struct Message: Decodable {
    let id: String
    let at: Int64
    let who: String
    let text: String
}

struct Asked: Decodable {
    let id: String
    let text: String
}

struct Found: Encodable {
    struct Hit: Encodable { let id, text: String }
    let id: String
    let found: [Hit]
    let ms: Double
}

func rows<Row: Decodable>(_ type: Row.Type, _ file: URL) throws -> [Row] {
    try String(contentsOf: file, encoding: .utf8).split(separator: "\n").map {
        try JSONDecoder().decode(Row.self, from: Data($0.utf8))
    }
}

/// The order that `.waxMemory` gives what it finds (`statementsFirst()` in Sources/Wax/Adapters, which is not public):
/// all but the first reply of the model go to the end, and behind them what the user only asked.
func statementsFirst(_ items: [RAGContext.Item]) -> [RAGContext.Item] {
    var leading: [RAGContext.Item] = [], replies: [RAGContext.Item] = [], questions: [RAGContext.Item] = []
    var hasReply = false
    for item in items {
        if item.metadata["wax.role"] == "assistant" {
            if hasReply { replies.append(item) } else { leading.append(item) }
            hasReply = true
        } else if asksOnly(item.text) {
            questions.append(item)
        } else {
            leading.append(item)
        }
    }
    return leading + replies + questions
}

func asksOnly(_ text: String) -> Bool {
    let sentences = text.split(whereSeparator: \.isNewline).flatMap { line in
        line.split(separator: " ").reduce(into: [""]) { parts, word in
            parts[parts.count - 1] += " " + word
            if let last = word.last, ".!?".contains(last) { parts.append("") }
        }
    }.filter { $0.contains(where: { $0.isLetter || $0.isNumber }) }
    return !sentences.isEmpty && sentences.allSatisfy { $0.hasSuffix("?") }
}

guard CommandLine.arguments.count == 2 else { fatalError("usage: wax-ondevice-find RUN") }
let folder = URL(filePath: CommandLine.arguments[1])
let store = folder.appending(path: "wax-1")
try? FileManager.default.removeItem(at: store)
try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
let memory = try await Memory(at: store.appending(path: "store.wax")) { $0.embedding = .builtIn(.e5) }

let messages = try rows(Message.self, folder.appending(path: "messages.jsonl"))
let begun = ContinuousClock.now
for start in stride(from: 0, to: messages.count, by: 20_000) {
    _ = try await memory.remember(importing: messages[start..<min(start + 20_000, messages.count)].map { message in
        let day = Date(timeIntervalSince1970: Double(message.at) / 1000)
        return (text: message.text, metadata: [
            "wax.channel": "foundation_models", "wax.role": message.who, "bench.id": message.id,
            Memory.RelativeDates.observedAtKey: Memory.RelativeDates.observedAt(day, timeZone: .gmt),
        ])
    })
}
print("saved \(messages.count) messages in \(ContinuousClock.now - begun)")

FileManager.default.createFile(atPath: folder.appending(path: "found-wax-1.jsonl").path, contents: nil)
let out = try FileHandle(forWritingTo: folder.appending(path: "found-wax-1.jsonl"))
let asked = try rows(Asked.self, folder.appending(path: "questions.jsonl"))
for question in asked.prefix(3) { _ = try await memory.recall(question.text, limit: 20) }
for question in asked {
    let start = ContinuousClock.now
    let items = try await memory.recall(question.text, options: .init(limit: 20, maxContextTokens: 8_000)).items
    let ms = (ContinuousClock.now - start) / .milliseconds(1)
    let hits = statementsFirst(items).compactMap { item in
        item.metadata["bench.id"].map { Found.Hit(id: $0, text: item.text) }
    }
    if hits.count != items.count { print("\(question.id): \(items.count - hits.count) items without an id") }
    try out.write(contentsOf: JSONEncoder().encode(Found(id: question.id, found: hits, ms: ms)) + Data("\n".utf8))
}
try await memory.close()
