import Foundation

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// The `wax` command that belongs to this program: in the app, or in the folder it was built in.
public enum Command {
    public static let url = url(of: "Helpers/wax", or: "target/release/wax")

    /// Something that belongs to this program: in the app, or, if this is not the app, in the folder
    /// that all of Wax is built in.
    static func url(of part: String, or built: String) -> URL? {
        let program = (Bundle.main.executableURL ?? URL(filePath: CommandLine.arguments[0])).resolvingSymlinksInPath()
        let isThere = { (url: URL) in FileManager.default.isReadableFile(atPath: url.path(percentEncoded: false)) }
        var folder = program.deletingLastPathComponent()
        let inApp = folder.deletingLastPathComponent().appending(path: part)
        if isThere(inApp) { return inApp }
        while folder.pathComponents.count > 1 {
            let place = folder.appending(path: built)
            if isThere(place) { return place }
            folder.deleteLastPathComponent()
        }
        return nil
    }

    static func program() throws -> URL {
        guard let url else { throw Problem("The wax command is not where it should be.") }
        return url
    }

    /// Runs a program to its end and returns what it printed. Throws what it complained about if it
    /// says that it failed.
    static func run(
        _ program: URL, _ arguments: [String], input: String = "", environment: [String: String] = [:]
    ) async throws -> String {
        let process = Process()
        process.executableURL = program
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        let (to, from, trouble) = (Pipe(), Pipe(), Pipe())
        (process.standardInput, process.standardOutput, process.standardError) = (to, from, trouble)
        let (ended, end) = AsyncStream.makeStream(of: Never.self)
        process.terminationHandler = { _ in end.finish() }
        // If the program does not want the input, writing it should fail, and not end this program.
        signal(SIGPIPE, SIG_IGN)
        try process.run()
        async let output = all(of: from)
        async let complaint = all(of: trouble)
        try? to.fileHandleForWriting.write(contentsOf: Data(input.utf8))
        try? to.fileHandleForWriting.close()
        for await _ in ended {}
        let (text, why) = await (output, complaint)
        guard process.terminationStatus == 0, process.terminationReason == .exit else {
            throw Problem(why.isEmpty ? "The command stopped with \(process.terminationStatus)." : why)
        }
        return text
    }

    /// Reads in a thread of its own, because reading waits.
    private static func all(of pipe: Pipe) async -> String {
        await withCheckedContinuation { done in
            Thread.detachNewThread {
                let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
                done.resume(returning: String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines))
            }
        }
    }

    public struct Problem: LocalizedError {
        public let errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }
}

/// An AI agent on this computer that can save its conversations with Wax, and whether it uses a store.
public struct Setup: Sendable {
    public enum Kind: String, CaseIterable, Sendable {
        case claudeCode = "claude-code"
        case codex

        public var name: String {
            switch self {
            case .claudeCode: "Claude Code"
            case .codex: "Codex"
            }
        }
    }

    public let kind: Kind
    private let store: [String]
    private let environment: [String: String]

    /// What the agent has of Wax.
    public struct State: Decodable, Equatable, Sendable {
        /// The agent is on this computer.
        public let there: Bool
        /// It has the tools for this store.
        public let tools: Bool
        /// It saves conversations in this store.
        public let saves: Bool
        /// The user has turned off all hooks in its settings, so it cannot save.
        public let off: Bool
        /// The user has not told it yet that it may run the hooks. It asks when it starts.
        public let asks: Bool
        /// Some of what it has belongs to another copy of Wax or another store.
        public let elsewhere: Bool
        /// There is something of Wax to take away.
        public let any: Bool
        /// How something else that goes by the name of wax is started, such as Wax 1.
        public let other: String?
        /// That is Wax 1.
        public let isWax1: Bool
        public var isConnected: Bool { tools && saves && other == nil }

        enum CodingKeys: String, CodingKey {
            case there, tools, saves, off, asks, elsewhere, any, other
            case isWax1 = "wax_1"
        }
    }
    /// What the command says: this, or why it cannot tell.
    private struct Reply: Decodable {
        let state: State?
        let error: String?

        init(from decoder: any Decoder) throws {
            error = try decoder.container(keyedBy: Key.self).decodeIfPresent(String.self, forKey: .error)
            state = error == nil ? try State(from: decoder) : nil
        }
        enum Key: CodingKey { case error }
    }

    /// Without a store, this is about the usual one.
    public init(_ kind: Kind, store: URL?) {
        self.init(kind, store: store, environment: [:])
    }
    init(_ kind: Kind, store: URL?, environment: [String: String]) {
        self.kind = kind
        self.store = store.map { ["--store", $0.path(percentEncoded: false)] } ?? []
        self.environment = environment
    }

    public func state() async throws -> State {
        let all = try JSONDecoder().decode([String: Reply].self, from: Data(try await wax("connect", "--json").utf8))
        guard let state = all[kind.rawValue]?.state else {
            throw Command.Problem(all[kind.rawValue]?.error ?? "The wax command does not know \(kind.name).")
        }
        return state
    }
    /// Has it save conversations in the store, and gives it the tools. If something else goes by the
    /// name of wax, this fails unless `replacing` is set.
    public func connect(replacing: Bool = false) async throws {
        _ = try await wax(["connect", kind.rawValue] + (replacing ? ["--replace"] : []))
    }
    /// Takes both away again.
    public func disconnect() async throws {
        _ = try await wax("disconnect", kind.rawValue)
    }

    private func wax(_ arguments: String...) async throws -> String { try await wax(arguments) }
    private func wax(_ arguments: [String]) async throws -> String {
        try await Command.run(Command.program(), store + arguments, environment: environment)
    }
}

/// Whether a language model writes notes about the conversations in a store. Who does, and how often, is decided and kept
/// by the `wax` command.
public struct NoteWriter: Sendable {
    public struct State: Decodable, Equatable, Sendable {
        public let isOn: Bool
        /// Another command than that of Claude Code.
        public let with: String?
        /// How many requests there may be in 24 hours, and how many there were.
        public let perDay: Int
        public let asked: Int
        /// Whether that command, or Claude Code, is on this computer.
        public let there: Bool
        /// Why it did not work the last time.
        public let trouble: String?
        public let written: Int
        public let wanted: Int

        enum CodingKeys: String, CodingKey {
            case with, asked, there, trouble, written, wanted
            case isOn = "on"
            case perDay = "a_day"
        }
    }

    let store: URL

    public init(store: URL) { self.store = store }

    public func state() async throws -> State {
        try JSONDecoder().decode(State.self, from: Data(try await run("--json").utf8))
    }
    public func turnOn(perDay: Int, with command: String? = nil) async throws {
        _ = try await run(["on", "--a-day", String(perDay)] + (command.map { ["--with", $0] } ?? []))
    }
    public func turnOff() async throws { _ = try await run("off") }
    /// Has some written now, whether it is on or not.
    public func write(most: Int, with command: String? = nil) async throws {
        _ = try await run(["write", "--most", String(most)] + (command.map { ["--with", $0] } ?? []))
    }

    private func run(_ what: String...) async throws -> String { try await run(what) }
    private func run(_ what: [String]) async throws -> String {
        let store = ["--store", store.path(percentEncoded: false), "notes"]
        return try await Command.run(Command.program(), store + what)
    }
}
