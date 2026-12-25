import ArgumentParser
import Foundation
import Wax
import WaxBroker

enum MCPPrimeHost: String, CaseIterable, ExpressibleByArgument {
    case claude
    case codex
    case grok
    case cursor
    case opencode
    case openclaw
    case muse

    /// Thin adapter over the canonical host vocabulary.
    var registry: MCPHostRegistry.Host {
        switch self {
        case .claude: return .claude
        case .codex: return .codex
        case .grok: return .grok
        case .cursor: return .cursor
        case .opencode: return .opencode
        case .openclaw: return .openclaw
        case .muse: return .muse
        }
    }
}

enum MCPPrimeOutputFormat: String, CaseIterable, ExpressibleByArgument {
    case json
    case claude
    case codex
    case grok
    case cursor
    case muse

    var assemblyFormat: MCPPrimeAssembly.Format {
        MCPHostRegistry.primeFormat(hostName: rawValue)
    }
}

struct MCPPrimeOutcome: Sendable, Equatable {
    var exitCode: Int32
    var stdout: String
    var stderr: String
    /// Rendered memory lines (person, project) this outcome put in context.
    var injectedTexts: [String] = []
}

enum MCPPrimeRunner {
    static let defaultTimeoutSeconds: TimeInterval = 10
    /// Hosts start the MCP server, which starts the broker, alongside
    /// session-start hooks. A prime that finds no listener waits this long
    /// for one to bind before it reports the broker down.
    static let defaultBrokerStartGraceSeconds: TimeInterval = 3

    struct Request: Sendable {
        var host: String
        var cwd: String
        var includePerson: Bool
        var format: MCPPrimeAssembly.Format
        var timeoutSeconds: TimeInterval
        var storePath: String
        var noEmbedder: Bool
        var embedderChoice: String
        var brokerStartGraceSeconds: TimeInterval = MCPPrimeRunner.defaultBrokerStartGraceSeconds
        var configuration: AgentBrokerConfiguration? = nil
        var probe: (@Sendable (AgentBrokerRequest, AgentBrokerConfiguration, TimeInterval) throws -> AgentBrokerResponse?)? = nil
        var isBrokerListening: @Sendable (String) -> Bool = { AgentBrokerClient.isSocketLive(socketPath: $0) }
        /// Hook event this prime answers; host formats echo it as
        /// `hookEventName`. Nil renders as SessionStart.
        var hookEventName: String? = nil
        /// Host session whose injected lines are recorded, so a later prompt
        /// prefetch in the same session does not repeat them. Nil records nothing.
        var seenSessionID: String? = nil
        var seenStore: HookPrimeSeenStore? = nil
        /// Hook primes inject only memories that match the session's topic
        /// (handoff, branch) or are locked; see ``HookInjectionGate``. The
        /// standalone `mcp prime` command keeps the ungated operator view.
        var relevanceGate: Bool = false
        /// How this prime treats the session's seen-record.
        var seenMode: HookPrimeSeenMode = .replace
        /// Clock for the gate's age check; nil means now.
        var nowMs: Int64? = nil
    }

    /// Project lines a gated session prime may add. A session start has no
    /// prompt yet, so it carries only the few memories that match the
    /// handoff or branch; the prompt prefetch brings the rest when asked.
    static let gatedSessionMaxProjectItems = 3
    /// Standing environment lessons a gated session start adds for the
    /// project whatever the topic ("TSan is unavailable on this machine"):
    /// they constrain any work in the repo, and the opening topic rarely
    /// names them.
    static let gatedSessionMaxStandingItems = 2
    /// Preferences a gated session start may add (locked ones, or ones that
    /// match the session's topic).
    static let gatedSessionMaxPersonItems = 3

