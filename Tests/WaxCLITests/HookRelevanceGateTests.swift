import Foundation
import Testing
@testable import Wax
@testable import WaxBroker
@testable import WaxCore
@testable import wax_cli

/// Hook primes inject only what matches the session's topic, never repeat a
/// memory within a session, and keep capture boilerplate and other sessions'
/// working memory out.
struct HookRelevanceGateTests {
    private static let dayMs: Int64 = 86_400_000
    private static let nowMs: Int64 = 1_800_000_000_000

    // MARK: - Session start

    @Test func gatedSessionStartWithoutATopicInjectsOnlyLockedMemory() throws {
        try withProject { root, project, configuration in
            let outcome = sessionPrime(root: root, configuration: configuration, sessionID: "s-1") { request in
                switch request.command {
                case "handoff_latest":
                    return AgentBrokerResponse.success(payload: .object(["found": .bool(false)]))
                case "recall" where request.arguments["scope"] == .string("global"):
                    return Self.recall(project: nil, hits: [
                        Self.hit("Prefers short replies.", type: "user_preference", project: nil, durability: "locked"),
                        Self.hit("implementor: grok-build", type: "user_preference", project: nil),
                    ])
                default:
                    return Self.recall(project: project, hits: [
                        Self.hit("Never push to main.", type: "constraint", project: project, durability: "locked"),
                        Self.hit("Swift type-system job: finish the AGENTS rewrite first.", type: "constraint", project: project),
                        Self.hit("Claude Code session ended (other). Captured automatically by Wax hooks.", type: "note", project: project),
                    ])
                }
            }
            #expect(outcome.stdout.contains("Never push to main."))
            #expect(outcome.stdout.contains("Prefers short replies."))
            // Unlocked preferences wait for a prompt that matches them.
            #expect(!outcome.stdout.contains("grok-build"))
            #expect(!outcome.stdout.contains("AGENTS rewrite"))
            #expect(!outcome.stdout.contains("Captured automatically"))
        }
    }

    @Test func gatedSessionStartUsesTheHandoffAsItsTopic() throws {
        try withProject { root, project, configuration in
            let recallQueries = Box<[String]>([])
            let outcome = sessionPrime(root: root, configuration: configuration, sessionID: "s-2") { request in
                switch request.command {
                case "handoff_latest":
                    return AgentBrokerResponse.success(payload: .object([
                        "found": .bool(true),
                        "content": .string("Was fixing broker lock timeouts in BrokerHandoff; tests pending."),
                        "project": .string(project),
                    ]))
                default:
                    if case .string(let query)? = request.arguments["query"] {
                        recallQueries.mutate { $0.append(query) }
                    }
                    return Self.recall(project: project, hits: [
                        Self.hit("BrokerHandoff never stops a newer broker.", type: "lesson", project: project),
                        Self.hit("Release notes move from Unreleased into the version section.", type: "decision", project: project),
                        Self.hit("Broker lock step 2 of 4 done.", type: "note", project: project, durability: "working"),
                    ])
                }
            }
            #expect(outcome.stdout.contains("BrokerHandoff never stops a newer broker."))
            #expect(!outcome.stdout.contains("Release notes"))
            #expect(!outcome.stdout.contains("step 2 of 4"))
            // The project recall asks about the handoff, not a fixed phrase.
            #expect(recallQueries.value.first?.contains("broker lock timeouts") == true)
        }
    }

    @Test func gatedSessionStartFlagsOldMemoriesAndDropsWeakOldOnes() throws {
        try withProject { root, project, configuration in
            let outcome = sessionPrime(root: root, configuration: configuration, sessionID: "s-3") { request in
                switch request.command {
                case "handoff_latest":
                    return AgentBrokerResponse.success(payload: .object([
                        "found": .bool(true),
                        "content": .string("Tuning VectorIndex norm cache and mmap reads."),
                        "project": .string(project),
                    ]))
                default:
                    return Self.recall(project: project, hits: [
                        Self.hit("VectorIndex keeps a norm cache beside the mmap path.", type: "fact", project: project, ageDays: 110),
                        Self.hit("Norm reads are slow.", type: "fact", project: project, ageDays: 90),
                    ])
                }
            }
            #expect(outcome.stdout.contains("VectorIndex keeps a norm cache"))
            #expect(outcome.stdout.contains("old, verify against the code"))
            #expect(!outcome.stdout.contains("Norm reads are slow"))
        }
    }

