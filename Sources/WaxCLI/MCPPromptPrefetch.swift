import Foundation
import Wax
import WaxBroker
import WaxCore

/// Per-session record of the memory lines a hook already injected, so a
/// prompt prefetch does not repeat what SessionStart or an earlier prompt in
/// the same host session already put in context.
///
/// Stores only short hashes of normalized memory text, never the text
/// itself. Best-effort: every read or write failure degrades to "nothing
/// seen yet" and the hook keeps working.
struct HookPrimeSeenStore: Sendable {
    /// Keys kept per session; older keys roll off first.
    static let maxKeys = 256
    /// Session files untouched this long are pruned on the next SessionStart.
    static let staleAfterSeconds: TimeInterval = 7 * 24 * 60 * 60
    /// Normalized characters a key covers. Rendered items can be token-truncated,
    /// so the key covers a stable prefix rather than the full text.
    static let keyPrefixCharacters = 80

    var directory: URL

    init(directory: URL) {
        self.directory = directory
    }

    /// `hook-prime/` next to the broker session root for `storePath`, so a
    /// custom store keeps its own state beside its own sessions.
    init(storePath: String, environment: [String: String] = ProcessInfo.processInfo.environment) {
        let sessionRoot = AgentBrokerPathing.resolveSessionRootPath(
            storePath: storePath,
            environment: environment
        )
        self.directory = URL(fileURLWithPath: sessionRoot, isDirectory: true)
            .deletingLastPathComponent()
            .appendingPathComponent("hook-prime", isDirectory: true)
    }

    /// Stable key for a memory line: hash of its lowercased,
    /// whitespace-collapsed prefix.
    static func key(forText text: String) -> String {
        let collapsed = text
            .lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        let prefix = String(collapsed.prefix(keyPrefixCharacters))
        return String(SHA256Checksum.digest(Data(prefix.utf8)).hexString.prefix(24))
    }

    /// Every key a memory is known by: its id when recall returned one (so
    /// a reworded copy of the same memory still dedupes) and its text.
    static func keys(id: String?, text: String) -> [String] {
        var keys = [key(forText: text)]
        if let id = id?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty {
            keys.append(String(SHA256Checksum.digest(Data("id|\(id)".utf8)).hexString.prefix(24)))
        }
        return keys
    }

    static func keys(for candidate: MCPPrimeAssembly.Candidate) -> [String] {
        keys(id: candidate.id, text: MCPPrimeAssembly.sanitize(candidate.text))
    }

    static func keys(for item: MCPPrimeAssembly.Item) -> [String] {
        keys(id: item.id, text: item.text)
    }

    func fileURL(storePath: String, host: String, sessionID: String) -> URL {
        let identity = "\(storePath)|\(host.lowercased())|\(sessionID)"
        let digest = SHA256Checksum.digest(Data(identity.utf8)).hexString
        return directory.appendingPathComponent("\(digest.prefix(32)).json", isDirectory: false)
    }

    func load(storePath: String, host: String, sessionID: String) -> Set<String> {
        let url = fileURL(storePath: storePath, host: host, sessionID: sessionID)
        guard let data = try? Data(contentsOf: url),
              let keys = try? JSONDecoder().decode([String].self, from: data)
        else {
            return []
        }
        return Set(keys)
    }

    /// Start the session's record over with `keys` (SessionStart: startup,
    /// resume, clear, compact). After a clear or compaction the earlier lines
    /// are no longer in context, so they may be injected again.
    func replace(keys: [String], storePath: String, host: String, sessionID: String) {
        let url = fileURL(storePath: storePath, host: host, sessionID: sessionID)
        write(Self.deduplicated(keys), to: url)
        pruneStale(keeping: url)
    }

    /// Add `keys` to the session's record (UserPromptSubmit).
    func append(keys: [String], storePath: String, host: String, sessionID: String) {
        let url = fileURL(storePath: storePath, host: host, sessionID: sessionID)
        var existing: [String] = []
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode([String].self, from: data) {
            existing = decoded
        }
        write(Self.deduplicated(existing + keys), to: url)
    }

