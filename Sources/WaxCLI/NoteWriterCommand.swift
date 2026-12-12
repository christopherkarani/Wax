import ArgumentParser
import Foundation
import Wax

/// Experimental LLM note writer: reads finished host sessions and asks a model
/// for typed notes (lesson / decision / fact).
///
/// Opt-in and offline by default (`--write` stores the notes). Host-agnostic:
/// it reads Claude Code transcripts or any host's capture spool, and the model
/// is the person's choice of backend.
enum NoteWriter {
    struct SessionReport: Sendable {
        var sessionID: String
        var source: String
        var cwd: String
        var backend: String
        var model: String
        var digestCharacters: Int
        var latencyMs: Int
        var inputTokens: Int?
        var outputTokens: Int?
        var costUSD: Double?
        var notes: [WrittenNote]
        var writtenIDs: [String] = []
        var error: String?
        var rawReply: String?

        var json: [String: Any] {
            var object: [String: Any] = [
                "session_id": sessionID, "source": source, "cwd": cwd,
                "backend": backend, "model": model,
                "digest_chars": digestCharacters, "latency_ms": latencyMs,
                "notes": notes.map { ["type": $0.type, "text": $0.text, "files": $0.files] as [String: Any] },
            ]
            if let inputTokens { object["input_tokens"] = inputTokens }
            if let outputTokens { object["output_tokens"] = outputTokens }
            if let costUSD { object["cost_usd"] = costUSD }
            if !writtenIDs.isEmpty { object["written_ids"] = writtenIDs }
            if let error { object["error"] = error }
            if let rawReply { object["raw_reply"] = rawReply }
            return object
        }
    }

    typealias Remember = @Sendable (_ arguments: [String: AgentBrokerValue]) async throws -> String

    static func run(
        digest: NoteWriterDigest,
        source: String,
        backend: any NoteWriterBackend,
        project: String?,
        remember: Remember?,
        clock: @Sendable () -> Date = { Date() }
    ) async -> SessionReport {
        let user = NoteWriterPrompt.user(digest: digest, maxCharacters: backend.maxDigestCharacters)
        var report = SessionReport(
            sessionID: digest.sessionID, source: source, cwd: digest.cwd,
            backend: backend.kind, model: backend.model,
            digestCharacters: user.count, latencyMs: 0, notes: []
        )
        let started = clock()
        do {
            let completion = try await backend.complete(system: NoteWriterPrompt.system, user: user)
            report.latencyMs = Int(clock().timeIntervalSince(started) * 1000)
            report.inputTokens = completion.inputTokens
            report.outputTokens = completion.outputTokens
            report.costUSD = completion.costUSD
            guard let notes = NoteWriterPrompt.parse(completion.text) else {
                report.error = "unparseable reply"
                report.rawReply = HostHookHandoffBuilder.truncate(completion.text, to: 600)
                return report
            }
            // The model may echo secrets it saw in tool output; scrub again.
            report.notes = notes.compactMap { note in
                let text = PrivateContentFilter.scrub(note.text).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return nil }
                return WrittenNote(type: note.type, text: text, files: note.files)
            }
        } catch {
            report.latencyMs = Int(clock().timeIntervalSince(started) * 1000)
            report.error = error.localizedDescription
            return report
        }
        guard let remember else { return report }
        for note in report.notes {
            do {
                let id = try await remember(rememberArguments(
                    note: note, digest: digest, backend: backend, project: project
                ))
                report.writtenIDs.append(id)
            } catch {
                report.error = "remember failed: \(error.localizedDescription)"
            }
        }
        return report
    }

    static func rememberArguments(
        note: WrittenNote,
        digest: NoteWriterDigest,
        backend: any NoteWriterBackend,
        project: String?
    ) -> [String: AgentBrokerValue] {
        var metadata = HostHookCaptureRunner.metadata(host: digest.host, conversationID: digest.sessionID)
        metadata["wax.capture"] = "llm"
        metadata["wax.note_writer"] = "\(backend.kind):\(backend.model)"
        let files = note.files.isEmpty ? [] : note.files
        if !files.isEmpty {
            metadata[MemoryMetadataKeys.files] = files.joined(separator: "\n")
        }
        var arguments: [String: AgentBrokerValue] = [
            "content": .string(note.text),
            "memory_type": .string(note.type),
            "scope": .string("durable"),
            "metadata": .object(metadata.mapValues(AgentBrokerValue.string)),
        ]
        if let project {
            arguments["project"] = .string(project)
            arguments["repo"] = .string(project)
        }
        return arguments
    }
}