    static func run(_ request: Request) -> MCPPrimeOutcome {
        let attribution = MCPProjectAttributionResolver.resolve(
            explicitProject: nil,
            explicitRepo: nil,
            advertisedCWD: request.cwd,
            mcpRoots: []
        )
        func failureEnvelope(_ error: Error) -> MCPPrimeAssembly.Envelope {
            let message = sanitizeProbeError(error)
            return MCPPrimeAssembly.assemble(
                MCPPrimeAssembly.Input(
                    host: request.host,
                    includePerson: false,
                    projectMiss: !attribution.isResolved,
                    project: attribution.project,
                    repo: attribution.repo,
                    personCandidates: [],
                    projectCandidates: [],
                    handoff: nil,
                    probeFailed: true,
                    probeError: message,
                    probeReason: isTimeoutMessage(message) ? .timeout : .brokerDown
                )
            )
        }

        do {
            let configuration = try request.configuration ?? AgentBrokerCLI.configuration(
                storePath: request.storePath,
                embedderChoice: request.embedderChoice,
                noEmbedder: request.noEmbedder,
                requireVector: false,
                embedderTuning: .fromEnvironment()
            )
            let probe = request.probe ?? { req, config, timeout in
                try AgentBrokerClient.probe(
                    request: req,
                    configuration: config,
                    timeoutSeconds: timeout
                )
            }
            let envelope = try loadEnvelope(
                request: request,
                attribution: attribution,
                configuration: configuration,
                probe: probe
            )
            let injected = (envelope.personItems + envelope.projectItems).map(\.text)
            recordSeen(
                (envelope.personItems + envelope.projectItems).flatMap { HookPrimeSeenStore.keys(for: $0) },
                request: request,
                configuration: configuration
            )
            return MCPPrimeOutcome(
                exitCode: 0,
                stdout: MCPPrimeAssembly.render(
                    envelope,
                    format: request.format,
                    hookEventName: request.hookEventName
                ),
                stderr: stderrForFailedProbe(envelope),
                injectedTexts: injected
            )
        } catch {
            // Hooks must never fail: exit 0 with the failure recorded in
            // the envelope (probe_failed/probe_error JSON, fixed model line).
            let envelope = failureEnvelope(error)
            return MCPPrimeOutcome(
                exitCode: 0,
                stdout: MCPPrimeAssembly.render(
                    envelope,
                    format: request.format,
                    hookEventName: request.hookEventName
                ),
                stderr: stderrForFailedProbe(envelope)
            )
        }
    }

    /// Records what this prime injected in the host session's seen-record.
    /// A fresh start, clear or compaction starts the record over (even when
    /// nothing was injected, so lines no longer in context may come back);
    /// a resume keeps the restored transcript's record and adds to it.
    private static func recordSeen(
        _ keys: [String],
        request: Request,
        configuration: AgentBrokerConfiguration
    ) {
        guard let sessionID = request.seenSessionID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !sessionID.isEmpty
        else {
            return
        }
        let store = request.seenStore ?? HookPrimeSeenStore(storePath: configuration.storePath)
        switch request.seenMode {
        case .replace:
            store.replace(
                keys: keys,
                storePath: configuration.storePath,
                host: request.host,
                sessionID: sessionID
            )
        case .merge:
            store.append(
                keys: keys,
                storePath: configuration.storePath,
                host: request.host,
                sessionID: sessionID
            )
        }
    }

    /// Keys already injected in this session that a resumed prime must not
    /// repeat. Empty for a fresh start, clear or compaction.
    private static func alreadySeen(
        request: Request,
        configuration: AgentBrokerConfiguration
    ) -> Set<String> {
        guard request.seenMode == .merge,
              let sessionID = request.seenSessionID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !sessionID.isEmpty
        else {
            return []
        }
        let store = request.seenStore ?? HookPrimeSeenStore(storePath: configuration.storePath)
        return store.load(storePath: configuration.storePath, host: request.host, sessionID: sessionID)
    }

