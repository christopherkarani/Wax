import ArgumentParser
import Foundation
import Wax
import WaxBroker

struct RememberCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "remember",
        abstract: "Store content in Wax memory"
    )

    @OptionGroup var store: VectorStoreOptions

    @Argument(help: "Content to remember")
    var content: String

    @Option(
        name: .customLong("metadata"),
        help: "Metadata as key=value (repeatable)",
        transform: { raw in
            guard let eqIndex = raw.firstIndex(of: "=") else {
                throw ValidationError("Metadata must be in key=value format, got '\(raw)'")
            }
            let key = String(raw[raw.startIndex..<eqIndex])
            let value = String(raw[raw.index(after: eqIndex)...])
            guard !key.isEmpty else {
                throw ValidationError("Metadata key must not be empty")
            }
            return (key, value)
        }
    )
    var metadata: [(String, String)] = []

    @Option(
        name: .customLong("memory-type"),
        help: "Kind of memory: \(MemoryType.allCases.map(\.rawValue).joined(separator: ", "))"
    )
    var memoryType: String?

    @Option(name: .customLong("project"), help: "Project to save to (overrides the one --cwd implies)")
    var project: String?

    @Option(name: .customLong("repo"), help: "Repo to save to (overrides the one --cwd implies)")
    var repo: String?

    @Option(name: .customLong("file"), help: "File this memory is about (repeatable)")
    var files: [String] = []

    @Option(name: .customLong("cwd"), help: "Directory whose project the memory gets (default: the current directory)")
    var cwd: String?

    /// Arguments for the broker `remember` command. The broker stamps a memory with the
    /// project of `cwd`, and `recall` searches that project by default: a memory saved
    /// without `cwd` is not found by a recall from the same directory.
    static func brokerArguments(
        content: String,
        metadata: [String: String],
        memoryType: String? = nil,
        project: String? = nil,
        repo: String? = nil,
        files: [String] = [],
        cwd: String
    ) -> [String: AgentBrokerValue] {
        var arguments: [String: AgentBrokerValue] = [
            "content": .string(content),
            "metadata": .object(metadata.mapValues(AgentBrokerValue.string)),
            "cwd": .string(cwd),
        ]
        if let memoryType { arguments["memory_type"] = .string(memoryType) }
        if let project { arguments["project"] = .string(project) }
        if let repo { arguments["repo"] = .string(repo) }
        if !files.isEmpty { arguments["files"] = .array(files.map(AgentBrokerValue.string)) }
        return arguments
    }

    func runAsync() async throws {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw CLIError("Content must not be empty")
        }

        var meta: [String: String] = [:]
        for (key, value) in metadata {
            meta[key] = value
        }

        if AgentBrokerPolicy.shouldUseBroker(store: store) {
            let response = try await AgentBrokerCLI.perform(
                command: "remember",
                arguments: Self.brokerArguments(
                    content: trimmed,
                    metadata: meta,
                    memoryType: memoryType,
                    project: project,
                    repo: repo,
                    files: files,
                    cwd: cwd ?? FileManager.default.currentDirectoryPath
                ),
                storePath: store.storePath,
                embedderChoice: store.embedder.rawValue,
                noEmbedder: store.noEmbedder,
                requireVector: store.requireVector,
                embedderTuning: store.embedderTuning
            )
            let payload = try brokerPayloadObject(response)
            let frameCount = brokerInt(payload, "frameCount") ?? 0
            let pendingFrames = brokerInt(payload, "pendingFrames") ?? 0
            let framesAdded = brokerInt(payload, "framesAdded") ?? 0
            let memoryID = brokerString(payload, "memory_id") ?? ""
            switch store.format {
            case .json:
                printJSON([
                    "status": "ok",
                    "memory_id": memoryID,
                    "framesAdded": framesAdded,
                    "frameCount": frameCount,
                    "pendingFrames": pendingFrames,
                ])
            case .text:
                print("Remembered \(memoryID). \(framesAdded) frame(s) added (\(frameCount) total, \(pendingFrames) pending).")
            }
            return
        }

        guard memoryType == nil, project == nil, repo == nil, files.isEmpty, cwd == nil else {
            throw CLIError("--memory-type, --project, --repo, --file and --cwd need the broker; drop --direct-store")
        }
        let url = try StoreSession.resolveURL(store.storePath)
        // Respect `--no-embedder`; for write-heavy usage we skip prewarm to reduce cold-start latency.
        try await StoreSession.withOpen(
            at: url,
            noEmbedder: store.noEmbedder,
            skipPrewarm: true,
            embedderChoice: store.embedder,
            embedderTuning: store.embedderTuning,
            requireVector: store.requireVector
        ) { memory in
            let before = await memory.runtimeStats()
            let saved = try await memory.remember(trimmed, metadata: meta)
            let memoryID = BrokerMemoryID.durable(frameID: saved.frameId).wire

            // CLI is single-shot: auto-flush so frames are immediately searchable via FTS.
            try await memory.flush()

            let after = await memory.runtimeStats()
            let totalBefore = before.frameCount + before.pendingFrames
            let totalAfter = after.frameCount + after.pendingFrames
            let added = totalAfter >= totalBefore ? (totalAfter - totalBefore) : 0

            switch store.format {
            case .json:
                printJSON([
                    "status": "ok",
                    "memory_id": memoryID,
                    "framesAdded": added,
                    "frameCount": after.frameCount,
                    "pendingFrames": after.pendingFrames,
                ])
            case .text:
                print("Remembered \(memoryID). \(added) frame(s) added (\(after.frameCount) total, \(after.pendingFrames) pending).")
            }
        }
    }
}