    private static func deduplicated(_ keys: [String]) -> [String] {
        var seen = Set<String>()
        var ordered: [String] = []
        for key in keys where seen.insert(key).inserted {
            ordered.append(key)
        }
        return Array(ordered.suffix(maxKeys))
    }

    private func write(_ keys: [String], to url: URL) {
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let data = try JSONEncoder().encode(keys)
            try data.write(to: url, options: [.atomic])
            try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            // Best-effort: a missing record only means a possible repeat.
        }
    }

    private func pruneStale(keeping current: URL, now: Date = Date()) {
        let fileManager = FileManager.default
        guard let entries = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        for entry in entries where entry.pathExtension == "json" && entry.lastPathComponent != current.lastPathComponent {
            let modified = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let modified, now.timeIntervalSince(modified) > Self.staleAfterSeconds {
                try? fileManager.removeItem(at: entry)
            }
        }
    }
}

/// How a session prime treats the host session's seen-record.
enum HookPrimeSeenMode: Sendable, Equatable {
    /// Fresh start, clear or compaction: earlier injections are no longer in
    /// context, so the record starts over.
    case replace
    /// Resume: the restored transcript still holds earlier injections, so
    /// skip them and add to the record.
    case merge

    /// Mode for a SessionStart `source` (`startup`, `resume`, `clear`,
    /// `compact`). Unknown or missing sources start over.
    static func forSessionStart(source: String) -> HookPrimeSeenMode {
        source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "resume" ? .merge : .replace
    }
}

/// Applies ``HookInjectionGate`` to recall candidates for a hook.
enum HookPrimeGate {
    struct Result: Sendable, Equatable {
        var kept: [MCPPrimeAssembly.Candidate]
        var dropped: [HookInjectionGate.DropReason: Int]
    }

    /// Keeps at most `limit` candidates that pass the gate and were not
    /// already injected this session, most relevant first (broker order
    /// breaks ties). Kept memories past the age line carry `oldHint`.
    static func apply(
        _ candidates: [MCPPrimeAssembly.Candidate],
        topic: HookInjectionGate.Topic,
        seen: Set<String>,
        nowMs: Int64,
        limit: Int
    ) -> Result {
        var dropped: [HookInjectionGate.DropReason: Int] = [:]
        var passing: [(offset: Int, relevance: Double, candidate: MCPPrimeAssembly.Candidate)] = []
        var keysTaken = Set<String>()
        for (offset, candidate) in candidates.enumerated() {
            let keys = HookPrimeSeenStore.keys(for: candidate)
            if keys.contains(where: { seen.contains($0) }) {
                dropped[.seen, default: 0] += 1
                continue
            }
            switch HookInjectionGate.evaluate(candidate.gateCandidate, topic: topic, nowMs: nowMs) {
            case .drop(let reason):
                dropped[reason, default: 0] += 1
            case .keep(let relevance, let old):
                // Recall can return the same memory twice (layers, paraphrase
                // rows); one copy is enough.
                guard !keys.contains(where: { keysTaken.contains($0) }) else { continue }
                keysTaken.formUnion(keys)
                var copy = candidate
                // Environment lessons are about the machine, not the code;
                // a "verify against the code" mark only makes agents hedge.
                copy.oldHint = old && !HookInjectionGate.isStandingEnvironmentLesson(candidate.text)
                // A lesson says what to do; at equal overlap it outranks the
                // facts and notes around it.
                let typeBonus = candidate.memoryType == MemoryType.lesson.rawValue ? 0.5 : 0
                passing.append((offset: offset, relevance: relevance + typeBonus, candidate: copy))
            }
        }
        // Several versions of one fact ("the LaunchAgent now runs 0.1.41",
        // "... 0.1.45", "... 0.1.46") outvote the one lesson that matters
        // and contradict each other. Keep the newest of each.
        let superseded = HookInjectionGate.supersededIndices(
            passing.map { (text: $0.candidate.text, memoryType: $0.candidate.memoryType, createdAtMs: $0.candidate.createdAtMs) }
        )
        if !superseded.isEmpty {
            dropped[.superseded, default: 0] += superseded.count
            passing = passing.enumerated().filter { !superseded.contains($0.offset) }.map(\.element)
        }
        let ranked = passing.sorted { lhs, rhs in
            if lhs.relevance != rhs.relevance { return lhs.relevance > rhs.relevance }
            return lhs.offset < rhs.offset
        }
        return Result(kept: ranked.prefix(max(0, limit)).map { $0.candidate }, dropped: dropped)
    }
}

