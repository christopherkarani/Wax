import Foundation
import Wax
import WaxBroker
import WaxCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Fields a capture hook reads from host hook stdin (Claude Code shape).
///
/// Zero-LLM capture: Wax stores only what the host already hands the hook
/// (`last_assistant_message`, `compact_summary`, tool names, file paths and
/// shell commands). It never reads or ships the transcript.
struct HostHookCapturePayload: Equatable, Sendable {
    var eventName: String = ""
    var conversationID: String = ""
    var cwd: String = ""
    var toolName: String = ""
    var filePath: String = ""
    var command: String = ""
    var lastAssistantMessage: String = ""
    var compactSummary: String = ""
    var trigger: String = ""
    var reason: String = ""

    static func parse(_ data: Data) -> HostHookCapturePayload {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return HostHookCapturePayload()
        }
        let toolInput = object["tool_input"] as? [String: Any]
        return HostHookCapturePayload(
            eventName: string(object, ["hook_event_name", "hookEventName", "event_name", "event"]),
            conversationID: string(object, ["session_id", "sessionId", "conversation_id", "conversationId"]),
            cwd: string(object, ["cwd", "workspace_root", "workspaceRoot"]),
            toolName: string(object, ["tool_name", "toolName"]),
            filePath: string(toolInput, ["file_path", "notebook_path", "path"]),
            command: string(toolInput, ["command"]),
            lastAssistantMessage: string(object, ["last_assistant_message"]),
            compactSummary: string(object, ["compact_summary"]),
            trigger: string(object, ["trigger"]),
            reason: string(object, ["reason"])
        )
    }

    private static func string(_ object: [String: Any]?, _ keys: [String]) -> String {
        guard let object else { return "" }
        for key in keys {
            if let value = object[key] as? String {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return ""
    }
}

/// One spooled observation. Short keys keep the per-tool-call write small.
struct HostHookSpoolEntry: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case tool
        case stop
        case compact
    }

    var kind: Kind
    var tool: String?
    var path: String?
    var command: String?
    var text: String?
    var cwd: String?
    var atMs: Int64

    enum CodingKeys: String, CodingKey {
        case kind = "k"
        case tool = "t"
        case path = "p"
        case command = "c"
        case text = "x"
        case cwd = "d"
        case atMs = "ts"
    }
}

/// Append-only per-conversation JSONL spool beside the store.
///
/// Capture hooks fire on every tool call, so they only append a line here
/// (no broker round trip). The handoff is built from the spool when the
/// session ends or compacts.
struct HostHookSpool: Sendable {
    /// Appends stop once a spool reaches this size, so a runaway session
    /// cannot fill the disk.
    static let maxSpoolBytes = 2 * 1024 * 1024

    var directory: URL

    init(directory: URL) {
        self.directory = directory
    }

    init(storePath: String) {
        let store = URL(fileURLWithPath: Pathing.expandPath(storePath))
        self.directory = store.deletingLastPathComponent()
            .appendingPathComponent("hook-spool", isDirectory: true)
    }

    func fileURL(host: String, conversationID: String) -> URL {
        directory.appendingPathComponent(
            "\(Self.safeComponent(host))-\(Self.safeComponent(conversationID)).jsonl"
        )
    }

    /// Filename-safe id. Anything outside `[A-Za-z0-9._-]` or over 96 bytes is hashed.
    static func safeComponent(_ raw: String) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-")
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty,
           trimmed.utf8.count <= 96,
           !trimmed.hasPrefix("."),
           trimmed.unicodeScalars.allSatisfy({ allowed.contains($0) }) {
            return trimmed
        }
        return "h" + String(SHA256Checksum.digest(Data(trimmed.utf8)).hexString.prefix(32))
    }

    @discardableResult
    func append(_ entry: HostHookSpoolEntry, host: String, conversationID: String) -> Bool {
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            return false
        }
        let url = fileURL(host: host, conversationID: conversationID)
        if let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber,
           size.intValue >= Self.maxSpoolBytes {
            return false
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard var line = try? encoder.encode(entry) else { return false }
        line.append(0x0A)
        // One O_APPEND write per line: concurrent hook processes interleave
        // whole lines instead of clobbering each other.
        let fd = open(url.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { return false }
        defer { close(fd) }
        let written = line.withUnsafeBytes { buffer -> Int in
            guard let base = buffer.baseAddress else { return -1 }
            return write(fd, base, buffer.count)
        }
        return written == line.count
    }

    func read(host: String, conversationID: String) -> [HostHookSpoolEntry] {
        read(url: fileURL(host: host, conversationID: conversationID))
    }

    func read(url: URL) -> [HostHookSpoolEntry] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        return data.split(separator: 0x0A).compactMap { line in
            try? decoder.decode(HostHookSpoolEntry.self, from: Data(line))
        }
    }

    func remove(host: String, conversationID: String) {
        try? FileManager.default.removeItem(at: fileURL(host: host, conversationID: conversationID))
    }

    /// Spools for `host` untouched since `cutoff`, oldest first, excluding `excluding`.
    func staleSpools(host: String, idleSince cutoff: Date, excluding: URL?) -> [URL] {
        let prefix = "\(Self.safeComponent(host))-"
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else {
            return []
        }
        var stale: [(URL, Date)] = []
        for name in names where name.hasPrefix(prefix) && name.hasSuffix(".jsonl") {
            let url = directory.appendingPathComponent(name)
            if let excluding, url.standardizedFileURL.path == excluding.standardizedFileURL.path {
                continue
            }
            guard let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
                  modified < cutoff else {
                continue
            }
            stale.append((url, modified))
        }
        return stale.sorted { $0.1 < $1.1 }.map(\.0)
    }
}

