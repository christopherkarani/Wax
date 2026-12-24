import Foundation
import Wax
import WaxBroker

struct HostHookStdinEvent: Equatable, Sendable {
    var eventName: String
    var conversationID: String
    var cwd: String
    /// Submitted prompt text (`UserPromptSubmit`). Empty for other events.
    var prompt: String = ""
    /// SessionStart source (`startup`, `resume`, `clear`, `compact`). Empty
    /// for other events.
    var source: String = ""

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
        let source = firstString(in: object, keys: ["source"])
        return HostHookStdinEvent(
            eventName: eventName,
            conversationID: conversationID,
            cwd: cwd,
            prompt: prompt,
            source: source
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
        embedderChoice: String = EmbedderChoice.auto.rawValue,
        handoffSink: HostHookHandoffSink? = nil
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
            let sink = handoffSink ?? HostHookHandoffSink.broker(
                storePath: storePath,
                noEmbedder: noEmbedder,
                embedderChoice: embedderChoice
            )
            return checkpoint(
                host: host,
                event: event,
                payload: HostHookCapturePayload.parse(stdin),
                storePath: storePath,
                noEmbedder: noEmbedder,
                embedderChoice: embedderChoice,
                sink: sink
            )
        case "capture":
            let sink = handoffSink ?? HostHookHandoffSink.broker(
                storePath: storePath,
                noEmbedder: noEmbedder,
                embedderChoice: embedderChoice
            )
            HostHookCaptureRunner.capture(
                host: host,
                payload: HostHookCapturePayload.parse(stdin),
                spool: HostHookSpool(storePath: storePath),
                sink: sink
            )
            return Outcome(exitCode: 0, stdout: "", stderr: "")
        case HostHookRole.fileContext.rawValue:
            let stdout = MCPFileContextHook.run(
                MCPFileContextHook.Request(
                    host: host,
                    stdin: stdin,
                    storePath: storePath,
                    noEmbedder: noEmbedder,
                    embedderChoice: embedderChoice
                )
            )
            return Outcome(exitCode: 0, stdout: stdout, stderr: "")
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
                    embedderChoice: embedderChoice,
                    debug: ProcessInfo.processInfo.environment["WAX_HOOK_DEBUG"] == "1"
                )
            )
            return Outcome(exitCode: 0, stdout: outcome.stdout, stderr: outcome.stderr)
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
                seenSessionID: event.conversationID,
                // A hook injects into every session, so it carries only what
                // matches the session's topic, and a resume does not repeat
                // what the restored transcript already holds.
                relevanceGate: true,
                seenMode: HookPrimeSeenMode.forSessionStart(source: event.source)
            )
        )
        return Outcome(exitCode: 0, stdout: outcome.stdout, stderr: "")
    }

    /// SessionEnd reasons after which the host keeps its MCP server (and
    /// the session it bound) alive: write the handoff, but do not close.
    static let keepSessionReasons: Set<String> = ["clear", "resume"]

    private static func checkpoint(
        host: String,
        event: HostHookStdinEvent,
        payload: HostHookCapturePayload,
        storePath: String,
        noEmbedder: Bool,
        embedderChoice: String,
        sink: HostHookHandoffSink
    ) -> Outcome {
        if HostHookStdinParser.isNeverClose(event.eventName) {
            return Outcome(exitCode: 0, stdout: "", stderr: "")
        }
        // Captured handoff first: it does not depend on a bound session, so
        // it lands even when transport teardown already closed the session.
        let wroteHandoff = HostHookCaptureRunner.flushOnSessionEnd(
            host: host,
            payload: payload,
            spool: HostHookSpool(storePath: storePath),
            sink: sink
        )
        if keepSessionReasons.contains(payload.reason.lowercased()) {
            let status = wroteHandoff ? "handoff_written" : "kept_open"
            return Outcome(
                exitCode: 0,
                stdout: #"{"already_ended":false,"reason":"session_kept","status":"\#(status)"}"#,
                stderr: ""
            )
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