/// Builds the recall query for a prompt-scoped prefetch from the text the
/// user submitted.
enum PromptPrefetchQuery {
    /// Prompts shorter than this ("ok", "go on", "yes") carry no topic.
    static let minimumCharacters = 12
    /// Recall only needs the gist; long pastes are cut to this prefix.
    static let maximumCharacters = 512

    /// Nil when the prompt should not trigger recall: too short, or a slash
    /// command (`/compact`, `/clear`, a skill), which is not a topic.
    static func make(from prompt: String) -> String? {
        let lines = prompt
            .split(omittingEmptySubsequences: false, whereSeparator: { $0.isNewline })
            .filter { line in
                // Claude Code wraps pasted text in marker lines; they are not topic words.
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                return !trimmed.hasPrefix("<pasted_content") && !trimmed.hasPrefix("</pasted_content")
            }
        let collapsed = lines
            .joined(separator: " ")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        guard collapsed.count >= minimumCharacters, !collapsed.hasPrefix("/") else {
            return nil
        }
        guard collapsed.count > maximumCharacters else { return collapsed }
        // A long paste often puts the error string, file path or symbol that
        // names the problem past the cut. Keep the opening, then append the
        // specific terms from the rest.
        let headLimit = maximumCharacters - maximumTailCharacters
        let head = String(collapsed.prefix(headLimit))
        let headKeys = Set(MatchPlan.salientChunks(in: head).map { $0.lowercased() })
        var tail = ""
        for chunk in MatchPlan.salientChunks(in: String(collapsed.dropFirst(headLimit)))
        where !headKeys.contains(chunk.lowercased()) {
            let addition = tail.isEmpty ? chunk : " " + chunk
            guard tail.count + addition.count <= maximumTailCharacters - 1 else { continue }
            tail += addition
        }
        guard !tail.isEmpty else { return String(collapsed.prefix(maximumCharacters)) }
        return head + " " + tail
    }

    /// Room, within ``maximumCharacters``, for terms taken from past the cut.
    static let maximumTailCharacters = 192
}

extension MCPPrimeRunner {
    /// Probe deadline for a prompt prefetch. The hook blocks the user's
    /// prompt, so it gets one short attempt and no retry.
    static let promptPrefetchTimeoutSeconds: TimeInterval = 2
    /// Lines a single prompt can add.
    static let promptPrefetchMaxItems = 3
    /// Rendered budget for a prompt prefetch (the session prime gets 800).
    static let promptPrefetchMaxTokens = 600
    /// Hook event a prompt prefetch answers.
    static let promptPrefetchEventName = HostHookInstallPolicy.promptPrefetchEventName

    struct PromptRequest: Sendable {
        var host: String
        var cwd: String
        var prompt: String
        var sessionID: String
        var format: MCPPrimeAssembly.Format
        var timeoutSeconds: TimeInterval = MCPPrimeRunner.promptPrefetchTimeoutSeconds
        var storePath: String
        var noEmbedder: Bool
        var embedderChoice: String
        var configuration: AgentBrokerConfiguration? = nil
        var seenStore: HookPrimeSeenStore? = nil
        var probe: (@Sendable (AgentBrokerRequest, AgentBrokerConfiguration, TimeInterval) throws -> AgentBrokerResponse?)? = nil
        /// Clock for the gate's age check; nil means now.
        var nowMs: Int64? = nil
        /// Write one JSON line to stderr with the recalled ids, what the
        /// gate kept and why it dropped the rest (`WAX_HOOK_DEBUG=1`).
        var debug: Bool = false
    }