    private static func loadEnvelope(
        request: Request,
        attribution: MCPProjectAttribution,
        configuration: AgentBrokerConfiguration,
        probe: @Sendable (AgentBrokerRequest, AgentBrokerConfiguration, TimeInterval) throws -> AgentBrokerResponse?
    ) throws -> MCPPrimeAssembly.Envelope {
        let deadline = Date().addingTimeInterval(max(0.05, request.timeoutSeconds))
        func remaining() -> TimeInterval {
            max(0.01, deadline.timeIntervalSinceNow)
        }
        var brokerWait = BrokerStartWait(
            socketPath: configuration.socketPath,
            graceSeconds: request.brokerStartGraceSeconds,
            budgetDeadline: deadline,
            isListening: request.isBrokerListening
        )

        var person: [MCPPrimeAssembly.Candidate] = []
        var project: [MCPPrimeAssembly.Candidate] = []
        var projectMiss = !attribution.isResolved
        var handoff: MCPPrimeAssembly.Handoff?
        var sawBroker = false
        // One failing probe must not abort the others: record the first
        // error and keep whatever partial results arrive.
        var probeError: String?
        var firstFailureKind: ProbeFailureKind?
        var handoffProbed = false
        // A gated (hook) prime outside a git repo has no project: a project
        // recall there falls back to every project and injects other
        // projects' memory into an unrelated session. Only the person lane
        // (and locked memory via it) applies there.
        let inRepo = attribution.project != nil || attribution.repo != nil
        let projectLane = attribution.isResolved && (!request.relevanceGate || inRepo)
        if request.relevanceGate, attribution.isResolved, !inRepo {
            projectMiss = true
        }

        // A gated prime needs the session's topic before it recalls, and a
        // handoff is the best topic a session start has: probe it first.
        if request.relevanceGate, projectLane, remaining() > 0.02 {
            handoffProbed = true
            let response = probeCatching(
                probe,
                AgentBrokerRequest(
                    command: "handoff_latest",
                    arguments: ["project": .from(attribution.project)]
                ),
                configuration,
                remaining(),
                brokerWait: &brokerWait,
                recordedError: &probeError,
                recordedKind: &firstFailureKind
            )
            if let payload = response?.payload {
                sawBroker = true
                handoff = MCPPrimeAssembly.handoff(from: payload)
            }
        }
        // A handoff written by Wax's own capture hooks lists the last
        // session's commands and files, not a plan: as context it is noise
        // in an unrelated session, and as a topic it pulls in memories about
        // shell commands. A resumed or compacted session already has that
        // context from the host. Hand-written handoffs still apply.
        var gateDropped: [HookInjectionGate.DropReason: Int] = [:]
        if request.relevanceGate, let found = handoff, HookInjectionGate.isBoilerplate(found.content) {
            handoff = nil
            gateDropped[.boilerplate, default: 0] += 1
        }
        let topic = request.relevanceGate
            ? sessionTopic(handoff: handoff, cwd: request.cwd, attribution: attribution)
            : HookInjectionGate.Topic()

        if projectLane, remaining() > 0.02 {
            var recallArguments: [String: AgentBrokerValue] = [
                // Notes stay eligible via the types filter below but get no
                // query keyword: assembly already ranks them last, and
                // a keyword would bias broker-side top-8 scoring so
                // notes could displace higher-signal hits.
                "query": .string(
                    "\(attribution.project ?? attribution.repo ?? "project") lessons facts decisions constraints"
                ),
                // Pool deeper than the rendered slots: assembly drops
                // secrets/mismatches and demotes stale hints.
                "limit": .from(12),
                "scope": .string("project"),
                "cwd": .string(request.cwd),
                "project": .from(attribution.project),
                "repo": .from(attribution.repo),
                "memory_types": .array([
                    .string(MemoryType.lesson.rawValue),
                    .string(MemoryType.fact.rawValue),
                    .string(MemoryType.decision.rawValue),
                    .string(MemoryType.constraint.rawValue),
                    .string(MemoryType.note.rawValue),
                ]),
                "mode": .string("text"),
            ]
            if request.relevanceGate, let topicQuery = sessionTopicQuery(handoff: handoff, cwd: request.cwd) {
                // Recall what the handoff/branch is about, with the broker's
                // default hybrid ranking for natural-language text.
                recallArguments["query"] = .string(topicQuery)
                recallArguments["mode"] = nil
            }
            let response = probeCatching(
                probe,
                AgentBrokerRequest(command: "recall", arguments: recallArguments),
                configuration,
                remaining(),
                brokerWait: &brokerWait,
                recordedError: &probeError,
                recordedKind: &firstFailureKind
            )
            if let payload = response?.payload {
                sawBroker = true
                let parsed = MCPPrimeAssembly.candidates(fromRecall: payload)
                project = parsed.items
                projectMiss = parsed.projectMiss || projectMiss
            }
        }

        if request.includePerson, remaining() > 0.02 {
            var personArguments: [String: AgentBrokerValue] = [
                "query": .string("standing preferences how this person works"),
                "limit": .from(6),
                "scope": .string("global"),
                "memory_types": .array([.string(MemoryType.userPreference.rawValue)]),
                "mode": .string("text"),
            ]
            if request.relevanceGate, inRepo {
                // With the project known, the broker drops preferences stamped
                // for other projects (an rv-only habit stays out of Wax work)
                // and keeps unscoped ones.
                personArguments["cwd"] = .string(request.cwd)
                personArguments["project"] = .from(attribution.project)
                personArguments["repo"] = .from(attribution.repo)
            }
            let response = probeCatching(
                probe,
                AgentBrokerRequest(command: "recall", arguments: personArguments),
                configuration,
                remaining(),
                brokerWait: &brokerWait,
                recordedError: &probeError,
                recordedKind: &firstFailureKind
            )
            if let payload = response?.payload {
                sawBroker = true
                person = MCPPrimeAssembly.candidates(fromRecall: payload).items
            }
        }

        var standing: [MCPPrimeAssembly.Candidate] = []
        if request.relevanceGate, projectLane, !projectMiss, remaining() > 0.02 {
            let response = probeCatching(
                probe,
                AgentBrokerRequest(command: "recall", arguments: [
                    "query": .string(HookInjectionGate.standingLessonQuery),
                    "limit": .from(12),
                    "scope": .string("project"),
                    "cwd": .string(request.cwd),
                    "project": .from(attribution.project),
                    "repo": .from(attribution.repo),
                    // Lessons only: project facts ("T4 compile chain on
                    // arch/…", "fm CLI on this Mac") describe past work or
                    // state and filled these slots with noise.
                    "memory_types": .array([.string(MemoryType.lesson.rawValue)]),
                    "mode": .string("text"),
                ]),
                configuration,
                remaining(),
                brokerWait: &brokerWait,
                recordedError: &probeError,
                recordedKind: &firstFailureKind
            )
            if let payload = response?.payload {
                sawBroker = true
                standing = MCPPrimeAssembly.candidates(fromRecall: payload).items
            }
        }

        if !handoffProbed, projectLane, !projectMiss, remaining() > 0.02 {
            let response = probeCatching(
                probe,
                AgentBrokerRequest(
                    command: "handoff_latest",
                    arguments: ["project": .from(attribution.project)]
                ),
                configuration,
                remaining(),
                brokerWait: &brokerWait,
                recordedError: &probeError,
                recordedKind: &firstFailureKind
            )
            if let payload = response?.payload {
                sawBroker = true
                handoff = MCPPrimeAssembly.handoff(from: payload)
            }
        }

        if !sawBroker, !attribution.isResolved {
            projectMiss = true
        }

        if request.relevanceGate {
            let seen = alreadySeen(request: request, configuration: configuration)
            let nowMs = request.nowMs ?? Int64(Date().timeIntervalSince1970 * 1000)
            let gatedProject = HookPrimeGate.apply(
                project,
                topic: topic,
                seen: seen,
                nowMs: nowMs,
                limit: gatedSessionMaxProjectItems
            )
            project = gatedProject.kept
            gateDropped.merge(gatedProject.dropped, uniquingKeysWith: +)
            project += standingLessons(
                standing,
                attribution: attribution,
                excluding: Set(project.flatMap { HookPrimeSeenStore.keys(for: $0) }).union(seen),
                nowMs: nowMs,
                limit: gatedSessionMaxStandingItems
            )
            // Preferences go through the same gate: the same few lines in
            // every session were judged irrelevant almost everywhere. Locked
            // preferences still always apply; the rest arrive with a prompt
            // that matches them (the prompt prefetch recalls preferences).
            let gatedPerson = HookPrimeGate.apply(
                person,
                topic: topic,
                seen: seen,
                nowMs: nowMs,
                limit: gatedSessionMaxPersonItems
            )
            person = gatedPerson.kept
            gateDropped.merge(gatedPerson.dropped, uniquingKeysWith: +)
        }

        return MCPPrimeAssembly.assemble(
            MCPPrimeAssembly.Input(
                host: request.host,
                includePerson: request.includePerson,
                projectMiss: projectMiss,
                project: attribution.project,
                repo: attribution.repo,
                personCandidates: person,
                projectCandidates: project,
                handoff: handoff,
                probeFailed: probeError != nil,
                probeError: probeError,
                probeReason: probeReason(
                    firstFailureKind: firstFailureKind,
                    probeFailed: probeError != nil,
                    projectMiss: projectMiss
                ),
                gateDropped: gateDropped
            )
        )
    }

