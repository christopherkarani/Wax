import ArgumentParser
import Foundation
import Wax
import WaxBroker

struct BrokerForwardOptions: ParsableArguments {
    @Option(name: .customLong("arg"), help: "Broker argument as key=value. Repeatable.")
    var arg: [String] = []

    @Option(name: .customLong("json-args"), help: "Additional broker arguments as a JSON object.")
    var jsonArgs: String?

    func values() throws -> [String: AgentBrokerValue] {
        var values: [String: AgentBrokerValue] = [:]
        if let jsonArgs {
            // Decode with the broker's own Codable mapping rather than
            // JSONSerialization: a bridged NSNumber 1 matches `as Bool`,
            // and JSONDecoder keeps true/false apart from numbers on every
            // platform and falls back to Double for integers outside Int64.
            let object = try JSONDecoder().decode(AgentBrokerValue.self, from: Data(jsonArgs.utf8))
            guard case .object(let dict) = object else {
                throw CLIError("--json-args must be a JSON object")
            }
            values = dict
        }

        for raw in arg {
            guard let separator = raw.firstIndex(of: "=") else {
                throw CLIError("--arg must be in key=value format")
            }
            let key = String(raw[..<separator])
            let rawValue = String(raw[raw.index(after: separator)...])
            guard !key.isEmpty else {
                throw CLIError("--arg key must not be empty")
            }
            values[key] = AgentBrokerValue(scalarString: rawValue)
        }
        return values
    }
}

private extension AgentBrokerValue {
    init(scalarString raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "null" {
            self = .null
        } else if trimmed == "true" {
            self = .bool(true)
        } else if trimmed == "false" {
            self = .bool(false)
        } else if let int = Int64(trimmed) {
            self = .int(int)
        } else if let double = Double(trimmed) {
            self = .double(double)
        } else {
            self = .string(raw)
        }
    }
}

/// Adds the caller's directory to a write that names no project, so the memory is stamped
/// with the project that `wax-cli recall` searches from the same directory. A session has
/// its own project.
func withCallerDirectory(
    _ arguments: [String: AgentBrokerValue],
    cwd: String = FileManager.default.currentDirectoryPath
) -> [String: AgentBrokerValue] {
    guard ["cwd", "project", "repo", "session_id"].allSatisfy({ arguments[$0] == nil }) else { return arguments }
    var arguments = arguments
    arguments["cwd"] = .string(cwd)
    return arguments
}

private func runBrokerForwardedCommand(
    _ command: String,
    store: VectorStoreOptions,
    forwarded: BrokerForwardOptions,
    baseArguments: [String: AgentBrokerValue] = [:],
    keepBrokerAlive: Bool = false,
    stampsProject: Bool = false
) async throws {
    guard !store.directStore else {
        throw CLIError("--direct-store is not supported for broker parity commands")
    }
    var arguments = try forwarded.values()
    for (key, value) in baseArguments {
        arguments[key] = value
    }
    if stampsProject { arguments = withCallerDirectory(arguments) }
    let response = try await AgentBrokerCLI.perform(
        command: command,
        arguments: arguments,
        storePath: store.storePath,
        embedderChoice: store.embedder.rawValue,
        noEmbedder: store.noEmbedder,
        requireVector: store.requireVector,
        embedderTuning: store.embedderTuning,
        shutdownIfStarted: !keepBrokerAlive
    )
    printBrokerResponse(response, format: store.format)
}

private func printBrokerResponse(_ response: AgentBrokerResponse, format: OutputFormat) {
    let payload = response.payload ?? .object(["status": .string("ok")])
    switch format {
    case .json:
        printJSONObject(payload.toJSONObject(), pretty: true)
    case .text:
        if case .object(let object) = payload,
           let displayText = object["display_text"]?.stringValue ?? object["message"]?.stringValue {
            print(displayText)
        } else {
            printJSONObject(payload.toJSONObject(), pretty: false)
        }
    }
}

private func printJSONObject(_ object: Any, pretty: Bool) {
    let options: JSONSerialization.WritingOptions = pretty
        ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        : [.sortedKeys, .withoutEscapingSlashes]
    guard JSONSerialization.isValidJSONObject(object),
          let data = try? JSONSerialization.data(withJSONObject: object, options: options),
          let string = String(data: data, encoding: .utf8)
    else {
        print("\(object)")
        return
    }
    print(string)
}

struct MemoryAppendCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "memory-append", abstract: "Append memory through the broker-compatible surface")
    @OptionGroup var store: VectorStoreOptions
    @OptionGroup var forwarded: BrokerForwardOptions
    @Argument var content: String
    func runAsync() async throws {
        let values = try forwarded.values()
        try await runBrokerForwardedCommand(
            "memory_append",
            store: store,
            forwarded: forwarded,
            baseArguments: ["content": .string(content)],
            keepBrokerAlive: values["session_id"] != nil,
            stampsProject: true
        )
    }
}

