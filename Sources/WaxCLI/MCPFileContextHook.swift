import Foundation
import Wax
import WaxBroker

/// `run-hook --role file-context`: Claude `PreToolUse` on `Read`.
///
/// Looks up memories tagged with the file being read (`remember(files:)`)
/// and returns them as `additionalContext`, one index line each. Read-only:
/// it never opens a session, never starts the broker, never blocks the read
/// (no `permissionDecision`), and prints nothing when there is nothing to say.
enum MCPFileContextHook {
    /// Internal deadline. Below the host hook timeout
    /// (``HostHookInstallPolicy/fileContextTimeoutSeconds``) so a slow broker
    /// yields no output instead of a discarded one.
    static let defaultTimeoutSeconds: TimeInterval = 2
    /// Lines injected per read. Small on purpose: this fires on every Read.
    static let defaultLimit = 3

    struct Request: Sendable {
        var host: String
        var stdin: Data
        var storePath: String
        var noEmbedder: Bool
        var embedderChoice: String
        var timeoutSeconds: TimeInterval = MCPFileContextHook.defaultTimeoutSeconds
        var limit: Int = MCPFileContextHook.defaultLimit
        var configuration: AgentBrokerConfiguration? = nil
        var probe: (@Sendable (AgentBrokerRequest, AgentBrokerConfiguration, TimeInterval) throws -> AgentBrokerResponse?)? = nil
    }

    struct ReadEvent: Equatable, Sendable {
        var filePath: String
        var cwd: String
    }

    /// The file a `Read` tool call is about to open. Nil for other tools or
    /// a missing path.
    static func readEvent(from stdin: Data) -> ReadEvent? {
        guard let object = (try? JSONSerialization.jsonObject(with: stdin)) as? [String: Any] else {
            return nil
        }
        if let toolName = object["tool_name"] as? String,
           toolName.trimmingCharacters(in: .whitespacesAndNewlines) != HostHookInstallPolicy.fileContextMatcher {
            return nil
        }
        guard let input = object["tool_input"] as? [String: Any] else { return nil }
        let raw = (input["file_path"] as? String) ?? (input["path"] as? String) ?? ""
        let filePath = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !filePath.isEmpty else { return nil }
        let cwd = ((object["cwd"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return ReadEvent(filePath: filePath, cwd: cwd)
    }

    /// Hook stdout. Empty unless the host is Claude and at least one memory matched.
    static func run(_ request: Request) -> String {
        guard MCPHostRegistry.primeFormat(hostName: request.host) == .claude else { return "" }
        guard let event = readEvent(from: request.stdin) else { return "" }
        do {
            let configuration = try request.configuration ?? AgentBrokerCLI.configuration(
                storePath: request.storePath,
                embedderChoice: request.embedderChoice,
                noEmbedder: request.noEmbedder,
                requireVector: false,
                embedderTuning: .fromEnvironment()
            )
            let probe = request.probe ?? { req, config, timeout in
                try AgentBrokerClient.probe(request: req, configuration: config, timeoutSeconds: timeout)
            }
            var arguments: [String: AgentBrokerValue] = [
                "file": .string(event.filePath),
                "limit": .from(max(1, request.limit)),
                "format": .string(RecallFormat.index.rawValue),
                "scope": .string("project"),
            ]
            if !event.cwd.isEmpty {
                arguments["cwd"] = .string(event.cwd)
            }
            guard let response = try probe(
                AgentBrokerRequest(command: "recall", arguments: arguments),
                configuration,
                max(0.05, request.timeoutSeconds)
            ), response.error == nil, let payload = response.payload?.objectValue else {
                return ""
            }
            return render(payload: payload)
        } catch {
            // Hooks never fail the host's tool call.
            return ""
        }
    }

    /// Claude `PreToolUse` JSON with the index lines, or "" for no hits.
    static func render(payload: [String: AgentBrokerValue]) -> String {
        let lines = (payload["results"]?.arrayValue ?? []).compactMap { $0.objectValue?["line"]?.stringValue }
            .map { MCPPrimeAssembly.sanitize($0) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return "" }
        let file = payload["file"]?.stringValue.map { MCPPrimeAssembly.sanitize($0) } ?? "this file"
        var text = "Wax memories tagged with \(file), newest first. Call recall with ids=[...] for full text.\n"
        text += lines.map { "- \($0)" }.joined(separator: "\n")
        let total = payload["total_matches"]?.intValue.map { Int($0) } ?? lines.count
        if total > lines.count {
            text += "\n(\(total - lines.count) more: recall with file=\(file))"
        }
        let object: [String: Any] = [
            "hookSpecificOutput": [
                "hookEventName": HostHookInstallPolicy.fileContextEventName,
                "additionalContext": text,
            ],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8)
        else {
            return ""
        }
        return json
    }
}