    /// Lessons (not facts or constraints) stamped for this project that describe how its environment
    /// behaves (see ``HookInjectionGate/isStandingEnvironmentLesson(_:)``),
    /// minus anything already kept or seen. Unscoped memories are left to
    /// topic matching: a standing lesson must belong to this repo.
    static func standingLessons(
        _ candidates: [MCPPrimeAssembly.Candidate],
        attribution: MCPProjectAttribution,
        excluding taken: Set<String>,
        nowMs: Int64,
        limit: Int
    ) -> [MCPPrimeAssembly.Candidate] {
        func same(_ lhs: String?, _ rhs: String?) -> Bool {
            guard let lhs, let rhs else { return false }
            return lhs.caseInsensitiveCompare(rhs) == .orderedSame
        }
        var taken = taken
        var kept: [MCPPrimeAssembly.Candidate] = []
        for candidate in candidates where kept.count < limit {
            // Machine-written notes (capture llm/hook/import) only arrive
            // through topic matching, never as a topic-free standing item.
            guard candidate.capture == nil,
                  candidate.memoryType == MemoryType.lesson.rawValue,
                  same(candidate.project, attribution.project) || same(candidate.repo, attribution.repo)
            else { continue }
            let durability = candidate.durability?.lowercased()
            guard durability == nil || durability == MemoryDurability.durable.rawValue
                || durability == MemoryDurability.locked.rawValue
            else { continue }
            guard !HookInjectionGate.isBoilerplate(candidate.text),
                  HookInjectionGate.isStandingEnvironmentLesson(candidate.text),
                  !HookInjectionGate.readsAsStatus(candidate.text)
            else { continue }
            let keys = HookPrimeSeenStore.keys(for: candidate)
            guard !keys.contains(where: { taken.contains($0) }) else { continue }
            taken.formUnion(keys)
            // No "verify against the code" mark: an environment lesson is
            // about the machine, not the code, and the mark made agents hedge
            // on a lesson that still held. The rendered age still shows.
            var copy = candidate
            copy.oldHint = false
            kept.append(copy)
        }
        return kept
    }

