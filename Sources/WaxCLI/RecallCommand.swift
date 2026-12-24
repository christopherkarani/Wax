import ArgumentParser
import Foundation
import Wax
import WaxBroker

struct RecallCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "recall",
        abstract: "Recall memories matching a query"
    )

    @OptionGroup var store: VectorStoreOptions

    @Argument(help: "Query to recall against")
    var query: String

    @Option(name: .customLong("limit"), help: "Maximum results to return (1-100, default 5)")
    var limit: Int = 5

    @Option(
        name: .customLong("scope"),
        help: "Broker recall scope: project (default; the project of --cwd), global, or session"
    )
    var scope: String?

    @Option(name: .customLong("project"), help: "Project to recall from (overrides the one --cwd implies)")
    var project: String?

    @Option(name: .customLong("repo"), help: "Repo to recall from (overrides the one --cwd implies)")
    var repo: String?

    @Option(
        name: .customLong("cwd"),
        help: "Directory whose project scoped recall uses (default: the current directory)"
    )
    var cwd: String?

    /// Arguments for the broker `recall` command. The broker scopes recall to a project by
    /// default and infers it from `cwd`, the way the MCP server sends the host's root. Without
    /// `cwd` it cannot resolve a project, so it keeps only memories stamped with no project:
    /// on a store written through MCP that is usually nothing.
    static func brokerArguments(
        query: String,
        limit: Int,
        scope: String?,
        project: String?,
        repo: String?,
        cwd: String
    ) -> [String: AgentBrokerValue] {
        var arguments: [String: AgentBrokerValue] = [
            "query": .string(query),
            "limit": .from(limit),
            "cwd": .string(cwd),
            // The compact reply leaves out the kind, frame and token count printed below.
            "verbosity": .string("verbose"),
        ]
        if let scope = nonEmpty(scope) { arguments["scope"] = .string(scope.lowercased()) }
        if let project = nonEmpty(project) { arguments["project"] = .string(project) }
        if let repo = nonEmpty(repo) { arguments["repo"] = .string(repo) }
        return arguments
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    func runAsync() async throws {
        guard limit >= 1, limit <= 100 else {
            throw CLIError("limit must be between 1 and 100")
        }

        if AgentBrokerPolicy.shouldUseBroker(store: store) {
            let response = try await AgentBrokerCLI.perform(
                command: "recall",
                arguments: Self.brokerArguments(
                    query: query,
                    limit: limit,
                    scope: scope,
                    project: project,
                    repo: repo,
                    cwd: cwd ?? FileManager.default.currentDirectoryPath
                ),
                storePath: store.storePath,
                embedderChoice: store.embedder.rawValue,
                noEmbedder: store.noEmbedder,
                requireVector: store.requireVector,
                embedderTuning: store.embedderTuning
            )
            let payload = try brokerPayloadObject(response)
            let daemonQuery = brokerString(payload, "query") ?? query
            let totalTokens = brokerInt(payload, "total_tokens") ?? 0
            let items = brokerArray(payload, "results")
            let scopeMissMessage = brokerString(payload, "scope_miss_message")

            switch store.format {
            case .json:
                let encodedItems: [[String: Any]] = items.compactMap { item in
                    guard let object = item.objectValue else { return nil }
                    return [
                        "rank": brokerInt(object, "rank") ?? 0,
                        "memory_id": brokerMemoryID(object),
                        "kind": brokerString(object, "kind") ?? "",
                        "frameId": brokerInt64(object, "frameId") ?? 0,
                        "score": object["score"]?.doubleValue ?? 0,
                        "text": brokerString(object, "text") ?? "",
                    ]
                }
                var output: [String: Any] = [
                    "query": daemonQuery,
                    "totalTokens": totalTokens,
                    "count": encodedItems.count,
                    "items": encodedItems,
                ]
                if let scopeName = brokerString(payload, "scope") { output["scope"] = scopeName }
                if let project = brokerString(payload, "project") { output["project"] = project }
                if let scopeMissMessage { output["scopeMissMessage"] = scopeMissMessage }
                printJSON(output)
            case .text:
                print("Query: \(daemonQuery)")
                print("Total tokens: \(totalTokens)")
                if let scopeMissMessage {
                    print("Note: \(scopeMissMessage)")
                }
                for item in items {
                    guard let object = item.objectValue else { continue }
                    print(
                        "\(brokerInt(object, "rank") ?? 0). [\(brokerString(object, "kind") ?? "unknown")] id=\(brokerMemoryID(object)) frame=\(brokerInt64(object, "frameId") ?? 0) score=\(String(format: "%.4f", object["score"]?.doubleValue ?? 0)) \(brokerString(object, "text") ?? "")"
                    )
                }
            }
            return
        }

        let url = try StoreSession.resolveURL(store.storePath)
        try await StoreSession.withOpen(
            at: url,
            noEmbedder: store.noEmbedder,
            embedderChoice: store.embedder,
            embedderTuning: store.embedderTuning,
            requireVector: store.requireVector
        ) { memory in
            let context = try await memory.recall(query: query, frameFilter: nil)
            let selected = context.items.prefix(limit)
            let memoryIDs = await brokerMemoryIDs(ofFrames: selected.map(\.frameId), in: memory)

            switch store.format {
            case .json:
                let items: [[String: Any]] = selected.enumerated().map { index, item in
                    [
                        "rank": index + 1,
                        "memory_id": memoryIDs[item.frameId] ?? "",
                        "kind": "\(item.kind)",
                        "frameId": item.frameId,
                        "score": Double(item.score),
                        "text": item.text,
                    ]
                }
                printJSON([
                    "query": context.query,
                    "totalTokens": context.totalTokens,
                    "count": items.count,
                    "items": items,
                ])
            case .text:
                print("Query: \(context.query)")
                print("Total tokens: \(context.totalTokens)")
                for (index, item) in selected.enumerated() {
                    print(
                        "\(index + 1). [\(item.kind)] id=\(memoryIDs[item.frameId] ?? "") frame=\(item.frameId) score=\(String(format: "%.4f", item.score)) \(item.text)"
                    )
                }
            }
        }
    }
}
