import Foundation
import Testing
@testable import Wax
@testable import WaxBroker
@testable import WaxCore
@testable import wax_cli

struct MCPPromptPrefetchTests {
    // MARK: - Query

    @Test func queryIgnoresShortPromptsAndSlashCommands() {
        #expect(PromptPrefetchQuery.make(from: "ok") == nil)
        #expect(PromptPrefetchQuery.make(from: "   yes please ") == nil)
        #expect(PromptPrefetchQuery.make(from: "/compact keep the broker notes") == nil)
        #expect(PromptPrefetchQuery.make(from: "  /clear") == nil)
        #expect(
            PromptPrefetchQuery.make(from: "Why does the broker socket move?")
                == "Why does the broker socket move?"
        )
    }

    @Test func queryCollapsesWhitespaceDropsPasteMarkersAndCaps() throws {
        let prompt = """
        Fix the   flaky test
        <pasted_content id="abc">
        swift test --filter Broker
        </pasted_content id="abc">
        """
        #expect(
            PromptPrefetchQuery.make(from: prompt)
                == "Fix the flaky test swift test --filter Broker"
        )
        let long = String(repeating: "memory ", count: 400)
        let query = try #require(PromptPrefetchQuery.make(from: long))
        #expect(query.count == PromptPrefetchQuery.maximumCharacters)
    }

    @Test func longPromptKeepsErrorStringsAndPathsPastTheCut() throws {
        let preamble = String(repeating: "the deploy went sideways again today ", count: 20)
        let prompt = preamble + """
        Here is the log:
        ssh: connect to host build-mini port 22: Connection refused
        at Tools/rvd/Sources/Daemon.swift:88 in RVDomain.start()
        """
        let query = try #require(PromptPrefetchQuery.make(from: prompt))
        #expect(query.count <= PromptPrefetchQuery.maximumCharacters)
        #expect(query.hasPrefix("the deploy went sideways"))
        for term in ["build-mini", "Tools/rvd/Sources/Daemon.swift:88", "RVDomain.start"] {
            #expect(query.contains(term), "missing \(term) in \(query)")
        }
    }

    // MARK: - Seen store

    @Test func seenKeyIgnoresCaseWhitespaceAndTruncationTail() {
        let base = "Keep hooks   read-only.\nNever open a session from prime."
        #expect(
            HookPrimeSeenStore.key(forText: base)
                == HookPrimeSeenStore.key(forText: "keep hooks read-only. never open a session from prime.")
        )
        let long = String(repeating: "a", count: 200)
        // Token truncation keeps a prefix; the key covers a shorter prefix.
        #expect(
            HookPrimeSeenStore.key(forText: long)
                == HookPrimeSeenStore.key(forText: String(long.prefix(120)))
        )
        #expect(HookPrimeSeenStore.key(forText: "one") != HookPrimeSeenStore.key(forText: "two"))
    }

    @Test func seenStoreReplaceAppendAndIsolateSessions() throws {
        try withRoot { root in
            let store = HookPrimeSeenStore(directory: root.appendingPathComponent("hook-prime"))
            store.replace(keys: ["a", "b"], storePath: "/s.wax", host: "claude", sessionID: "one")
            store.append(keys: ["b", "c"], storePath: "/s.wax", host: "claude", sessionID: "one")
            #expect(store.load(storePath: "/s.wax", host: "claude", sessionID: "one") == ["a", "b", "c"])
            // Other sessions, hosts, and stores do not share records.
            #expect(store.load(storePath: "/s.wax", host: "claude", sessionID: "two").isEmpty)
            #expect(store.load(storePath: "/s.wax", host: "codex", sessionID: "one").isEmpty)
            #expect(store.load(storePath: "/other.wax", host: "claude", sessionID: "one").isEmpty)
            // A new session start forgets what was injected before it.
            store.replace(keys: ["z"], storePath: "/s.wax", host: "claude", sessionID: "one")
            #expect(store.load(storePath: "/s.wax", host: "claude", sessionID: "one") == ["z"])
        }
    }

    @Test func seenStoreCapsKeysAndStoresNoMemoryText() throws {
        try withRoot { root in
            let store = HookPrimeSeenStore(directory: root.appendingPathComponent("hook-prime"))
            let text = "Secret-free but private project decision."
            let keys = (0..<(HookPrimeSeenStore.maxKeys + 10)).map { "k\($0)" } + [HookPrimeSeenStore.key(forText: text)]
            store.replace(keys: keys, storePath: "/s.wax", host: "claude", sessionID: "one")
            let loaded = store.load(storePath: "/s.wax", host: "claude", sessionID: "one")
            #expect(loaded.count == HookPrimeSeenStore.maxKeys)
            #expect(loaded.contains(HookPrimeSeenStore.key(forText: text)))
            #expect(!loaded.contains("k0"))
            let file = store.fileURL(storePath: "/s.wax", host: "claude", sessionID: "one")
            let raw = try String(contentsOf: file, encoding: .utf8)
            #expect(!raw.contains("project decision"))
        }
    }

    // MARK: - Prompt prefetch

    @Test func promptPrefetchRecallsWithThePromptAndAnswersUserPromptSubmit() throws {
        try withProject { root, project, configuration in
            let seen = Box<[AgentBrokerRequest]>([])
            let store = HookPrimeSeenStore(directory: root.appendingPathComponent("hook-prime"))
            let outcome = MCPPrimeRunner.runPromptPrefetch(
                MCPPrimeRunner.PromptRequest(
                    host: "claude",
                    cwd: root.path,
                    prompt: "How do we keep the broker socket path stable?",
                    sessionID: "chat-1",
                    format: .claude,
                    storePath: configuration.storePath,
                    noEmbedder: true,
                    embedderChoice: "minilm",
                    configuration: configuration,
                    seenStore: store,
                    probe: { request, _, _ in
                        seen.mutate { $0.append(request) }
                        return recallPayload(project: project, hits: [
                            ("Low relevance note about logging.", "note", 0.1),
                            ("Key the broker socket on one canonical store path.", "decision", 0.9),
                            ("Never start a broker from a hook.", "constraint", 0.5),
                            ("Fourth hit beyond the per-prompt cap.", "fact", 0.05),
                        ])
                    }
                )
            )
            #expect(outcome.exitCode == 0)
            #expect(outcome.stderr.isEmpty)

            // The project recall, plus the unscoped-lessons recall beside it.
            #expect(seen.value.count == 2)
            let request = try #require(seen.value.first { $0.arguments["scope"] == .string("project") })
            let unscoped = try #require(seen.value.first { $0.arguments["scope"] == .string("global") })
            #expect(unscoped.arguments["memory_types"] == .array([.string("lesson")]))
            #expect(request.command == "recall")
            #expect(request.arguments["query"] == .string("How do we keep the broker socket path stable?"))
            #expect(request.arguments["mode"] == nil)
            #expect(request.arguments["scope"] == .string("project"))

            let raw = try JSONSerialization.jsonObject(with: Data(outcome.stdout.utf8))
            let object = try #require(raw as? [String: Any])
            let hook = try #require(object["hookSpecificOutput"] as? [String: Any])
            #expect(hook["hookEventName"] as? String == "UserPromptSubmit")
            let context = try #require(hook["additionalContext"] as? String)
            #expect(context.hasPrefix(MCPPrimeAssembly.trustHeader))
            #expect(context.contains("canonical store path"))
            // Recall's other hits share at most one word with the prompt:
            // the gate keeps them out rather than fill the slots.
            #expect(!context.contains("Never start a broker"))
            #expect(!context.contains("Low relevance note"))
            #expect(!context.contains("Fourth hit"))
            #expect(outcome.injectedTexts == ["Key the broker socket on one canonical store path."])

            let recorded = store.load(storePath: configuration.storePath, host: "claude", sessionID: "chat-1")
            #expect(recorded.contains(HookPrimeSeenStore.key(forText: "Key the broker socket on one canonical store path.")))
            #expect(!recorded.contains(HookPrimeSeenStore.key(forText: "Never start a broker from a hook.")))
        }
    }

    @Test func promptPrefetchSkipsLinesAlreadyInjectedThisSession() throws {
        try withProject { root, project, configuration in
            let store = HookPrimeSeenStore(directory: root.appendingPathComponent("hook-prime"))
            let hits: [(String, String, Double)] = [
                ("Key the broker socket on one canonical store path.", "decision", 0.9),
                ("Never start a broker from a hook.", "constraint", 0.5),
            ]
            func prefetch(_ prompt: String) -> MCPPrimeOutcome {
                MCPPrimeRunner.runPromptPrefetch(
                    MCPPrimeRunner.PromptRequest(
                        host: "claude",
                        cwd: root.path,
                        prompt: prompt,
                        sessionID: "chat-2",
                        format: .claude,
                        storePath: configuration.storePath,
                        noEmbedder: true,
                        embedderChoice: "minilm",
                        configuration: configuration,
                        seenStore: store,
                        probe: { _, _, _ in recallPayload(project: project, hits: hits) }
                    )
                )
            }
            let first = prefetch("Where does the broker socket live?")
            #expect(first.stdout.contains("canonical store path"))
            #expect(!first.stdout.contains("Never start a broker"))
            // A prompt about hooks brings in the hook constraint, but not the
            // socket decision a second time.
            let second = prefetch("Can a broker start from hooks? Keep the socket stable.")
            #expect(second.stdout.contains("Never start a broker"))
            #expect(!second.stdout.contains("canonical store path"))
            // Both already in context: nothing new, so nothing printed.
            let third = prefetch("So the broker socket and hook start rules both still hold?")
            #expect(third.exitCode == 0)
            #expect(third.stdout.isEmpty)
            #expect(third.injectedTexts.isEmpty)
        }
    }

    @Test func sessionPrimeSeedsTheSeenRecordForPromptPrefetch() throws {
        try withProject { root, project, configuration in
            let store = HookPrimeSeenStore(directory: root.appendingPathComponent("hook-prime"))
            let primed = MCPPrimeRunner.run(
                MCPPrimeRunner.Request(
                    host: "claude",
                    cwd: root.path,
                    includePerson: false,
                    format: .claude,
                    timeoutSeconds: 1.5,
                    storePath: configuration.storePath,
                    noEmbedder: true,
                    embedderChoice: "minilm",
                    configuration: configuration,
                    probe: { request, _, _ in
                        if request.command == "recall" {
                            return recallPayload(project: project, hits: [
                                ("Never start a broker from a hook.", "constraint", 0.5),
                            ])
                        }
                        return AgentBrokerResponse.success(payload: .object(["found": .bool(false)]))
                    },
                    hookEventName: "SessionStart",
                    seenSessionID: "chat-3",
                    seenStore: store
                )
            )
            #expect(primed.stdout.contains("Never start a broker"))
            #expect(primed.injectedTexts == ["Never start a broker from a hook."])

            let outcome = MCPPrimeRunner.runPromptPrefetch(
                MCPPrimeRunner.PromptRequest(
                    host: "claude",
                    cwd: root.path,
                    prompt: "Can the hook start the broker itself?",
                    sessionID: "chat-3",
                    format: .claude,
                    storePath: configuration.storePath,
                    noEmbedder: true,
                    embedderChoice: "minilm",
                    configuration: configuration,
                    seenStore: store,
                    probe: { _, _, _ in
                        recallPayload(project: project, hits: [
                            ("Never start a broker from a hook.", "constraint", 0.8),
                            ("A hook may probe the broker socket but never start it.", "lesson", 0.4),
                        ])
                    }
                )
            )
            #expect(!outcome.stdout.contains("Never start a broker"))
            #expect(outcome.stdout.contains("may probe the broker socket"))
        }
    }

    @Test func promptPrefetchIsSilentOnFailureMissOrNoTopic() throws {
        try withProject { root, project, configuration in
            let store = HookPrimeSeenStore(directory: root.appendingPathComponent("hook-prime"))
            let calls = Box(0)
            func prefetch(
                _ prompt: String,
                cwd: String? = nil,
                probe: @escaping @Sendable (AgentBrokerRequest, AgentBrokerConfiguration, TimeInterval) throws -> AgentBrokerResponse?
            ) -> MCPPrimeOutcome {
                MCPPrimeRunner.runPromptPrefetch(
                    MCPPrimeRunner.PromptRequest(
                        host: "claude",
                        cwd: cwd ?? root.path,
                        prompt: prompt,
                        sessionID: "chat-4",
                        format: .claude,
                        storePath: configuration.storePath,
                        noEmbedder: true,
                        embedderChoice: "minilm",
                        configuration: configuration,
                        seenStore: store,
                        probe: probe
                    )
                )
            }
            let thrown = prefetch("Why did the broker restart?") { _, _, _ in throw PrefetchProbeError() }
            #expect(thrown.stdout.isEmpty)
            let noAnswer = prefetch("Why did the broker restart?") { _, _, _ in nil }
            #expect(noAnswer.stdout.isEmpty)
            let refused = prefetch("Why did the broker restart?") { _, _, _ in
                AgentBrokerResponse.failure(message: "recall exploded")
            }
            #expect(refused.stdout.isEmpty)
            let empty = prefetch("Why did the broker restart?") { _, _, _ in
                recallPayload(project: project, hits: [])
            }
            #expect(empty.stdout.isEmpty)
            let miss = prefetch("Why did the broker restart?") { _, _, _ in
                AgentBrokerResponse.success(payload: .object([
                    "project_miss": .bool(true),
                    "results": .array([]),
                ]))
            }
            #expect(miss.stdout.isEmpty)
            // No topic and no project: the broker is never asked.
            let short = prefetch("ok") { _, _, _ in
                calls.mutate { $0 += 1 }
                return nil
            }
            #expect(short.stdout.isEmpty)
            let unresolved = prefetch("Why did the broker restart?", cwd: "") { _, _, _ in
                calls.mutate { $0 += 1 }
                return nil
            }
            #expect(unresolved.stdout.isEmpty)
            #expect(calls.value == 0)
        }
    }

    @Test func runHookRoutesPromptSubmitToPromptPrefetch() {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-run-hook-prompt-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let data = Data("""
        {"hook_event_name":"UserPromptSubmit","session_id":"chat-5","cwd":"\(root.path)","prompt":"Why did the broker restart?"}
        """.utf8)
        let event = HostHookStdinParser.parse(data)
        #expect(event.prompt == "Why did the broker restart?")
        #expect(event.isPromptSubmit)

        // Broker down: a per-prompt hook stays silent instead of repeating
        // the failure line on every turn.
        let outcome = MCPRunHookRunner.run(
            host: "claude",
            role: "prime",
            stdin: data,
            storePath: root.appendingPathComponent("missing.wax").path,
            noEmbedder: true
        )
        #expect(outcome.exitCode == 0)
        #expect(outcome.stderr.isEmpty)
        #expect(outcome.stdout.isEmpty)
    }

    // MARK: - Hook timeouts

    @Test func wiredTimeoutsOutlastTheProbeDeadlines() throws {
        let entries = try HostHookInstaller.desiredEntries(
            host: .claude,
            wrapperPath: "/usr/local/bin/wax-cli",
            policy: HostHookInstallPolicy(enablePromptPrefetch: true)
        )
        let start = try #require(entries.first { $0.eventName == "SessionStart" })
        let prompt = try #require(entries.first { $0.eventName == "UserPromptSubmit" })
        let startTimeout = try #require(start.timeoutSeconds)
        let promptTimeout = try #require(prompt.timeoutSeconds)
        // Hosts discard a timed-out hook's output, so the host timeout must
        // exceed the prime's own probe deadline.
        #expect(TimeInterval(startTimeout) > MCPPrimeRunner.defaultTimeoutSeconds)
        #expect(TimeInterval(promptTimeout) > MCPPrimeRunner.promptPrefetchTimeoutSeconds)
        #expect(promptTimeout < startTimeout)
    }

    @Test func rewireRaisesShortTimeoutsAndKeepsLongerOnes() throws {
        try withRoot { root in
            let wrapper = root.appendingPathComponent("wax-cli")
            let config = root.appendingPathComponent("settings.json")
            let document = """
            {
              "hooks": {
                "SessionStart": [
                  { "hooks": [ { "type": "command", "command": "/old/wax-cli mcp run-hook --host claude --role prime --wax-hook 1", "timeout": 2 } ] }
                ],
                "UserPromptSubmit": [
                  { "hooks": [ { "type": "command", "command": "/old/wax-cli mcp run-hook --host claude --role prime --wax-hook 1", "timeout": 30 } ] }
                ]
              }
            }
            """
            try Data(document.utf8).write(to: config)
            _ = try HostHookInstaller.install(
                targets: [HostHookTarget(host: .claude, configURL: config, wrapperPath: wrapper.path)],
                dryRun: false,
                policy: HostHookInstallPolicy(enablePromptPrefetch: true)
            )
            let parsed = try HostHookJSON.parse(Data(contentsOf: config))
            func timeout(_ event: String) -> String? {
                parsed.value(forKey: "hooks")?.value(forKey: event)?.arrayValue?.first?
                    .value(forKey: "hooks")?.arrayValue?.first?
                    .value(forKey: "timeout")?.numberLexeme
            }
            #expect(timeout("SessionStart") == String(HostHookInstallPolicy.primeTimeoutSeconds))
            #expect(timeout("UserPromptSubmit") == "30")
        }
    }

    // MARK: - Helpers

    private func withRoot(_ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-prompt-prefetch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root)
    }

    private func withProject(_ body: (URL, String, AgentBrokerConfiguration) throws -> Void) throws {
        try withRoot { root in
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent(".git", isDirectory: true),
                withIntermediateDirectories: true
            )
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
}

private func recallPayload(project: String, hits: [(String, String, Double)]) -> AgentBrokerResponse {
    AgentBrokerResponse.success(
        payload: .object([
            "project_miss": .bool(false),
            "project": .string(project),
            "repo": .string(project),
            "results": .array(hits.map { text, type, score in
                .object([
                    "text": .string(text),
                    "memory_type": .string(type),
                    "project": .string(project),
                    "score": .double(score),
                    // A day old: inside the gate's age line.
                    "created_at_ms": .int(Int64(Date().timeIntervalSince1970 * 1000) - 86_400_000),
                ])
            }),
        ])
    )
}

private struct PrefetchProbeError: Error {}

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