    /// Topic of a session start: what the last handoff said and what the
    /// branch is called. Empty on a default branch with no handoff.
    static func sessionTopic(
        handoff: MCPPrimeAssembly.Handoff?,
        cwd: String,
        attribution: MCPProjectAttribution
    ) -> HookInjectionGate.Topic {
        let ignoring = [attribution.project, attribution.repo]
        var topic = HookInjectionGate.Topic(
            branch: MemorySemantics.snapshotGitCheckout(startingAt: cwd).branch,
            ignoring: ignoring
        )
        if let handoff, handoff.found {
            let text = ([handoff.content] + handoff.pendingTasks).joined(separator: "\n")
            topic = topic.union(HookInjectionGate.Topic(text: text, ignoring: ignoring))
        }
        return topic
    }

    /// Recall query for a gated session start, or nil when there is no topic.
    static func sessionTopicQuery(handoff: MCPPrimeAssembly.Handoff?, cwd: String) -> String? {
        var parts: [String] = []
        if let handoff, handoff.found {
            let text = ([handoff.content] + handoff.pendingTasks)
                .joined(separator: " ")
                .split(whereSeparator: { $0.isWhitespace })
                .joined(separator: " ")
            if !text.isEmpty {
                parts.append(String(text.prefix(400)))
            }
        }
        if let branch = MemorySemantics.snapshotGitCheckout(startingAt: cwd).branch {
            let words = HookInjectionGate.Topic(branch: branch).words
            if !words.isEmpty {
                parts.append(words.sorted().joined(separator: " "))
            }
        }
        let query = parts.joined(separator: " ")
        return query.isEmpty ? nil : query
    }

    /// Coarse class of one probe attempt's failure. Timeouts are retryable;
    /// unreachable covers a missing/dead socket and connection errors; an
    /// answered error means the broker replied but refused the request.
    private enum ProbeFailureKind {
        case timeout
        case unreachable
        case answeredWithError
    }

