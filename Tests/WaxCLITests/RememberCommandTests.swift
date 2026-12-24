import Foundation
import Testing
import Wax
import WaxBroker
@testable import wax_cli

@Suite("RememberCommand")
struct RememberCommandTests {
    @Test func brokerArgumentsCarryTheCallersDirectory() {
        let arguments = RememberCommand.brokerArguments(
            content: "deploys happen on Tuesday",
            metadata: ["source": "test"],
            cwd: "/tmp/repo"
        )
        #expect(arguments["content"] == .string("deploys happen on Tuesday"))
        #expect(arguments["metadata"] == .object(["source": .string("test")]))
        #expect(arguments["cwd"] == .string("/tmp/repo"))
    }

    @Test(arguments: ["cwd", "project", "repo", "session_id"])
    func forwardedWritesKeepTheCallersOwnAttribution(key: String) {
        let arguments: [String: AgentBrokerValue] = ["content": .string("x"), key: .string("chosen")]
        #expect(withCallerDirectory(arguments, cwd: "/tmp/repo") == arguments)
    }

    @Test func forwardedWritesDefaultToTheCallersDirectory() {
        #expect(withCallerDirectory(["content": .string("x")], cwd: "/tmp/repo")["cwd"] == .string("/tmp/repo"))
    }

    /// A memory saved in a git repository was stamped with no project, so a recall from the
    /// same directory did not find it.
    @Test func recallFindsWhatRememberSavedInTheSameRepository() async throws {
        // Broker sockets live under this path, and socket paths are capped near 100 bytes.
        let root = URL(fileURLWithPath: "/tmp/wax-rr-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let repository = root.appendingPathComponent("squirrel-app", isDirectory: true)
        try FileManager.default.createDirectory(
            at: repository.appendingPathComponent(".git", isDirectory: true),
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ["--no-embedder", "--store-path", root.appendingPathComponent("m.wax").path]

        let saved = try run(["remember"] + store + ["Deploys of the feeder happen on Tuesday"], in: repository, root: root)
        #expect(saved.status == 0, "\(saved.output)")
        let text = try run(["recall", "--format", "text"] + store + ["feeder deploys"], in: repository, root: root)
        #expect(text.output.contains("Deploys of the feeder happen on Tuesday"), "\(text.output)")
        #expect(!text.output.contains("[unknown]"), "\(text.output)")
        #expect(!text.output.contains("Total tokens: 0"), "\(text.output)")
    }

    /// Each step takes the ID the step before it printed.
    @Test func correctAndForgetTakeTheIDsThatRememberAndRecallPrint() async throws {
        let root = URL(fileURLWithPath: "/tmp/wax-cf-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ["--no-embedder", "--store-path", root.appendingPathComponent("m.wax").path]
        func json(_ arguments: [String]) throws -> [String: Any] {
            let result = try run([arguments[0]] + store + arguments.dropFirst(), in: root, root: root)
            #expect(result.status == 0, "\(result.output)")
            return try #require(try JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
        }
        func hits(_ command: String, _ query: String) throws -> [[String: Any]] {
            try #require(try json([command, query])["items"] as? [[String: Any]])
        }

        let saved = try #require(try json(["remember", "The API listens on port 8080"])["memory_id"] as? String)
        #expect(try hits("search", "API port").first?["memory_id"] as? String == saved)
        #expect(try json(["correct", saved, "The API listens on port 9090"])["superseded"] as? String == saved)
        let found = try hits("recall", "API port")
        #expect(found.compactMap { $0["text"] as? String } == ["The API listens on port 9090"])
        let corrected = try #require(found.first?["memory_id"] as? String)
        #expect(try hits("search", "API port").first?["memory_id"] as? String == corrected)
        #expect(try json(["forget", corrected])["forgotten"] as? Bool == true)
        #expect(try hits("recall", "API port").isEmpty)
    }

    @Test func optionsBecomeTheBrokersArguments() throws {
        let command = try RememberCommand.parse([
            "x", "--memory-type", "decision", "--project", "p", "--repo", "r", "--file", "a.swift", "--file", "b.swift",
        ])
        let arguments = RememberCommand.brokerArguments(
            content: command.content, metadata: [:], memoryType: command.memoryType, project: command.project,
            repo: command.repo, files: command.files, cwd: "/tmp"
        )
        #expect(arguments["memory_type"] == .string("decision"))
        #expect(arguments["project"] == .string("p"))
        #expect(arguments["repo"] == .string("r"))
        #expect(arguments["files"] == .array([.string("a.swift"), .string("b.swift")]))
    }

    @Test(arguments: ["--limit", "--top-k"])
    func searchTakesLimitAndItsOlderName(option: String) throws {
        #expect(try SearchCommand.parse(["q", option, "7"]).limit == 7)
        #expect(try MemorySearchCommand.parse(["q", option, "7"]).limit == 7)
    }

    private func run(
        _ arguments: [String],
        in directory: URL,
        root: URL
    ) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: try builtProductPath(named: "wax-cli"))
        process.arguments = arguments
        process.currentDirectoryURL = directory
        var environment = ProcessInfo.processInfo.environment
        environment["HOME"] = root.path
        environment["WAX_BROKER_DIR"] = root.appendingPathComponent("b").path
        process.environment = environment
        // A file, not a pipe: a broker that outlives the command would hold a pipe open.
        let outputURL = root.appendingPathComponent("out-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: outputURL.path, contents: nil)
        let output = try FileHandle(forWritingTo: outputURL)
        process.standardOutput = output
        process.standardError = output
        try process.run()
        process.waitUntilExit()
        try output.close()
        return (process.terminationStatus, try String(contentsOf: outputURL, encoding: .utf8))
    }
}