/// Builds a bounded, deterministic handoff from spooled observations.
enum HostHookHandoffBuilder {
    static let maxBytes = 4_096
    static let maxFiles = 25
    static let maxCommands = 12
    static let maxCommandCharacters = 160
    static let maxTextCharacters = 1_500

    enum Trigger: Equatable, Sendable {
        case sessionEnd(reason: String)
        case compacted(trigger: String)
        case abandoned
        /// A past session read back from the host's own history files.
        case imported(dateLabel: String)
    }

    static func hostDisplayName(_ host: String) -> String {
        host.lowercased() == "claude" ? "Claude Code" : host
    }

    static func build(
        entries: [HostHookSpoolEntry],
        host: String,
        cwd: String,
        trigger: Trigger,
        context: [String] = []
    ) -> String? {
        let lastCompactIndex = entries.lastIndex { $0.kind == .compact }
        let compactSummary = lastCompactIndex.flatMap { entries[$0].text }?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let activityStart = lastCompactIndex.map { $0 + 1 } ?? 0
        let activity = entries[activityStart...]
        let lastMessage = entries.last { $0.kind == .stop }?.text?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let baseCWD = cwd.isEmpty ? (entries.last { $0.cwd != nil }?.cwd ?? "") : cwd

        // Files span the whole session (a compaction summary rarely names
        // every path); commands only cover activity since the last compaction.
        let files = uniqueKeepingLast(entries.compactMap { entry -> String? in
            guard entry.kind == .tool, let path = entry.path, !path.isEmpty else { return nil }
            return relative(path, to: baseCWD)
        })
        let commands = uniqueKeepingLast(activity.compactMap { entry -> String? in
            guard entry.kind == .tool, let command = entry.command, !command.isEmpty else { return nil }
            return truncate(oneLine(command), to: maxCommandCharacters)
        })

        guard !files.isEmpty || !commands.isEmpty || !compactSummary.isEmpty || !lastMessage.isEmpty else {
            return nil
        }

        let name = hostDisplayName(host)
        var lines: [String] = []
        switch trigger {
        case .sessionEnd(let reason):
            let suffix = reason.isEmpty ? "" : " (\(reason))"
            lines.append("\(name) session ended\(suffix). Captured automatically by Wax hooks.")
        case .compacted(let compactTrigger):
            let suffix = compactTrigger.isEmpty ? "" : " (\(compactTrigger))"
            lines.append("\(name) context compacted\(suffix). Captured automatically by Wax hooks.")
        case .abandoned:
            lines.append("\(name) session ended without a clean exit. Captured automatically by Wax hooks.")
        case .imported(let dateLabel):
            let suffix = dateLabel.isEmpty ? "" : " from \(dateLabel)"
            lines.append("\(name) session\(suffix). Imported from \(name) history by Wax.")
        }
        lines.append(contentsOf: context.filter { !$0.isEmpty })
        if !files.isEmpty {
            let shown = files.suffix(maxFiles)
            let more = files.count > shown.count ? " (+\(files.count - shown.count) more)" : ""
            lines.append("Files changed (\(files.count)): \(shown.joined(separator: ", "))\(more)")
        }
        if !commands.isEmpty {
            let shown = commands.suffix(maxCommands)
            lines.append("Commands run: " + shown.map { "`\($0)`" }.joined(separator: "; "))
        }
        if !compactSummary.isEmpty {
            lines.append("Compacted context summary:\n" + truncate(compactSummary, to: maxTextCharacters))
        }
        if !lastMessage.isEmpty {
            lines.append("Last assistant message:\n" + truncate(lastMessage, to: maxTextCharacters))
        }
        let text = lines.joined(separator: "\n")
        return SessionOpenAssembly.utf8Prefix(text, maxBytes: maxBytes)
    }

