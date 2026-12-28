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

/// Claude Code on this computer, and whether it uses a store.
public struct ClaudeCode: Sendable {
    private let store: [String]
    private let environment: [String: String]

    /// What Claude Code has of Wax.
    public struct State: Decodable, Equatable, Sendable {
        /// Claude Code is on this computer.
        public let there: Bool
        /// Its agent has the tools for this store.
        public let tools: Bool
        /// It saves conversations in this store.
        public let saves: Bool
        /// The user has turned off all hooks in its settings, so it cannot save.
        public let off: Bool
        /// Some of what it has belongs to another copy of Wax or another store.
        public let elsewhere: Bool
        /// There is something of Wax to take away.
        public let any: Bool
        /// How something else that goes by the name of wax is started, such as Wax 1.
        public let other: String?
        public var isConnected: Bool { tools && saves && other == nil }
    }

    /// Without a store, this is about the usual one.
    public init(store: URL?) {
        self.init(store: store, environment: [:])
    }
    init(store: URL?, environment: [String: String]) {
        self.store = store.map { ["--store", $0.path(percentEncoded: false)] } ?? []
        self.environment = environment
    }

    public func state() async throws -> State {
        try JSONDecoder().decode(State.self, from: Data(try await wax("connect", "--json").utf8))
    }
    /// Has it save conversations in the store, and gives its agent the tools. If something else goes
    /// by the name of wax, this fails unless `replacing` is set.
    public func connect(replacing: Bool = false) async throws {
        _ = try await wax(["connect", "claude-code"] + (replacing ? ["--replace"] : []))
    }
    /// Takes both away again.
    public func disconnect() async throws {
        _ = try await wax("disconnect", "claude-code")
    }

    private func wax(_ arguments: String...) async throws -> String { try await wax(arguments) }
    private func wax(_ arguments: [String]) async throws -> String {
        try await Command.run(Command.program(), store + arguments, environment: environment)
    }
}