struct MemorySearchCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "memory-search", abstract: "Search broker memory horizons")
    @OptionGroup var store: VectorStoreOptions
    @OptionGroup var forwarded: BrokerForwardOptions
    @Argument var query: String
    @Option(name: [.customLong("limit"), .customLong("top-k")], help: "Maximum results to return (1-200, default 10)") var limit: Int?
    func runAsync() async throws {
        let values = try forwarded.values()
        var args: [String: AgentBrokerValue] = ["query": .string(query)]
        if let limit { args["limit"] = .from(limit) }
        try await runBrokerForwardedCommand(
            "memory_search",
            store: store,
            forwarded: forwarded,
            baseArguments: args,
            keepBrokerAlive: values["session_id"] != nil
        )
    }
}

struct MemoryGetCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "memory-get", abstract: "Read a memory by stable memory_id")
    @OptionGroup var store: VectorStoreOptions
    @OptionGroup var forwarded: BrokerForwardOptions
    @Argument var memoryID: String
    func runAsync() async throws {
        try await runBrokerForwardedCommand("memory_get", store: store, forwarded: forwarded, baseArguments: ["memory_id": .string(memoryID)])
    }
}

struct CorrectCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "correct",
        abstract: "Replace the text of a memory",
        discussion: "Keeps the memory's type, project and files. The old text leaves recall, and the memory gets a new memory_id."
    )
    @OptionGroup var store: VectorStoreOptions
    @OptionGroup var forwarded: BrokerForwardOptions
    @Argument(help: "memory_id printed by remember, recall or search, e.g. durable:42") var memoryID: String
    @Argument(help: "The full corrected text") var content: String
    func runAsync() async throws {
        try await runBrokerForwardedCommand(
            "correct",
            store: store,
            forwarded: forwarded,
            baseArguments: ["memory_id": .string(memoryID), "content": .string(content)],
            stampsProject: true
        )
    }
}

struct ForgetCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "forget",
        abstract: "Remove a memory from recall and search"
    )
    @OptionGroup var store: VectorStoreOptions
    @OptionGroup var forwarded: BrokerForwardOptions
    @Argument(help: "memory_id printed by remember, recall or search, e.g. durable:42") var memoryID: String
    func runAsync() async throws {
        try await runBrokerForwardedCommand("forget", store: store, forwarded: forwarded, baseArguments: ["memory_id": .string(memoryID)])
    }
}

struct MemoryPromoteCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "memory-promote", abstract: "Promote session memory into durable memory")
    @OptionGroup var store: VectorStoreOptions
    @OptionGroup var forwarded: BrokerForwardOptions
    func runAsync() async throws { try await runBrokerForwardedCommand("memory_promote", store: store, forwarded: forwarded) }
}

struct PromoteCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "promote", abstract: "Alias for memory-promote")
    @OptionGroup var store: VectorStoreOptions
    @OptionGroup var forwarded: BrokerForwardOptions
    func runAsync() async throws { try await runBrokerForwardedCommand("promote", store: store, forwarded: forwarded) }
}

struct MemoryHealthCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "memory-health", abstract: "Inspect memory quality and health")
    @OptionGroup var store: VectorStoreOptions
    @OptionGroup var forwarded: BrokerForwardOptions
    func runAsync() async throws { try await runBrokerForwardedCommand("memory_health", store: store, forwarded: forwarded) }
}

struct KnowledgeCaptureCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "knowledge-capture", abstract: "Capture durable knowledge and optional structured facts")
    @OptionGroup var store: VectorStoreOptions
    @OptionGroup var forwarded: BrokerForwardOptions
    @Argument var content: String
    func runAsync() async throws {
        try await runBrokerForwardedCommand("knowledge_capture", store: store, forwarded: forwarded, baseArguments: ["content": .string(content)], stampsProject: true)
    }
}

struct CorpusSearchCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "corpus-search", abstract: "Search broker-managed session history")
    @OptionGroup var store: VectorStoreOptions
    @OptionGroup var forwarded: BrokerForwardOptions
    @Argument var query: String
    @Option(name: .customLong("limit"), help: "Maximum results to return (1-200, default 10)") var limit: Int?
    func runAsync() async throws {
        var args: [String: AgentBrokerValue] = ["query": .string(query)]
        if let limit { args["limit"] = .from(limit) }
        try await runBrokerForwardedCommand("corpus_search", store: store, forwarded: forwarded, baseArguments: args)
    }
}

struct SessionStartCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "session-start", abstract: "Start a broker-managed session")
    @OptionGroup var store: VectorStoreOptions
    @OptionGroup var forwarded: BrokerForwardOptions
    func runAsync() async throws { try await runBrokerForwardedCommand("session_start", store: store, forwarded: forwarded, keepBrokerAlive: true) }
}