    /// Debug line for a prompt prefetch: recall ids in broker order, kept
    /// ids and gate drops by reason.
    static func promptDebugLine(
        recalled: [MCPPrimeAssembly.Candidate],
        kept: [MCPPrimeAssembly.Candidate],
        dropped: [HookInjectionGate.DropReason: Int]
    ) -> String {
        let object: [String: Any] = [
            "wax_hook_debug": "prompt_prefetch",
            "recalled": recalled.map { $0.id ?? String($0.text.prefix(40)) },
            "kept": kept.map { $0.id ?? String($0.text.prefix(40)) },
            "gate_dropped": Dictionary(uniqueKeysWithValues: dropped.map { ($0.key.rawValue, $0.value) }),
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let line = String(data: data, encoding: .utf8)
        else { return "" }
        return line + "\n"
    }

    /// Topic of a submitted prompt. Claude Code's paste marker lines are
    /// wrapping, not topic.
    static func promptTopic(_ prompt: String, attribution: MCPProjectAttribution) -> HookInjectionGate.Topic {
        let text = prompt
            .split(omittingEmptySubsequences: false, whereSeparator: { $0.isNewline })
            .filter { line in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                return !trimmed.hasPrefix("<pasted_content") && !trimmed.hasPrefix("</pasted_content")
            }
            .joined(separator: "\n")
        return HookInjectionGate.Topic(text: text, ignoring: [attribution.project, attribution.repo])
    }

    /// Prompt-scoped recall for a `UserPromptSubmit` hook.
    ///
    /// Recalls project memory with the submitted prompt as the query, drops
    /// lines already injected in this host session, and renders at most
    /// `promptPrefetchMaxItems` new ones. Prints nothing on a miss, a
    /// failed probe, or when every hit was already injected: unlike the
    /// session prime, a per-prompt hook must not repeat a failure line on
    /// every turn. Read-only; never opens a session or starts a broker.
    static func runPromptPrefetch(_ request: PromptRequest) -> MCPPrimeOutcome {
        let silent = MCPPrimeOutcome(exitCode: 0, stdout: "", stderr: "")
        guard let query = PromptPrefetchQuery.make(from: request.prompt) else {
            return silent
        }
        let attribution = MCPProjectAttributionResolver.resolve(
            explicitProject: nil,
            explicitRepo: nil,
            advertisedCWD: request.cwd,
            mcpRoots: []
        )
        guard attribution.isResolved else {
            return silent
        }

        let configuration: AgentBrokerConfiguration
        do {
            configuration = try request.configuration ?? AgentBrokerCLI.configuration(
                storePath: request.storePath,
                embedderChoice: request.embedderChoice,
                noEmbedder: request.noEmbedder,
                requireVector: false,
                embedderTuning: .fromEnvironment()
            )
        } catch {
            return silent
        }
        let probe = request.probe ?? { req, config, timeout in
            try AgentBrokerClient.probe(
                request: req,
                configuration: config,
                timeoutSeconds: timeout
            )
        }

        let recall = AgentBrokerRequest(
            command: "recall",
            arguments: [
                // No mode: the broker's default hybrid ranking suits a
                // natural-language prompt better than the prime's text mode.
                "query": .string(query),
                "limit": .from(8),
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
                    // Preferences are no longer injected at every session
                    // start; they come in when a prompt matches them.
                    .string(MemoryType.userPreference.rawValue),
                ]),
            ]
        )
        let timeout = max(0.05, request.timeoutSeconds)
        // Lessons saved without a project ("launchctl bootstrap fails over
        // SSH on this Mac") apply in every repo but rank below the repo's
        // own memories and fall out of the project recall's top hits. Ask
        // for them in a second recall, run alongside the first so the hook
        // takes no longer; the gate still decides what is injected.
        let inRepo = attribution.project != nil || attribution.repo != nil
        let unscopedBox = PrefetchResultBox()
        let unscopedDone = DispatchGroup()
        if inRepo {
            let unscopedRecall = AgentBrokerRequest(
                command: "recall",
                arguments: [
                    "query": .string(query),
                    "limit": .from(6),
                    "scope": .string("global"),
                    "memory_types": .array([.string(MemoryType.lesson.rawValue)]),
                ]
            )
            unscopedDone.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { unscopedDone.leave() }
                if let unscoped = try? probe(unscopedRecall, configuration, timeout),
                   unscoped.error == nil,
                   let payload = unscoped.payload {
                    unscopedBox.set(MCPPrimeAssembly.candidates(fromRecall: payload).items.filter {
                        $0.project == nil && $0.repo == nil
                    })
                }
            }
        }
        let started = Date()
        let response: AgentBrokerResponse?
        do {
            response = try probe(recall, configuration, timeout)
        } catch {
            return silent
        }
        guard let response, response.error == nil, let payload = response.payload else {
            return silent
        }
        let parsed = MCPPrimeAssembly.candidates(fromRecall: payload)
        guard !parsed.projectMiss else {
            return silent
        }
        var candidates = parsed.items
        if inRepo {
            let left = max(0, timeout - Date().timeIntervalSince(started))
            if unscopedDone.wait(timeout: .now() + left) == .success {
                candidates += unscopedBox.get()
            }
        }

        let sessionID = request.sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        let seenStore = request.seenStore ?? HookPrimeSeenStore(storePath: configuration.storePath)
        let seen: Set<String> = sessionID.isEmpty
            ? []
            : seenStore.load(storePath: configuration.storePath, host: request.host, sessionID: sessionID)
        // Inject only what clearly matches this prompt and is not already in
        // context; recall always returns its top hits, relevant or not.
        let gated = HookPrimeGate.apply(
            candidates,
            topic: promptTopic(request.prompt, attribution: attribution),
            seen: seen,
            nowMs: request.nowMs ?? Int64(Date().timeIntervalSince1970 * 1000),
            limit: promptPrefetchMaxItems
        )
        let fresh = gated.kept
        let debugLine = request.debug
            ? promptDebugLine(recalled: candidates, kept: fresh, dropped: gated.dropped)
            : ""
        guard !fresh.isEmpty else {
            return MCPPrimeOutcome(exitCode: 0, stdout: "", stderr: debugLine)
        }

        let preference = MemoryType.userPreference.rawValue
        let freshPerson = fresh.filter { $0.memoryType == preference }
        let freshProject = fresh.filter { $0.memoryType != preference }
        let envelope = MCPPrimeAssembly.assemble(
            MCPPrimeAssembly.Input(
                host: request.host,
                includePerson: !freshPerson.isEmpty,
                projectMiss: false,
                project: attribution.project,
                repo: attribution.repo,
                personCandidates: freshPerson,
                projectCandidates: freshProject,
                handoff: nil,
                gateDropped: gated.dropped
            ),
            maxTokens: promptPrefetchMaxTokens
        )
        let injectedItems = envelope.personItems + envelope.projectItems
        guard !injectedItems.isEmpty, !envelope.hostContext.isEmpty else {
            return silent
        }
        if !sessionID.isEmpty {
            seenStore.append(
                keys: injectedItems.flatMap { HookPrimeSeenStore.keys(for: $0) },
                storePath: configuration.storePath,
                host: request.host,
                sessionID: sessionID
            )
        }
        return MCPPrimeOutcome(
            exitCode: 0,
            stdout: MCPPrimeAssembly.render(
                envelope,
                format: request.format,
                hookEventName: promptPrefetchEventName
            ),
            stderr: debugLine,
            injectedTexts: injectedItems.map(\.text)
        )
    }
}

/// Hand-off for the unscoped-lessons recall that runs beside the project recall.
private final class PrefetchResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [MCPPrimeAssembly.Candidate] = []
    func set(_ value: [MCPPrimeAssembly.Candidate]) {
        lock.lock(); defer { lock.unlock() }
        items = value
    }
    func get() -> [MCPPrimeAssembly.Candidate] {
        lock.lock(); defer { lock.unlock() }
        return items
    }
}
