import ArgumentParser
import Foundation
import Wax
import WaxBroker

/// One Claude Code session read back from its transcript (`~/.claude/projects/<dir>/<session>.jsonl`).
///
/// Only what a capture hook would have seen is kept: edited file paths, shell
/// commands, compaction summaries, the last assistant message, plus the first
/// request and the session title. Every string passes through
/// ``PrivateContentFilter`` before it is kept.
struct ClaudeTranscriptSession: Equatable, Sendable {
    var sessionID: String
    var cwd: String
    var gitBranch: String
    var title: String
    var firstPrompt: String
    var startedAt: Date?
    var endedAt: Date?
    var entries: [HostHookSpoolEntry]
}

enum ClaudeTranscriptReader {
    static let maxPromptCharacters = 300
    /// Transcripts larger than this are skipped instead of loaded whole.
    static let maxTranscriptBytes = 64 * 1024 * 1024

    static func read(url: URL) -> ClaudeTranscriptSession? {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber,
              size.intValue <= maxTranscriptBytes,
              let data = try? Data(contentsOf: url)
        else { return nil }
        return parse(data, fallbackSessionID: url.deletingPathExtension().lastPathComponent)
    }

    static func parse(_ data: Data, fallbackSessionID: String) -> ClaudeTranscriptSession? {
        var session = ClaudeTranscriptSession(
            sessionID: "", cwd: "", gitBranch: "", title: "", firstPrompt: "",
            startedAt: nil, endedAt: nil, entries: []
        )
        var lastAssistantText = ""
        var firstStamp: String?
        var lastStamp: String?
        var sawConversation = false

        for line in data.split(separator: 0x0A) where !line.isEmpty {
            guard let object = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any] else {
                continue
            }
            let type = object["type"] as? String ?? ""
            if type == "summary" {
                if let title = object["summary"] as? String {
                    session.title = scrubbedLine(title, limit: 160)
                }
                continue
            }
            guard type == "user" || type == "assistant" else { continue }
            // Subagent turns are their own conversation; keep the main thread.
            if object["isSidechain"] as? Bool == true { continue }
            sawConversation = true

            if session.sessionID.isEmpty, let id = object["sessionId"] as? String { session.sessionID = id }
            if session.cwd.isEmpty, let cwd = object["cwd"] as? String { session.cwd = cwd }
            if let branch = object["gitBranch"] as? String, !branch.isEmpty { session.gitBranch = branch }
            // Timestamps are parsed once at the end; entries keep line order,
            // which is all the handoff builder relies on.
            if let stamp = object["timestamp"] as? String, !stamp.isEmpty {
                if firstStamp == nil { firstStamp = stamp }
                lastStamp = stamp
            }
            let atMs: Int64 = 0
            let cwd = (object["cwd"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let message = object["message"] as? [String: Any]
            let content = message?["content"]

            if type == "user" {
                let text = userText(content)
                if object["isCompactSummary"] as? Bool == true {
                    let summary = HostHookHandoffBuilder.truncate(
                        PrivateContentFilter.scrub(text).trimmingCharacters(in: .whitespacesAndNewlines),
                        to: HostHookCaptureRunner.maxSpooledTextCharacters
                    )
                    if !summary.isEmpty {
                        session.entries.append(HostHookSpoolEntry(kind: .compact, text: summary, cwd: cwd, atMs: atMs))
                    }
                } else if session.firstPrompt.isEmpty,
                          object["isMeta"] as? Bool != true,
                          isHumanPrompt(text) {
                    session.firstPrompt = scrubbedLine(text, limit: maxPromptCharacters)
                }
                continue
            }

            // assistant
            guard let blocks = content as? [[String: Any]] else {
                if let text = content as? String, !text.isEmpty {
                    lastAssistantText = text
                }
                continue
            }
            var texts: [String] = []
            for block in blocks {
                switch block["type"] as? String {
                case "text":
                    if let text = block["text"] as? String { texts.append(text) }
                case "tool_use":
                    if let entry = toolEntry(block, cwd: cwd, atMs: atMs) {
                        session.entries.append(entry)
                    }
                default:
                    continue
                }
            }
            let joined = texts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                lastAssistantText = joined
            }
        }

        guard sawConversation else { return nil }
        if session.sessionID.isEmpty { session.sessionID = fallbackSessionID }
        session.startedAt = firstStamp.flatMap(parseTimestamp)
        session.endedAt = lastStamp.flatMap(parseTimestamp)
        let endedAtMs = session.endedAt.map { Int64($0.timeIntervalSince1970 * 1000) } ?? 0
        let last = HostHookHandoffBuilder.truncate(
            PrivateContentFilter.scrub(lastAssistantText).trimmingCharacters(in: .whitespacesAndNewlines),
            to: HostHookCaptureRunner.maxSpooledTextCharacters
        )
        if !last.isEmpty {
            session.entries.append(HostHookSpoolEntry(kind: .stop, text: last, atMs: endedAtMs))
        }
        return session
    }