    @Test func gatedSessionStartIgnoresAutoCapturedHandoffs() throws {
        try withProject { root, project, configuration in
            let outcome = sessionPrime(root: root, configuration: configuration, sessionID: "s-cap") { request in
                switch request.command {
                case "handoff_latest":
                    return AgentBrokerResponse.success(payload: .object([
                        "found": .bool(true),
                        "content": .string("Claude Code session ended (other). Captured automatically by Wax hooks.\nCommands run: `git fetch origin hook-stress`"),
                        "project": .string(project),
                    ]))
                case "recall" where request.arguments["scope"] == .string("global"):
                    return Self.recall(project: nil, hits: [])
                default:
                    return Self.recall(project: project, hits: [
                        Self.hit("Hook stress run: git fetch of the stress branch took 4s.", type: "fact", project: project),
                    ])
                }
            }
            #expect(!outcome.stdout.contains("Captured automatically"))
            #expect(!outcome.stdout.contains("Hook stress run"))
        }
    }

    @Test func gatedSessionStartKeepsStandingEnvironmentLessonsForTheRepo() throws {
        try withProject { root, project, configuration in
            let outcome = sessionPrime(root: root, configuration: configuration, sessionID: "s-env") { request in
                switch request.command {
                case "handoff_latest":
                    return AgentBrokerResponse.success(payload: .object(["found": .bool(false)]))
                case "recall" where request.arguments["scope"] == .string("global"):
                    return Self.recall(project: nil, hits: [])
                case "recall" where request.arguments["query"] == .string(HookInjectionGate.standingLessonQuery):
                    return Self.recall(project: project, hits: [
                        Self.hit("TSan is unavailable on this machine.", type: "lesson", project: project, ageDays: 110),
                        Self.hit("SSH to the build host doesn't work from the sandbox.", type: "lesson", project: nil),
                        Self.hit("The release job fails without a version bump.", type: "lesson", project: project, durability: "working"),
                        Self.hit("Norm cache lives beside the mmap path.", type: "fact", project: project),
                        Self.hit("Apple fm CLI is missing on this Mac before macOS 27.", type: "fact", project: project),
                        Self.hit("Wax PRs #181-#186 squash-merged; the macOS gate was blocked until then.", type: "lesson", project: project),
                        Self.hit("Metal shader cache fails to load on this machine after an Xcode update.", type: "lesson", project: project, capture: "llm"),
                    ])
                default:
                    return Self.recall(project: project, hits: [])
                }
            }
            #expect(outcome.stdout.contains("TSan is unavailable on this machine."))
            // An environment lesson is about the machine, not the code: no
            // "verify against the code" mark to hedge on.
            #expect(!outcome.stdout.contains("verify against the code"))
            #expect(!outcome.stdout.contains("PRs #181"))
            #expect(!outcome.stdout.contains("shader cache"))
            // Unscoped and working memories wait for a topic match.
            #expect(!outcome.stdout.contains("SSH to the build host"))
            #expect(!outcome.stdout.contains("version bump"))
            #expect(!outcome.stdout.contains("Norm cache"))
            // Facts describe state that changes; only lessons are standing.
            #expect(!outcome.stdout.contains("fm CLI"))
        }
    }