struct SessionResumeCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "session-resume", abstract: "Resume a broker-managed session")
    @OptionGroup var store: VectorStoreOptions
    @OptionGroup var forwarded: BrokerForwardOptions
    func runAsync() async throws { try await runBrokerForwardedCommand("session_resume", store: store, forwarded: forwarded, keepBrokerAlive: true) }
}

struct SessionEndCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "session-end", abstract: "End a broker-managed session")
    @OptionGroup var store: VectorStoreOptions
    @OptionGroup var forwarded: BrokerForwardOptions
    func runAsync() async throws { try await runBrokerForwardedCommand("session_end", store: store, forwarded: forwarded, keepBrokerAlive: false) }
}

struct SessionSynthesizeCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "session-synthesize", abstract: "Summarize and promote session memory candidates")
    @OptionGroup var store: VectorStoreOptions
    @OptionGroup var forwarded: BrokerForwardOptions
    func runAsync() async throws { try await runBrokerForwardedCommand("session_synthesize", store: store, forwarded: forwarded, keepBrokerAlive: true) }
}

struct CompactContextCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "compact-context", abstract: "Build a token-budgeted memory context")
    @OptionGroup var store: VectorStoreOptions
    @OptionGroup var forwarded: BrokerForwardOptions
    @Argument var query: String
    func runAsync() async throws {
        let values = try forwarded.values()
        try await runBrokerForwardedCommand(
            "compact_context",
            store: store,
            forwarded: forwarded,
            baseArguments: ["query": .string(query)],
            keepBrokerAlive: values["session_id"] != nil
        )
    }
}

struct MarkdownExportCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "markdown-export", abstract: "Export Markdown compatibility projections")
    @OptionGroup var store: VectorStoreOptions
    @OptionGroup var forwarded: BrokerForwardOptions
    func runAsync() async throws { try await runBrokerForwardedCommand("markdown_export", store: store, forwarded: forwarded) }
}

struct MarkdownSyncCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "markdown-sync", abstract: "Import managed Markdown projections")
    @OptionGroup var store: VectorStoreOptions
    @OptionGroup var forwarded: BrokerForwardOptions
    func runAsync() async throws { try await runBrokerForwardedCommand("markdown_sync", store: store, forwarded: forwarded) }
}

struct TaskStateMigrateCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "task-state-migrate", abstract: "Copy and repair legacy durable task-state memory")
    @OptionGroup var store: VectorStoreOptions
    @OptionGroup var forwarded: BrokerForwardOptions

    @Option(
        name: .customLong("destination-path"),
        help: "Distinct destination .wax path for the repaired copy"
    )
    var destinationPath: String?

    @Option(
        name: .customLong("orphan-policy"),
        help: "Orphan handling policy: quarantine (default) or drop"
    )
    var orphanPolicy: String?

    @Flag(name: .customLong("dry-run"), help: "Report the migration without creating a destination")
    var dryRun = false

    @Flag(
        name: .customLong("overwrite-destination"),
        help: "Replace an existing destination only when its migration manifest does not match"
    )
    var overwriteDestination = false

    func runAsync() async throws {
        var arguments = try forwarded.values()
        if let destinationPath {
            arguments["destination_path"] = .string(destinationPath)
        }
        if dryRun {
            arguments["dry_run"] = .bool(true)
        }
        if let orphanPolicy {
            arguments["orphan_policy"] = .string(orphanPolicy)
        }
        if overwriteDestination {
            arguments["overwrite_destination"] = .bool(true)
        }
        guard arguments["destination_path"]?.stringValue != nil else {
            throw CLIError("--destination-path is required")
        }

        let response: AgentBrokerResponse
        if store.directStore {
            response = try await performDirectTaskStateMigration(arguments: arguments)
        } else {
            response = try await AgentBrokerCLI.perform(
                command: "task_state_migrate",
                arguments: arguments,
                storePath: store.storePath,
                embedderChoice: store.embedder.rawValue,
                noEmbedder: store.noEmbedder,
                requireVector: store.requireVector,
                embedderTuning: store.embedderTuning
            )
        }
        printBrokerResponse(response, format: store.format)
    }

    private func performDirectTaskStateMigration(
        arguments: [String: AgentBrokerValue]
    ) async throws -> AgentBrokerResponse {
        let expandedStorePath = AgentBrokerPathing.expandPath(store.storePath)
        let service = try await AgentBrokerService(
            storePath: expandedStorePath,
            sessionRootPath: AgentBrokerPathing.resolveSessionRootPath(storePath: expandedStorePath),
            noEmbedder: store.noEmbedder,
            embedderChoice: store.embedder.rawValue,
            requireVector: store.requireVector,
            embedderTuning: store.embedderTuning
        )
        let response = await service.handle(
            AgentBrokerRequest(command: "task_state_migrate", arguments: arguments)
        )
        try await service.close()
        guard response.ok else {
            throw CLIError(response.error ?? "Broker command failed")
        }
        return response
    }
}