    static func toolEntry(_ block: [String: Any], cwd: String?, atMs: Int64) -> HostHookSpoolEntry? {
        guard let name = block["name"] as? String,
              HostHookCaptureRunner.capturedTools.contains(name)
        else { return nil }
        let input = block["input"] as? [String: Any] ?? [:]
        if name == "Bash" {
            guard let raw = input["command"] as? String else { return nil }
            let command = HostHookHandoffBuilder.truncate(
                HostHookHandoffBuilder.oneLine(PrivateContentFilter.scrub(raw)),
                to: HostHookCaptureRunner.maxSpooledCommandCharacters
            )
            guard !command.isEmpty else { return nil }
            return HostHookSpoolEntry(kind: .tool, tool: name, command: command, cwd: cwd, atMs: atMs)
        }
        let rawPath = (input["file_path"] as? String) ?? (input["notebook_path"] as? String) ?? (input["path"] as? String)
        guard let rawPath else { return nil }
        let path = PrivateContentFilter.scrub(rawPath).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return nil }
        return HostHookSpoolEntry(kind: .tool, tool: name, path: path, cwd: cwd, atMs: atMs)
    }

    /// Text of a user turn: a plain string, or its text blocks. Tool results are not text.
    static func userText(_ content: Any?) -> String {
        if let text = content as? String { return text }
        guard let blocks = content as? [[String: Any]] else { return "" }
        return blocks.compactMap { block -> String? in
            guard block["type"] as? String == "text" else { return nil }
            return block["text"] as? String
        }.joined(separator: "\n")
    }

    /// Slash-command echoes, local command output and interruption markers are
    /// not something the person asked for.
    static func isHumanPrompt(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let skippedPrefixes = ["<command-", "<local-command-", "Caveat:", "[Request interrupted", "<system-reminder>"]
        return !skippedPrefixes.contains { trimmed.hasPrefix($0) }
    }

    static func scrubbedLine(_ text: String, limit: Int) -> String {
        HostHookHandoffBuilder.truncate(
            HostHookHandoffBuilder.oneLine(PrivateContentFilter.scrub(text)),
            to: limit
        )
    }

    static func parseTimestamp(_ raw: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: raw) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: raw)
    }
}

/// What the importer remembers about sessions it has written, beside the store,
/// so a re-run skips unchanged transcripts, updates grown ones in place
/// (`remember(supersedes:)`), and never brings back a memory the person forgot.
struct ClaudeHistoryLedger: Codable, Equatable, Sendable {
    struct Entry: Codable, Equatable, Sendable {
        var memoryID: String?
        var bytes: Int
        var modifiedMs: Int64
        /// The person forgot this memory; do not import the session again.
        var retired: Bool = false
    }

    var sessions: [String: Entry] = [:]

    static func url(storePath: String) -> URL {
        URL(fileURLWithPath: Pathing.expandPath(storePath))
            .deletingLastPathComponent()
            .appendingPathComponent("import", isDirectory: true)
            .appendingPathComponent("claude-history.json")
    }

    static func load(from url: URL) -> ClaudeHistoryLedger {
        guard let data = try? Data(contentsOf: url),
              let ledger = try? JSONDecoder().decode(ClaudeHistoryLedger.self, from: data)
        else { return ClaudeHistoryLedger() }
        return ledger
    }

    func save(to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        try encoder.encode(self).write(to: url, options: .atomic)
    }
}

enum ClaudeHistoryImporter {
    struct Transcript: Equatable, Sendable {
        var url: URL
        var bytes: Int
        var modified: Date
    }

    struct Options: Sendable {
        var projectsDirectory: URL
        var since: Date
        var maxSessions: Int
        var dryRun: Bool
    }

    struct Report: Equatable, Sendable {
        var scanned = 0
        var imported = 0
        var updated = 0
        var unchanged = 0
        var empty = 0
        var retired = 0
        var failed = 0
        var errors: [String] = []
        var preview: String?

