import Foundation
import Testing
import Wax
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
