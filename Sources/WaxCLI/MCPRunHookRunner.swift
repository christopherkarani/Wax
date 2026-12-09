import Foundation
import Wax

struct HostHookStdinEvent: Equatable, Sendable {
    var eventName: String
    var conversationID: String
    var cwd: String
    /// Submitted prompt text (`UserPromptSubmit`). Empty for other events.
    var prompt: String = ""

    var isPromptSubmit: Bool {
        eventName.caseInsensitiveCompare(HostHookInstallPolicy.promptPrefetchEventName) == .orderedSame
    }
}

enum HostHookStdinParser {
    static let neverCloseEventNames: Set<String> = [
        "stop",
        "session.idle",
        "session.compacted",
        "experimental.session.compacting",
        "session.status",
    ]

    static func parse(_ data: Data) -> HostHookStdinEvent {
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let eventName = firstString(
            in: object,
            keys: ["hook_event_name", "hookEventName", "event_name", "event"]
        )
        let conversationID = firstString(
            in: object,
            keys: ["session_id", "sessionId", "conversation_id", "conversationId"]
        )
        let cwd = firstString(in: object, keys: ["cwd", "workspace_root", "workspaceRoot"])
        let prompt = firstString(in: object, keys: ["prompt", "user_prompt", "userPrompt"])
        return HostHookStdinEvent(
            eventName: eventName,
            conversationID: conversationID,
            cwd: cwd,
            prompt: prompt
        )
    }

    static func isNeverClose(_ eventName: String) -> Bool {
        neverCloseEventNames.contains(eventName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    private static func firstString(in object: [String: Any]?, keys: [String]) -> String {
        guard let object else { return "" }
        for key in keys {
            if let value = object[key] as? String {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return trimmed
                }
            }
        }
        return ""
    }
}

enum MCPRunHookRunner {
    struct Outcome: Sendable, Equatable {
        var exitCode: Int32
        var stdout: String
        var stderr: String
    }

    static func run(
        host: String,
        role: String,
        stdin: Data,
        storePath: String = StoreSession.defaultStorePath,
        noEmbedder: Bool = false,
        embedderChoice: String = EmbedderChoice.auto.rawValue
    ) -> Outcome {
        let event = HostHookStdinParser.parse(stdin)
        let normalizedRole = role.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalizedRole {
        case "prime":
            return prime(
                host: host,
                event: event,
                storePath: storePath,
                noEmbedder: noEmbedder,
                embedderChoice: embedderChoice
            )
        case "checkpoint":
            return checkpoint(
                host: host,
                event: event,
                storePath: storePath,
                noEmbedder: noEmbedder,
                embedderChoice: embedderChoice
            )
        default:
            return Outcome(exitCode: 0, stdout: "", stderr: "")
        }
    }

    private static func prime(
        host: String,
        event: HostHookStdinEvent,
        storePath: String,
        noEmbedder: Bool,
        embedderChoice: String
    ) -> Outcome {
        let format = MCPHostRegistry.primeFormat(hostName: host)
        if event.isPromptSubmit {
            // Per-prompt: recall against what was asked, skip lines already
            // in context, and stay silent on a miss or a failed probe.
            let outcome = MCPPrimeRunner.runPromptPrefetch(
                MCPPrimeRunner.PromptRequest(
                    host: host,
                    cwd: event.cwd,
                    prompt: event.prompt,
                    sessionID: event.conversationID,
                    format: format,
                    storePath: storePath,
                    noEmbedder: noEmbedder,
                    embedderChoice: embedderChoice
                )
            )
            return Outcome(exitCode: 0, stdout: outcome.stdout, stderr: "")
        }
        // Session start (startup, resume, clear, compact): the hook is the
        // opt-in that wires prime, so it also carries the person lane
        // (standing user_preference memories). Standalone `mcp prime`
        // keeps it behind --include-person.
        let outcome = MCPPrimeRunner.run(
            MCPPrimeRunner.Request(
                host: host,
                cwd: event.cwd,
                includePerson: true,
                format: format,
                timeoutSeconds: MCPPrimeRunner.defaultTimeoutSeconds,
                storePath: storePath,
                noEmbedder: noEmbedder,
                embedderChoice: embedderChoice,
                hookEventName: event.eventName.isEmpty ? nil : event.eventName,
                seenSessionID: event.conversationID
            )
        )
        return Outcome(exitCode: 0, stdout: outcome.stdout, stderr: "")
    }

    private static func checkpoint(
        host: String,
        event: HostHookStdinEvent,
        storePath: String,
        noEmbedder: Bool,
        embedderChoice: String
    ) -> Outcome {
        if HostHookStdinParser.isNeverClose(event.eventName) {
            return Outcome(exitCode: 0, stdout: "", stderr: "")
        }
        let outcome = MCPCheckpointRunner.run(
            MCPCheckpointRunner.Request(
                sessionID: nil,
                host: host,
                conversationID: event.conversationID.isEmpty ? nil : event.conversationID,
                cwd: event.cwd.isEmpty ? nil : event.cwd,
                contentFile: nil,
                strict: false,
                timeoutSeconds: MCPCheckpointRunner.defaultTimeoutSeconds,
                storePath: storePath,
                noEmbedder: noEmbedder,
                embedderChoice: embedderChoice
            )
        )
        return Outcome(exitCode: 0, stdout: outcome.stdout, stderr: "")
    }
}