        var json: [String: Any] {
            var object: [String: Any] = [
                "scanned": scanned, "imported": imported, "updated": updated,
                "unchanged": unchanged, "empty": empty, "retired": retired, "failed": failed,
            ]
            if !errors.isEmpty { object["errors"] = Array(errors.prefix(5)) }
            if let preview { object["preview"] = preview }
            return object
        }
    }

    /// Writes one memory; returns its memory_id, or throws with the broker's message.
    typealias Remember = @Sendable (_ arguments: [String: AgentBrokerValue]) async throws -> String

    static let host = "claude"
    static let memoryType = "fact"
    static let sourceKind = "claude_code_history"

    /// Session transcripts directly inside each project directory, oldest first.
    /// Subagent transcripts (in nested directories) are skipped.
    static func discover(in root: URL, since: Date) -> [Transcript] {
        let fileManager = FileManager.default
        guard let projectDirs = try? fileManager.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) else { return [] }
        var transcripts: [Transcript] = []
        for dir in projectDirs where (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            guard let files = try? fileManager.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for file in files where file.pathExtension == "jsonl" {
                guard let values = try? file.resourceValues(
                    forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
                ), values.isRegularFile == true,
                    let modified = values.contentModificationDate,
                    modified >= since
                else { continue }
                transcripts.append(Transcript(url: file, bytes: values.fileSize ?? 0, modified: modified))
            }
        }
        return transcripts.sorted { $0.modified < $1.modified }
    }

    static func digest(_ session: ClaudeTranscriptSession) -> String? {
        let dateLabel = session.startedAt.map(dayLabel) ?? ""
        var context: [String] = []
        if !session.title.isEmpty { context.append("Title: \(session.title)") }
        if !session.firstPrompt.isEmpty { context.append("First request: \(session.firstPrompt)") }
        if !session.gitBranch.isEmpty, session.gitBranch != "HEAD" { context.append("Branch: \(session.gitBranch)") }
        return HostHookHandoffBuilder.build(
            entries: session.entries,
            host: host,
            cwd: session.cwd,
            trigger: .imported(dateLabel: dateLabel),
            context: context
        )
    }

    static func rememberArguments(
        content: String,
        session: ClaudeTranscriptSession,
        project: String?,
        supersedes: String?
    ) -> [String: AgentBrokerValue] {
        var metadata = HostHookCaptureRunner.metadata(host: host, conversationID: session.sessionID)
        metadata["wax.capture"] = "import"
        metadata[MemoryMetadataKeys.sourceKind] = sourceKind
        if let endedAt = session.endedAt ?? session.startedAt {
            metadata[MemoryMetadataKeys.createdAtMs] = String(Int64(endedAt.timeIntervalSince1970 * 1000))
        }
        var arguments: [String: AgentBrokerValue] = [
            "content": .string(content),
            "memory_type": .string(memoryType),
            "scope": .string("durable"),
            "metadata": .object(metadata.mapValues(AgentBrokerValue.string)),
        ]
        if let project {
            arguments["project"] = .string(project)
            arguments["repo"] = .string(project)
        }
        if let supersedes {
            arguments["supersedes"] = .string(supersedes)
        }
        return arguments
    }

    static func run(
        options: Options,
        ledger: inout ClaudeHistoryLedger,
        project: (String) -> String? = HostHookCaptureRunner.project(forCWD:),
        remember: Remember
    ) async -> Report {
        var report = Report()
        let transcripts = discover(in: options.projectsDirectory, since: options.since)
        // Newest sessions matter most; import the newest N, still oldest first.
        for transcript in transcripts.suffix(options.maxSessions) {
            report.scanned += 1
            let modifiedMs = Int64(transcript.modified.timeIntervalSince1970 * 1000)
            guard let session = ClaudeTranscriptReader.read(url: transcript.url) else {
                report.empty += 1
                continue
            }
            let previous = ledger.sessions[session.sessionID]
            if previous?.retired == true {
                report.retired += 1
                continue
            }
            if let previous, previous.bytes == transcript.bytes, previous.modifiedMs == modifiedMs {
                report.unchanged += 1
                continue
            }
            guard let content = digest(session) else {
                report.empty += 1
                continue
            }
            if options.dryRun {
                report.imported += 1
                report.preview = report.preview ?? content
                continue
            }
            let arguments = rememberArguments(
                content: content,
                session: session,
                project: project(session.cwd),
                supersedes: previous?.memoryID
            )
            do {
                let memoryID = try await remember(arguments)
                ledger.sessions[session.sessionID] = .init(
                    memoryID: memoryID, bytes: transcript.bytes, modifiedMs: modifiedMs
                )
                if previous?.memoryID != nil { report.updated += 1 } else { report.imported += 1 }
            } catch {
                let message = error.localizedDescription
                if previous?.memoryID != nil, isRetiredTargetError(message) {
                    // The person forgot the earlier import: respect that.
                    ledger.sessions[session.sessionID] = .init(
                        memoryID: previous?.memoryID, bytes: transcript.bytes, modifiedMs: modifiedMs, retired: true
                    )
                    report.retired += 1
                } else {
                    report.failed += 1
                    report.errors.append("\(session.sessionID): \(message)")
                }
            }
        }
        return report
    }

    static func isRetiredTargetError(_ message: String) -> Bool {
        message.contains("is already retired") || message.contains("No durable memory found")
    }

    static func dayLabel(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}

