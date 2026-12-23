import Foundation
import Wax

/// An app with a Wax memory of its own, driven by one JSON object per line on standard input.
/// It uses only what any app can: `import Wax` and the public API.
@main
struct SampleApp {
    struct Command: Decodable {
        var name: String
        var text: String?
        var key: String?
        var id: String?
    }

    struct Failure: Error, CustomStringConvertible {
        var description: String
    }

    static func main() async throws {
        let arguments = CommandLine.arguments
        guard arguments.count == 3 else {
            throw Failure(description: "usage: sample-app <store> <app name>")
        }
        var config = Memory.Config()
        config.enableVectorSearch = false
        let memory = try await Memory(at: URL(fileURLWithPath: arguments[1]), config: config)
        while let line = readLine() {
            var reply: [String: Any]
            do {
                let command = try JSONDecoder().decode(Command.self, from: Data(line.utf8))
                reply = ["result": try await run(command, memory: memory, appName: arguments[2])]
            } catch {
                reply = ["error": String(describing: error)]
            }
            var data = try JSONSerialization.data(withJSONObject: reply, options: [.sortedKeys, .withoutEscapingSlashes])
            data.append(UInt8(ascii: "\n"))
            FileHandle.standardOutput.write(data)
        }
        try await memory.close()
    }

    static func run(_ command: Command, memory: Memory, appName: String) async throws -> Any {
        func text() throws -> String {
            guard let text = command.text else { throw Failure(description: "text is missing") }
            return text
        }
        func id() throws -> MemoryID {
            guard let id = command.id.flatMap({ MemoryID($0) }) else { throw Failure(description: "id is missing") }
            return id
        }
        switch command.name {
        case "join":
            try await memory.startSharing(in: URL(fileURLWithPath: try text(), isDirectory: true), as: appName)
        case "leave":
            try await memory.stopSharing()
        case "remember":
            return try await memory.remember(try text()).description
        case "remember-model-text":
            return try await memory.rememberModelText(try text()).description
        case "learn-from":
            return try await memory.learn(try text(), from: [.init(try id())]).description
        case "learn":
            return try await memory.learn(try text(), key: command.key).description
        case "correct":
            return try await memory.correct(try id(), to: try text()).description
        case "forget":
            try await memory.forget(try id())
        case "share":
            try await memory.share(try id())
        case "unshare":
            try await memory.stopSharing(try id())
        case "ignore":
            for app in try await memory.sharingOverview()?.apps ?? [] where app.name == command.text {
                try await memory.setIgnored(true, app: app.id)
            }
        case "own":
            let facts = try await memory.facts().map(\.text)
            return try await facts + memory.entries().map(\.text)
        case "claims":
            return try await memory.sharedFacts().map {
                ["id": $0.id.description, "text": $0.text, "app": $0.appName, "key": $0.key ?? ""]
            }
        case "overview":
            guard let overview = try await memory.sharingOverview() else { return ["on": false] }
            return [
                "on": true,
                "shared": overview.sharedIDs.map(\.description),
                "problem": overview.problem ?? "",
                "apps": overview.apps.map { ["name": $0.name, "state": "\($0.state)", "facts": $0.factCount] },
            ] as [String: Any]
        case "search":
            return try await memory.search(try text()).items.map {
                ["text": $0.text, "app": $0.sharedBy ?? "", "id": $0.memoryID?.description ?? ""]
            }
        default:
            throw Failure(description: "unknown command \(command.name)")
        }
        return "ok"
    }
}