    /// Minimum remaining budget worth spending on a timeout retry. Below
    /// this the retry would expire immediately, so the first failure stands.
    private static let retryMinimumRemainingSeconds: TimeInterval = 0.5

    /// One bounded wait per prime for a broker that has not bound yet. The
    /// first unreachable lane spends it; later lanes see the outcome.
    private struct BrokerStartWait {
        let socketPath: String
        let graceSeconds: TimeInterval
        let budgetDeadline: Date
        let isListening: @Sendable (String) -> Bool
        private(set) var spent = false

        init(
            socketPath: String,
            graceSeconds: TimeInterval,
            budgetDeadline: Date,
            isListening: @escaping @Sendable (String) -> Bool
        ) {
            self.socketPath = socketPath
            self.graceSeconds = graceSeconds
            self.budgetDeadline = budgetDeadline
            self.isListening = isListening
        }

        /// Waits until a listener binds or the grace ends, leaving enough of
        /// the prime budget for the retry. Returns whether a listener bound.
        /// Only the first call waits; it never starts a broker.
        mutating func waitForListener() -> Bool {
            guard !spent else { return false }
            spent = true
            let waitDeadline = min(
                Date().addingTimeInterval(max(0, graceSeconds)),
                budgetDeadline.addingTimeInterval(-MCPPrimeRunner.retryMinimumRemainingSeconds)
            )
            while Date() < waitDeadline {
                if isListening(socketPath) { return true }
                Thread.sleep(forTimeInterval: 0.05)
            }
            return isListening(socketPath)
        }
    }

    /// One probe call that never throws: failures record the first sanitized
    /// error and yield nil so sibling probes still run. A nil response means
    /// the broker never answered (missing/dead socket, timeout) — that is a
    /// failure, not an empty result: empty results arrive as successful
    /// responses with empty result lists. A cold broker gets one retry when
    /// the first attempt times out; any other failure stands immediately.
    private static func probeCatching(
        _ probe: @Sendable (AgentBrokerRequest, AgentBrokerConfiguration, TimeInterval) throws -> AgentBrokerResponse?,
        _ request: AgentBrokerRequest,
        _ configuration: AgentBrokerConfiguration,
        _ timeout: @autoclosure () -> TimeInterval,
        brokerWait: inout BrokerStartWait,
        recordedError: inout String?,
        recordedKind: inout ProbeFailureKind?
    ) -> AgentBrokerResponse? {
        var first = attempt(probe, request, configuration, timeout(), isListening: brokerWait.isListening)
        // No listener yet: the host's MCP server may still be starting it. A
        // broker that binds is asked again, with the cold-broker retry below.
        if first.kind == .unreachable, first.response == nil, brokerWait.waitForListener() {
            first = attempt(probe, request, configuration, timeout(), isListening: brokerWait.isListening)
        }
        guard first.kind == .timeout, first.response == nil else {
            record(first, recordedError: &recordedError, recordedKind: &recordedKind)
            return first.response
        }
        guard timeout() > retryMinimumRemainingSeconds else {
            record(first, recordedError: &recordedError, recordedKind: &recordedKind)
            return nil
        }
        let second = attempt(probe, request, configuration, timeout(), isListening: brokerWait.isListening)
        if second.response != nil {
            // Retry rescued a cold broker: record only if it answered badly.
            record(second, recordedError: &recordedError, recordedKind: &recordedKind)
            return second.response
        }
        // Both attempts failed: keep the first timeout's error.
        record(first, recordedError: &recordedError, recordedKind: &recordedKind)
        return nil
    }

    private static func attempt(
        _ probe: @Sendable (AgentBrokerRequest, AgentBrokerConfiguration, TimeInterval) throws -> AgentBrokerResponse?,
        _ request: AgentBrokerRequest,
        _ configuration: AgentBrokerConfiguration,
        _ timeout: TimeInterval,
        isListening: @Sendable (String) -> Bool
    ) -> (response: AgentBrokerResponse?, kind: ProbeFailureKind?, message: String?) {
        do {
            let response = try probe(request, configuration, timeout)
            if let response {
                if let message = response.error {
                    return (response, .answeredWithError, sanitizeProbeMessage(message))
                }
                return (response, nil, nil)
            }
            // A live socket that never answered is a timeout (cold broker);
            // no listener at all means the broker is down.
            if isListening(configuration.socketPath) {
                return (nil, .timeout, "broker probe timed out")
            }
            return (nil, .unreachable, "broker did not respond")
        } catch {
            let message = sanitizeProbeError(error)
            return (nil, isTimeoutMessage(message) ? .timeout : .unreachable, message)
        }
    }