extension WaxCLI.MCP {
    struct WriteNotes: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "write-notes",
            abstract: "Experimental: have an LLM write typed notes (lesson/decision/fact) from finished sessions. Dry run unless --write."
        )

        @Option(name: .customLong("transcript"), help: "Claude Code session transcript (.jsonl). Repeatable.")
        var transcripts: [String] = []

        @Option(name: .customLong("spool"), help: "Wax capture spool (~/.wax/hook-spool/<host>-<id>.jsonl), any host. Repeatable.")
        var spools: [String] = []

        @Option(name: .customLong("projects-dir"), help: "With no --transcript/--spool: scan this Claude Code projects directory")
        var projectsDir = "~/.claude/projects"

        @Option(name: .customLong("since-days"), help: "With a projects scan: sessions active in the last N days")
        var sinceDays = 14

        @Option(name: .customLong("max-sessions"), help: "With a projects scan: the N most recent sessions")
        var maxSessions = 5

        @Option(name: .customLong("backend"), help: "claude (claude -p, your Claude login), apple (on-device), or openai (any OpenAI-compatible endpoint)")
        var backend = "claude"

        @Option(name: .customLong("model"), help: "Model name. claude: haiku (default), sonnet, or a full id. openai: required.")
        var model: String?

        @Option(name: .customLong("endpoint"), help: "openai backend base URL (default WAX_NOTE_WRITER_ENDPOINT or http://localhost:11434/v1). Key: WAX_NOTE_WRITER_API_KEY or OPENAI_API_KEY.")
        var endpoint: String?

        @Flag(name: .customLong("write"), help: "Store the notes in Wax (default: print only)")
        var write = false

        @Option(name: .customLong("store-path"), help: "Path to Wax memory store")
        var storePath: String = StoreSession.defaultStorePath

        @Flag(name: .customLong("no-embedder"), help: "Match a text-only broker socket")
        var noEmbedder = false

        @Option(name: .customLong("embedder"), help: "Embedder identity used to locate the broker socket")
        var embedder: String = EmbedderChoice.auto.rawValue

        func validate() throws {
            guard sinceDays > 0, maxSessions > 0 else {
                throw ValidationError("--since-days and --max-sessions must be positive")
            }
        }

        func runAsync() async throws {
            let writer = try NoteWriterBackends.make(kind: self.backend, model: model, endpoint: endpoint)
            var inputs: [(NoteWriterDigest, String)] = []
            for path in transcripts {
                let url = URL(fileURLWithPath: Pathing.expandPath(path))
                if let digest = NoteWriterDigestBuilder.fromClaudeTranscript(url: url) {
                    inputs.append((digest, url.path))
                }
            }
            for path in spools {
                let url = URL(fileURLWithPath: Pathing.expandPath(path))
                let stem = url.deletingPathExtension().lastPathComponent
                let parts = stem.split(separator: "-", maxSplits: 1).map(String.init)
                let host = parts.first ?? "host"
                let session = parts.count > 1 ? parts[1] : stem
                let entries = HostHookSpool(directory: url.deletingLastPathComponent()).read(url: url)
                if let digest = NoteWriterDigestBuilder.fromSpool(entries: entries, host: host, sessionID: session) {
                    inputs.append((digest, url.path))
                }
            }
            if transcripts.isEmpty, spools.isEmpty {
                let found = ClaudeHistoryImporter.discover(
                    in: URL(fileURLWithPath: Pathing.expandPath(projectsDir), isDirectory: true),
                    since: Date().addingTimeInterval(-Double(sinceDays) * 86_400)
                )
                for transcript in found.suffix(maxSessions) {
                    if let digest = NoteWriterDigestBuilder.fromClaudeTranscript(url: transcript.url) {
                        inputs.append((digest, transcript.url.path))
                    }
                }
            }

            var remember: NoteWriter.Remember?
            if write {
                let configuration = try AgentBrokerCLI.configuration(
                    storePath: storePath,
                    embedderChoice: embedder,
                    noEmbedder: noEmbedder,
                    requireVector: false,
                    embedderTuning: .fromEnvironment()
                )
                _ = try await AgentBrokerClient.ensureAvailable(configuration: configuration)
                remember = { arguments in
                    let response = try await AgentBrokerClient.perform(
                        request: AgentBrokerRequest(command: "remember", arguments: arguments),
                        configuration: configuration
                    )
                    switch response.outcome {
                    case .success(let payload):
                        guard let id = payload.objectValue?["memory_id"]?.stringValue else {
                            throw CLIError("remember returned no memory_id")
                        }
                        return id
                    case .failure(_, let message):
                        throw CLIError(message)
                    }
                }
            }

            var failures = 0
            for (digest, source) in inputs {
                let report = await NoteWriter.run(
                    digest: digest,
                    source: source,
                    backend: writer,
                    project: HostHookCaptureRunner.project(forCWD: digest.cwd),
                    remember: remember
                )
                if report.error != nil { failures += 1 }
                let data = try JSONSerialization.data(
                    withJSONObject: report.json,
                    options: [.sortedKeys, .withoutEscapingSlashes]
                )
                FileHandle.standardOutput.write(data + Data("\n".utf8))
            }
            if inputs.isEmpty {
                FileHandle.standardError.write(Data("write-notes: no sessions found\n".utf8))
            }
            if failures > 0, failures == inputs.count {
                throw ExitCode(1)
            }
        }
    }
}