    static func truncate(_ text: String, to limit: Int) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(max(0, limit - 1))) + "…"
    }

    static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: { $0.isNewline || $0 == "\t" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func relative(_ path: String, to cwd: String) -> String {
        guard !cwd.isEmpty else { return path }
        let base = cwd.hasSuffix("/") ? cwd : cwd + "/"
        if path.hasPrefix(base) {
            return String(path.dropFirst(base.count))
        }
        return path
    }

    /// Unique values in order of their last occurrence.
    private static func uniqueKeepingLast(_ values: [String]) -> [String] {
        var seen = Set<String>()
        var reversed: [String] = []
        for value in values.reversed() where seen.insert(value).inserted {
            reversed.append(value)
        }
        return reversed.reversed()
    }
}

/// Where a built handoff goes. Injected so tests never need a broker.
struct HostHookHandoffSink: Sendable {
    var send: @Sendable (_ content: String, _ project: String?, _ metadata: [String: String]) -> Bool

    static func broker(
        storePath: String,
        noEmbedder: Bool,
        embedderChoice: String,
        timeoutSeconds: TimeInterval = 1.5
    ) -> HostHookHandoffSink {
        HostHookHandoffSink { content, project, metadata in
            guard let configuration = try? AgentBrokerCLI.configuration(
                storePath: storePath,
                embedderChoice: embedderChoice,
                noEmbedder: noEmbedder,
                requireVector: false,
                embedderTuning: .fromEnvironment()
            ) else {
                return false
            }
            var arguments: [String: AgentBrokerValue] = [
                "content": .string(content),
                "metadata": .object(metadata.mapValues { AgentBrokerValue.string($0) }),
            ]
            if let project {
                arguments["project"] = .string(project)
            }
            let response = try? AgentBrokerClient.probe(
                request: AgentBrokerRequest(command: "handoff", arguments: arguments),
                configuration: configuration,
                timeoutSeconds: timeoutSeconds
            )
            guard let response else { return false }
            if case .success(_) = response.outcome {
                return true
            }
            return false
        }
    }
}

/// Zero-LLM capture for host hooks: spool observations, flush handoffs.
enum HostHookCaptureRunner {
    /// Tools whose use is worth recording. Read-only tools are skipped.
    static let capturedTools: Set<String> = ["Edit", "Write", "MultiEdit", "NotebookEdit", "Bash"]
    /// PostToolUse matcher that mirrors ``capturedTools``.
    static let postToolUseMatcher = "Edit|Write|MultiEdit|NotebookEdit|Bash"
    static let maxSpooledTextCharacters = 4_000
    static let maxSpooledCommandCharacters = 300
    /// A spool untouched this long belongs to a session that never sent SessionEnd.
    static let abandonedAfterSeconds: TimeInterval = 12 * 60 * 60
    static let maxAbandonedFlushesPerRun = 3

    /// Metadata stamped on every captured handoff.
    static func metadata(host: String, conversationID: String) -> [String: String] {
        var metadata: [String: String] = [
            "wax.host": host.lowercased() == "claude" ? "claude-code" : host.lowercased(),
            "wax.capture": "hook",
        ]
        if !conversationID.isEmpty {
            metadata["wax.host_session"] = conversationID
        }
        return metadata
    }

    static func project(forCWD cwd: String) -> String? {
        guard !cwd.isEmpty else { return nil }
        let attribution = MCPProjectAttributionResolver.resolve(
            explicitProject: nil,
            explicitRepo: nil,
            advertisedCWD: cwd,
            mcpRoots: []
        )
        return attribution.project ?? attribution.repo
    }