    @Test func gatedSessionStartOutsideARepoInjectsOnlyThePersonLane() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-hook-norepo-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let configuration = AgentBrokerConfiguration(
            brokerExecutablePath: "/usr/bin/true",
            storePath: root.appendingPathComponent("store.wax").path,
            sessionRootPath: root.appendingPathComponent("sessions").path,
            socketPath: root.appendingPathComponent("missing.sock").path,
            embedderChoice: "minilm",
            noEmbedder: true,
            requireVector: false,
            embedderTuning: CommandLineEmbedderRuntimeTuning()
        )
        let commands = Box<[String]>([])
        let outcome = sessionPrime(root: root, configuration: configuration, sessionID: "s-norepo") { request in
            let scope = request.arguments["scope"]?.stringValue ?? "-"
            commands.mutate { $0.append("\(request.command):\(scope)") }
            switch request.command {
            case "recall" where request.arguments["scope"] == .string("global"):
                return Self.recall(project: nil, hits: [
                    Self.hit("Prefers short replies.", type: "user_preference", project: nil, durability: "locked"),
                ])
            case "handoff_latest":
                return AgentBrokerResponse.success(payload: .object([
                    "found": .bool(true),
                    "content": .string("Was tuning rvd pipe2 handling."),
                ]))
            default:
                return Self.recall(project: nil, results: [
                    Self.hit("rvd pipe2 handling: close both ends on exec.", type: "lesson", project: "rv"),
                    Self.hit("Swift type-system job: finish the AGENTS rewrite first.", type: "constraint", project: "other"),
                ])
            }
        }
        #expect(outcome.stdout.contains("Prefers short replies."))
        #expect(!outcome.stdout.contains("pipe2"))
        #expect(!outcome.stdout.contains("AGENTS rewrite"))
        #expect(commands.value == ["recall:global"])
    }

    @Test func resumeDoesNotRepeatWhatTheSessionAlreadyHas() throws {
        try withProject { root, project, configuration in
            let store = HookPrimeSeenStore(directory: root.appendingPathComponent("hook-prime"))
            let probe: @Sendable (AgentBrokerRequest) -> AgentBrokerResponse? = { request in
                switch request.command {
                case "handoff_latest":
                    return AgentBrokerResponse.success(payload: .object(["found": .bool(false)]))
                case "recall" where request.arguments["scope"] == .string("global"):
                    return Self.recall(project: nil, hits: [
                        Self.hit("Prefers short replies.", type: "user_preference", project: nil, durability: "locked"),
                    ])
                default:
                    return Self.recall(project: project, hits: [
                        Self.hit("Never push to main.", type: "constraint", project: project, durability: "locked", id: "durable:9"),
                    ])
                }
            }
            let startup = sessionPrime(root: root, configuration: configuration, sessionID: "s-4", source: "startup", store: store, probe: probe)
            #expect(startup.stdout.contains("Never push to main."))
            #expect(startup.stdout.contains("Prefers short replies."))

            let resumed = sessionPrime(root: root, configuration: configuration, sessionID: "s-4", source: "resume", store: store, probe: probe)
            #expect(!resumed.stdout.contains("Never push to main."))
            #expect(!resumed.stdout.contains("Prefers short replies."))

            // A clear or compaction drops earlier context, so the lines may come back.
            let compacted = sessionPrime(root: root, configuration: configuration, sessionID: "s-4", source: "compact", store: store, probe: probe)
            #expect(compacted.stdout.contains("Never push to main."))
        }
    }

    @Test func sessionStartSourceChoosesTheSeenMode() {
        #expect(HookPrimeSeenMode.forSessionStart(source: "resume") == .merge)
        #expect(HookPrimeSeenMode.forSessionStart(source: " Resume ") == .merge)
        #expect(HookPrimeSeenMode.forSessionStart(source: "startup") == .replace)
        #expect(HookPrimeSeenMode.forSessionStart(source: "clear") == .replace)
        #expect(HookPrimeSeenMode.forSessionStart(source: "compact") == .replace)
        #expect(HookPrimeSeenMode.forSessionStart(source: "") == .replace)

        let event = HostHookStdinParser.parse(Data("""
        {"hook_event_name":"SessionStart","session_id":"s","cwd":"/tmp","source":"resume"}
        """.utf8))
        #expect(event.source == "resume")
    }

    // MARK: - Prompt prefetch

    @Test func promptPrefetchStaysSilentWhenNothingMatchesThePrompt() throws {
        try withProject { root, project, configuration in
            let outcome = promptPrefetch(
                root: root,
                configuration: configuration,
                prompt: "Why does the viewer page show an empty list after upgrading?"
            ) { _ in
                Self.recall(project: project, hits: [
                    Self.hit("implementor: grok-build", type: "constraint", project: project),
                    Self.hit("Bettina's primary code editor is Sublime Text.", type: "fact", project: project),
                    Self.hit("Claude Code context compacted. Captured automatically by Wax hooks.", type: "note", project: project),
                ])
            }
            #expect(outcome.stdout.isEmpty)
            #expect(outcome.injectedTexts.isEmpty)
        }
    }

    @Test func promptPrefetchBringsPreferencesThatMatchThePrompt() throws {
        try withProject { root, project, configuration in
            let types = Box<[String]>([])
            let outcome = promptPrefetch(
                root: root,
                configuration: configuration,
                prompt: "Which Grok thinking tier should the Pi subagent use for reviews?"
            ) { request in
                if request.arguments["scope"] == .string("project"),
                   case .array(let values)? = request.arguments["memory_types"] {
                    types.mutate { $0 = values.compactMap(\.stringValue) }
                }
                return Self.recall(project: project, results: [
                    Self.hit("Pi subagent Grok thinking tiers: high for reviews, low for edits.", type: "user_preference", project: nil),
                    Self.hit("Prefers short replies.", type: "user_preference", project: nil),
                ])
            }
            #expect(types.value.contains("user_preference"))
            #expect(outcome.stdout.contains("Grok thinking tiers"))
            #expect(!outcome.stdout.contains("short replies"))
        }
    }

    @Test func promptPrefetchAddsUnscopedLessonsThatMatchThePrompt() throws {
        try withProject { root, project, configuration in
            let outcome = promptPrefetch(
                root: root,
                configuration: configuration,
                prompt: "Over SSH, how do I start the HTTP LaunchAgent? launchctl bootstrap keeps failing."
            ) { request in
                if request.arguments["scope"] == .string("global") {
                    return Self.recall(project: nil, results: [
                        Self.hit("launchctl bootstrap gui/<uid> fails over SSH on this Mac; spawn the start script detached instead.", type: "lesson", project: nil, ageDays: 90),
                        Self.hit("Other repo: launchctl bootstrap order for rvd.", type: "lesson", project: "rv"),
                    ])
                }
                return Self.recall(project: project, results: [
                    Self.hit("HTTP server listens on 127.0.0.1:3000.", type: "fact", project: project),
                ])
            }
            #expect(outcome.stdout.contains("spawn the start script detached"))
            #expect(!outcome.stdout.contains("verify against the code"))
            #expect(!outcome.stdout.contains("rvd"))
        }
    }

    @Test func promptPrefetchRanksByRelevanceAndDedupesById() throws {
        try withProject { root, project, configuration in
            let store = HookPrimeSeenStore(directory: root.appendingPathComponent("hook-prime"))
            let hits: [AgentBrokerValue] = [
                Self.hit("The run-hook prime reads the prompt field.", type: "fact", project: project, score: 0.9, id: "durable:1"),
                Self.hit("MCPRunHookRunner routes UserPromptSubmit to the prompt prefetch.", type: "lesson", project: project, score: 0.2, id: "durable:2"),
                // The same memory reworded by a supersede keeps its id.
                Self.hit("MCPRunHookRunner sends UserPromptSubmit to prefetch.", type: "lesson", project: project, score: 0.1, id: "durable:2"),
            ]
            let first = promptPrefetch(
                root: root,
                configuration: configuration,
                prompt: "Where does MCPRunHookRunner handle the UserPromptSubmit prompt?",
                store: store
            ) { _ in Self.recall(project: project, results: hits) }
            #expect(first.injectedTexts.first == "MCPRunHookRunner routes UserPromptSubmit to the prompt prefetch.")
            #expect(first.injectedTexts.filter { $0.contains("MCPRunHookRunner") }.count == 1)

            let again = promptPrefetch(
                root: root,
                configuration: configuration,
                prompt: "And MCPRunHookRunner again, for UserPromptSubmit?",
                store: store
            ) { _ in Self.recall(project: project, results: hits) }
            #expect(!again.stdout.contains("MCPRunHookRunner"))
        }
    }

    @Test func promptPrefetchReportsGateDropsInOperatorJSON() throws {
        try withProject { root, project, configuration in
            let outcome = promptPrefetch(
                root: root,
                configuration: configuration,
                prompt: "How does BrokerHandoff pick which broker to stop?",
                format: .json
            ) { _ in
                Self.recall(project: project, hits: [
                    Self.hit("BrokerHandoff stops only outdated brokers.", type: "lesson", project: project),
                    Self.hit("Unrelated release checklist item.", type: "note", project: project),
                ])
            }
            let raw = try JSONSerialization.jsonObject(with: Data(outcome.stdout.utf8))
            let object = try #require(raw as? [String: Any])
            let dropped = try #require(object["gate_dropped"] as? [String: Any])
            #expect(dropped["irrelevant"] as? Int == 1)
        }
    }

    // MARK: - Helpers

    private func sessionPrime(
        root: URL,
        configuration: AgentBrokerConfiguration,
        sessionID: String,
        source: String = "startup",
        store: HookPrimeSeenStore? = nil,
        probe: @escaping @Sendable (AgentBrokerRequest) -> AgentBrokerResponse?
    ) -> MCPPrimeOutcome {
        MCPPrimeRunner.run(
            MCPPrimeRunner.Request(
                host: "claude",
                cwd: root.path,
                includePerson: true,
                format: .claude,
                timeoutSeconds: 1.5,
                storePath: configuration.storePath,
                noEmbedder: true,
                embedderChoice: "minilm",
                configuration: configuration,
                probe: { request, _, _ in probe(request) },
                hookEventName: "SessionStart",
                seenSessionID: sessionID,
                seenStore: store ?? HookPrimeSeenStore(directory: root.appendingPathComponent("hook-prime")),
                relevanceGate: true,
                seenMode: HookPrimeSeenMode.forSessionStart(source: source),
                nowMs: Self.nowMs
            )
        )
    }

    private func promptPrefetch(
        root: URL,
        configuration: AgentBrokerConfiguration,
        prompt: String,
        format: MCPPrimeAssembly.Format = .claude,
        store: HookPrimeSeenStore? = nil,
        probe: @escaping @Sendable (AgentBrokerRequest) -> AgentBrokerResponse?
    ) -> MCPPrimeOutcome {
        MCPPrimeRunner.runPromptPrefetch(
            MCPPrimeRunner.PromptRequest(
                host: "claude",
                cwd: root.path,
                prompt: prompt,
                sessionID: "p-1",
                format: format,
                storePath: configuration.storePath,
                noEmbedder: true,
                embedderChoice: "minilm",
                configuration: configuration,
                seenStore: store ?? HookPrimeSeenStore(directory: root.appendingPathComponent("hook-prime")),
                probe: { request, _, _ in probe(request) },
                nowMs: Self.nowMs
            )
        )
    }

    private static func hit(
        _ text: String,
        type: String,
        project: String?,
        score: Double = 0.5,
        ageDays: Int64 = 2,
        durability: String = "durable",
        id: String? = nil,
        capture: String? = nil
    ) -> AgentBrokerValue {
        var object: [String: AgentBrokerValue] = [
            "text": .string(text),
            "memory_type": .string(type),
            "score": .double(score),
            "created_at_ms": .int(nowMs - ageDays * dayMs),
            "durability": .string(durability),
        ]
        if let project {
            object["project"] = .string(project)
        }
        if let id {
            object["id"] = .string(id)
        }
        if let capture {
            object["capture"] = .string(capture)
        }
        return .object(object)
    }

    private static func recall(project: String?, hits: [AgentBrokerValue]) -> AgentBrokerResponse {
        recall(project: project, results: hits)
    }

    private static func recall(project: String?, results: [AgentBrokerValue]) -> AgentBrokerResponse {
        var payload: [String: AgentBrokerValue] = [
            "project_miss": .bool(false),
            "results": .array(results),
        ]
        if let project {
            payload["project"] = .string(project)
            payload["repo"] = .string(project)
        }
        return AgentBrokerResponse.success(payload: .object(payload))
    }

    private func withProject(_ body: (URL, String, AgentBrokerConfiguration) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-hook-gate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent(".git", isDirectory: true),
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let configuration = AgentBrokerConfiguration(
            brokerExecutablePath: "/usr/bin/true",
            storePath: root.appendingPathComponent("store.wax").path,
            sessionRootPath: root.appendingPathComponent("sessions").path,
            socketPath: root.appendingPathComponent("missing.sock").path,
            embedderChoice: "minilm",
            noEmbedder: true,
            requireVector: false,
            embedderTuning: CommandLineEmbedderRuntimeTuning()
        )
        try body(root, root.lastPathComponent, configuration)
    }
}

private final class Box<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value
    init(_ value: Value) { storage = value }
    var value: Value {
        lock.lock(); defer { lock.unlock() }; return storage
    }
    func mutate(_ body: (inout Value) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        body(&storage)
    }
}