    private static func record(
        _ failure: (response: AgentBrokerResponse?, kind: ProbeFailureKind?, message: String?),
        recordedError: inout String?,
        recordedKind: inout ProbeFailureKind?
    ) {
        guard let kind = failure.kind else { return }
        if recordedKind == nil {
            recordedKind = kind
        }
        if recordedError == nil, let message = failure.message {
            recordedError = message
        }
    }

    private static func probeReason(
        firstFailureKind: ProbeFailureKind?,
        probeFailed: Bool,
        projectMiss: Bool
    ) -> MCPPrimeAssembly.ProbeReason? {
        guard probeFailed else { return nil }
        switch firstFailureKind {
        case .timeout:
            return .timeout
        case .unreachable, .none:
            return .brokerDown
        case .answeredWithError:
            // The broker answered but the project lane is unusable.
            return projectMiss ? .projectMiss : .brokerDown
        }
    }

    private static func isTimeoutMessage(_ message: String) -> Bool {
        let lowered = message.lowercased()
        return lowered.contains("timed out") || lowered.contains("timeout")
    }

    /// Host JSON formats drop probe_error, so the failure must also travel on
    /// stderr for operators. The hook entrypoint stays silent by mapping this
    /// back to ""; only the standalone prime command writes it.
    private static func stderrForFailedProbe(_ envelope: MCPPrimeAssembly.Envelope) -> String {
        guard envelope.probeFailed else { return "" }
        return envelope.probeError ?? ""
    }

    private static func sanitizeProbeError(_ error: Error) -> String {
        sanitizeProbeMessage(String(describing: error))
    }

    private static func sanitizeProbeMessage(_ message: String) -> String {
        let cleaned = MCPPrimeAssembly.sanitize(message)
            .replacingOccurrences(of: "\n", with: " ")
        let prefix = String(cleaned.prefix(200))
        return prefix.isEmpty ? "unknown probe error" : prefix
    }
}

extension WaxCLI.MCP {
    struct Prime: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "prime",
            abstract: "Read-only host prime of bounded project memory. Never opens a session."
        )

        @Option(name: .customLong("host"), help: "Host namespace: claude, codex, grok, cursor, opencode, openclaw, muse")
        var host: MCPPrimeHost

        @Option(name: .customLong("cwd"), help: "Client working directory used to resolve project/repo")
        var cwd: String

        @Flag(name: .customLong("include-person"), help: "Include up to 3 global user_preference hits")
        var includePerson = false

        @Option(name: .customLong("format"), help: "Output format: json, claude, codex, grok, cursor, muse")
        var format: MCPPrimeOutputFormat = .json

        @Option(name: .customLong("timeout-secs"), help: "Probe deadline in seconds (default 10)")
        var timeoutSeconds: Double = MCPPrimeRunner.defaultTimeoutSeconds

        @Option(name: .customLong("store-path"), help: "Path to Wax memory store")
        var storePath: String = StoreSession.defaultStorePath

        @Flag(name: .customLong("no-embedder"), help: "Match a text-only broker socket")
        var noEmbedder = false

        @Option(name: .customLong("embedder"), help: "Embedder identity used to locate the broker socket")
        var embedder: String = EmbedderChoice.auto.rawValue

        func run() throws {
            let outcome = MCPPrimeRunner.run(
                MCPPrimeRunner.Request(
                    host: host.rawValue,
                    cwd: cwd,
                    includePerson: includePerson,
                    format: format.assemblyFormat,
                    timeoutSeconds: timeoutSeconds,
                    storePath: storePath,
                    noEmbedder: noEmbedder,
                    embedderChoice: embedder
                )
            )
            FileHandle.standardOutput.write(Data((outcome.stdout + "\n").utf8))
            if !outcome.stderr.isEmpty {
                FileHandle.standardError.write(Data((outcome.stderr + "\n").utf8))
            }
        }
    }
}