extension WaxCLI.MCP {
    struct ImportHistory: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "import-history",
            abstract: "Import past Claude Code sessions (~/.claude/projects) into Wax as one memory each, so recall starts warm."
        )

        @Option(name: .customLong("projects-dir"), help: "Claude Code projects directory")
        var projectsDir = "~/.claude/projects"

        @Option(name: .customLong("since-days"), help: "Only sessions active in the last N days (default 90)")
        var sinceDays = 90

        @Option(name: .customLong("max-sessions"), help: "Import at most the N most recent sessions (default 200)")
        var maxSessions = 200

        @Flag(name: .customLong("dry-run"), help: "Report what would be imported and preview one memory; write nothing")
        var dryRun = false

        @Option(name: .customLong("store-path"), help: "Path to Wax memory store")
        var storePath: String = StoreSession.defaultStorePath

        @Flag(name: .customLong("no-embedder"), help: "Match a text-only broker socket")
        var noEmbedder = false

        @Option(name: .customLong("embedder"), help: "Embedder identity used to locate the broker socket")
        var embedder: String = EmbedderChoice.auto.rawValue

        func validate() throws {
            guard sinceDays > 0 else { throw ValidationError("--since-days must be positive") }
            guard maxSessions > 0 else { throw ValidationError("--max-sessions must be positive") }
        }

        func runAsync() async throws {
            let options = ClaudeHistoryImporter.Options(
                projectsDirectory: URL(fileURLWithPath: Pathing.expandPath(projectsDir), isDirectory: true),
                since: Date().addingTimeInterval(-Double(sinceDays) * 86_400),
                maxSessions: maxSessions,
                dryRun: dryRun
            )
            let ledgerURL = ClaudeHistoryLedger.url(storePath: storePath)
            var ledger = ClaudeHistoryLedger.load(from: ledgerURL)

            let report: ClaudeHistoryImporter.Report
            if dryRun {
                report = await ClaudeHistoryImporter.run(options: options, ledger: &ledger, remember: { _ in "" })
            } else {
                let brokerConfiguration = try AgentBrokerCLI.configuration(
                    storePath: storePath,
                    embedderChoice: embedder,
                    noEmbedder: noEmbedder,
                    requireVector: false,
                    embedderTuning: .fromEnvironment()
                )
                // The broker is shared with every wax-mcp on this store, and one
                // may attach while the import runs, so the import never stops it:
                // a broker this call started leaves on its own idle timeout.
                _ = try await AgentBrokerClient.ensureAvailable(configuration: brokerConfiguration)
                report = await ClaudeHistoryImporter.run(options: options, ledger: &ledger, remember: { arguments in
                    let response = try await AgentBrokerClient.perform(
                        request: AgentBrokerRequest(command: "remember", arguments: arguments),
                        configuration: brokerConfiguration
                    )
                    switch response.outcome {
                    case .success(let payload):
                        guard let memoryID = payload.objectValue?["memory_id"]?.stringValue else {
                            throw CLIError("remember returned no memory_id")
                        }
                        return memoryID
                    case .failure(_, let message):
                        throw CLIError(message)
                    }
                })
                try ledger.save(to: ledgerURL)
            }

            var object = report.json
            object["dry_run"] = dryRun
            let data = try JSONSerialization.data(
                withJSONObject: object,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            )
            FileHandle.standardOutput.write(data + Data("\n".utf8))
            if report.failed > 0 {
                throw ExitCode(1)
            }
        }
    }
}
