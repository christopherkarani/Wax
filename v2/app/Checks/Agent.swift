import Foundation

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Plays an AI agent: starts `wax mcp`, as Claude Code does, and uses its tools.
///
/// One question at a time.
public actor Agent {
    /// The `wax` command that belongs to this program: in the app, or in the folder it was built in.
    public static let command: URL? = {
        let program = (Bundle.main.executableURL ?? URL(filePath: CommandLine.arguments[0])).resolvingSymlinksInPath()
        let isThere = { (url: URL) in FileManager.default.isExecutableFile(atPath: url.path(percentEncoded: false)) }
        var folder = program.deletingLastPathComponent()
        let inApp = folder.deletingLastPathComponent().appending(path: "Helpers/wax")
        if isThere(inApp) { return inApp }
        while folder.pathComponents.count > 1 {
            let built = folder.appending(path: "target/release/wax")
            if isThere(built) { return built }
            folder.deleteLastPathComponent()
        }
        return nil
    }()

    private let process = Process()
    private let input = Pipe()
    private let replies: AsyncStream<Data>
    private var asked = 0

    /// Starts the server for a store, as if the agent worked in `folder`.
    public init(store: URL, in folder: URL) throws {
        guard let command = Self.command else { throw Problem("The wax command is not where it should be.") }
        let output = Pipe()
        process.executableURL = command
        process.arguments = ["--store", store.path(percentEncoded: false), "mcp"]
        process.environment = ProcessInfo.processInfo.environment
            .merging(["CLAUDE_PROJECT_DIR": folder.path(percentEncoded: false)]) { $1 }
        process.standardInput = input
        process.standardOutput = output
        let (replies, to) = AsyncStream.makeStream(of: Data.self)
        self.replies = replies
        // If the server stops, writing to it should fail, and not end this program too.
        signal(SIGPIPE, SIG_IGN)
        try process.run()
        // A thread of its own, because reading waits.
        Thread.detachNewThread {
            var buffer = Data()
            while case let data = output.fileHandleForReading.availableData, !data.isEmpty {
                buffer += data
                while let end = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                    to.yield(Data(buffer[..<end]))
                    buffer = Data(buffer[(end + 1)...])
                }
            }
            to.finish()
        }
    }

    deinit {
        // It stops by itself when nobody can ask it anything more.
        try? input.fileHandleForWriting.close()
    }

    /// Says hello, and returns the names of the tools there are.
    public func connect() async throws -> [String] {
        let hello: [String: Any] = [
            "protocolVersion": "2025-11-25", "capabilities": [:], "clientInfo": ["name": "wax-check", "version": "1"],
        ]
        _ = try await ask("initialize", hello)
        let tools = try await ask("tools/list", [:])["tools"] as? [[String: Any]] ?? []
        return tools.compactMap { $0["name"] as? String }
    }

    /// Calls a tool. Returns what an agent gets to read, and throws if the tool says it failed.
    public func call(_ tool: String, _ arguments: [String: String]) async throws -> String {
        let result = try await ask("tools/call", ["name": tool, "arguments": arguments])
        let content = result["content"] as? [[String: Any]] ?? []
        let text = content.compactMap { $0["text"] as? String }.joined(separator: "\n")
        if result["isError"] as? Bool == true { throw Problem(text) }
        return text
    }

    private func ask(_ method: String, _ params: [String: Any]) async throws -> [String: Any] {
        asked += 1
        let request: [String: Any] = ["jsonrpc": "2.0", "id": asked, "method": method, "params": params]
        let line = try JSONSerialization.data(withJSONObject: request) + Data("\n".utf8)
        try input.fileHandleForWriting.write(contentsOf: line)
        guard let data = await next() else { throw Problem("The wax command stopped by itself.") }
        let reply = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        guard reply["id"] as? Int == asked, let result = reply["result"] as? [String: Any] else {
            throw Problem("An odd answer: \(String(decoding: data, as: UTF8.self))")
        }
        return result
    }

    private func next() async -> Data? {
        for await line in replies { return line }
        return nil
    }

    public struct Problem: LocalizedError {
        public let errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }
}