    static func nowMs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }

    /// Handle a capture-role hook. Never fails the host: always returns silently.
    static func capture(
        host: String,
        payload: HostHookCapturePayload,
        spool: HostHookSpool,
        sink: HostHookHandoffSink,
        now: Date = Date()
    ) {
        guard !payload.conversationID.isEmpty else { return }
        let atMs = Int64(now.timeIntervalSince1970 * 1000)
        let cwd = payload.cwd.isEmpty ? nil : payload.cwd
        switch payload.eventName {
        case "PostToolUse":
            guard capturedTools.contains(payload.toolName) else { return }
            var entry = HostHookSpoolEntry(kind: .tool, tool: payload.toolName, cwd: cwd, atMs: atMs)
            if payload.toolName == "Bash" {
                let command = HostHookHandoffBuilder.truncate(
                    HostHookHandoffBuilder.oneLine(PrivateContentFilter.scrub(payload.command)),
                    to: maxSpooledCommandCharacters
                )
                guard !command.isEmpty else { return }
                entry.command = command
            } else {
                let path = PrivateContentFilter.scrub(payload.filePath)
                guard !path.isEmpty else { return }
                entry.path = path
            }
            spool.append(entry, host: host, conversationID: payload.conversationID)

        case "Stop":
            let text = HostHookHandoffBuilder.truncate(
                PrivateContentFilter.scrub(payload.lastAssistantMessage)
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                to: maxSpooledTextCharacters
            )
            if !text.isEmpty {
                spool.append(
                    HostHookSpoolEntry(kind: .stop, text: text, cwd: cwd, atMs: atMs),
                    host: host,
                    conversationID: payload.conversationID
                )
            }
            flushAbandoned(
                host: host,
                spool: spool,
                sink: sink,
                excluding: spool.fileURL(host: host, conversationID: payload.conversationID),
                now: now
            )

        case "PostCompact":
            let summary = HostHookHandoffBuilder.truncate(
                PrivateContentFilter.scrub(payload.compactSummary)
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                to: maxSpooledTextCharacters
            )
            guard !summary.isEmpty else { return }
            spool.append(
                HostHookSpoolEntry(kind: .compact, text: summary, cwd: cwd, atMs: atMs),
                host: host,
                conversationID: payload.conversationID
            )
            // Compaction is when the host forgets: save a handoff now so the
            // post-compact SessionStart prime can surface it.
            let entries = spool.read(host: host, conversationID: payload.conversationID)
            if let content = HostHookHandoffBuilder.build(
                entries: entries,
                host: host,
                cwd: payload.cwd,
                trigger: .compacted(trigger: payload.trigger)
            ) {
                _ = sink.send(
                    content,
                    project(forCWD: payload.cwd),
                    metadata(host: host, conversationID: payload.conversationID)
                )
            }

        default:
            return
        }
    }

    /// SessionEnd: write the final handoff and drop the spool once it lands.
    /// Returns whether a handoff was written.
    @discardableResult
    static func flushOnSessionEnd(
        host: String,
        payload: HostHookCapturePayload,
        spool: HostHookSpool,
        sink: HostHookHandoffSink
    ) -> Bool {
        guard !payload.conversationID.isEmpty else { return false }
        let entries = spool.read(host: host, conversationID: payload.conversationID)
        guard !entries.isEmpty else { return false }
        guard let content = HostHookHandoffBuilder.build(
            entries: entries,
            host: host,
            cwd: payload.cwd,
            trigger: .sessionEnd(reason: payload.reason)
        ) else {
            spool.remove(host: host, conversationID: payload.conversationID)
            return false
        }
        let sent = sink.send(
            content,
            project(forCWD: payload.cwd.isEmpty ? (entries.last { $0.cwd != nil }?.cwd ?? "") : payload.cwd),
            metadata(host: host, conversationID: payload.conversationID)
        )
        if sent {
            // Keep the spool when the broker is down: the next session's
            // abandoned-spool sweep retries it.
            spool.remove(host: host, conversationID: payload.conversationID)
        }
        return sent
    }

    /// Flush spools whose session never sent SessionEnd (crash, kill).
    static func flushAbandoned(
        host: String,
        spool: HostHookSpool,
        sink: HostHookHandoffSink,
        excluding: URL?,
        now: Date = Date()
    ) {
        let cutoff = now.addingTimeInterval(-abandonedAfterSeconds)
        let stale = spool.staleSpools(host: host, idleSince: cutoff, excluding: excluding)
        for url in stale.prefix(maxAbandonedFlushesPerRun) {
            let entries = spool.read(url: url)
            let cwd = entries.last { $0.cwd != nil }?.cwd ?? ""
            guard let content = HostHookHandoffBuilder.build(
                entries: entries,
                host: host,
                cwd: cwd,
                trigger: .abandoned
            ) else {
                try? FileManager.default.removeItem(at: url)
                continue
            }
            if sink.send(content, project(forCWD: cwd), metadata(host: host, conversationID: "")) {
                try? FileManager.default.removeItem(at: url)
            } else {
                // Broker unreachable: stop and retry on a later Stop.
                return
            }
        }
    }
}
