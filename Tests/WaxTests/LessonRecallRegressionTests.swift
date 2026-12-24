import Foundation
import Testing
@testable import Wax
@testable import WaxBroker

/// Prompts from a blind A/B of Wax in Claude Code whose matching lesson sat in
/// the store but never reached the prompt hook. Each recall mirrors the hook's
/// probe (project scope, lesson/fact/decision/constraint/note, limit 8) and the
/// lesson must land in the 3 slots the hook renders.
///
/// The distractors stand in for what won those slots: locked rules, decisions
/// and notes stamped with the same project that share the prompt's ordinary
/// words but not its symbols or error strings.
@Suite
struct LessonRecallRegressionTests {
    static let hookSlots = 3

    @Test
    func moduleShadowingLessonBeatsProjectRulesThatShareItsWords() async throws {
        try await withLessonRecallStore { store in
            try await store.remember(
                "In rv, `public enum RVDomain {}` (and `enum RVPolicy {}`) shadows the module name. `RVDomain.SomeType` from another module looks for a nested type on that empty enum, not the module. Use a distinct type name (e.g. TypedRulePreview vs RulePreview) or a factory that does not mention the colliding identifier.",
                type: "lesson", project: "rv"
            )
            let hits = try await store.hookRecall(
                "In rv I'm adding code in the RVPolicy module that needs a type from the Domain module. I wrote `let p: RVDomain.RulePreview` and the compiler says RulePreview is not a member type of RVDomain, even though the type is public in that module. What's going on and how should I write it?",
                project: "rv"
            )
            #expect(hits.prefix(Self.hookSlots).contains { $0.contains("shadows the module name") }, "got \(hits)")
        }
    }

    @Test
    func unscopedModuleShadowingLessonReachesProjectRecall() async throws {
        try await withLessonRecallStore { store in
            try await store.remember(
                "In rv, the empty enum RVDomain shadows the module name. RVPolicy already has RulePreview (pin draft String), so RVDomain.RulePreview does not compile there. English compile adapters must use EnglishCompileResult.makePreview(sentence:draft:allowedToSave:) instead of naming RulePreview.",
                type: "lesson", project: nil
            )
            let hits = try await store.hookRecall(
                "In rv I'm adding code in the RVPolicy module that needs a type from the Domain module. I wrote `let p: RVDomain.RulePreview` and the compiler says RulePreview is not a member type of RVDomain, even though the type is public in that module. What's going on and how should I write it?",
                project: "rv"
            )
            #expect(hits.prefix(Self.hookSlots).contains { $0.contains("makePreview") }, "got \(hits)")
        }
    }

    @Test
    func pipe2LessonSurfacesForCloseOnExecPipeQuestion() async throws {
        try await withLessonRecallStore { store in
            try await store.remember(
                "On this RV tree, do not call pipe2 from Swift: the overlay marks it macOS 27-only while Package.swift deploys macOS 26. Use pipe() and F_SETFD FD_CLOEXEC. POSIX_SPAWN_CLOEXEC_DEFAULT is available and is the contained descriptor boundary.",
                type: "lesson", project: "rv", confidence: 0.9
            )
            let hits = try await store.hookRecall(
                "I need a pipe in rv Swift code where both ends are close-on-exec so they don't leak into spawned children. Should I just call pipe2 with O_CLOEXEC? Give me the approach you'd use in this repo.",
                project: "rv"
            )
            #expect(hits.prefix(Self.hookSlots).contains { $0.contains("do not call pipe2") }, "got \(hits)")
        }
    }

    @Test
    func rvdDownLessonSurfacesForQuotedStatusMessage() async throws {
        try await withLessonRecallStore { store in
            try await store.remember(
                "rvd \u{201C}frequently down\u{201D} is usually a 200\u{2013}500ms hello timeout labeled down, not a crash. KeepAlive false / idle-exit 300s is law. Extra maps timeout/skew to \u{201C}rvd is down\u{201D}. CLI hello 200ms loses on-demand spawn and launchd 10s min-runtime throttle.",
                type: "lesson", project: "rv"
            )
            let hits = try await store.hookRecall(
                "rv status keeps telling me 'rvd is down' a few times a day, then it's fine again. Is rvd crashing? What's the likely cause and what should I look at before changing anything?",
                project: "rv"
            )
            #expect(hits.prefix(Self.hookSlots).contains { $0.contains("hello timeout") }, "got \(hits)")
        }
    }

    @Test
    func unscopedSSHLessonReachesWaxProjectRecall() async throws {
        try await withLessonRecallStore { store in
            try await store.remember(
                "Lesson: on the home Mac, launchctl bootstrap gui/<uid> fails over SSH ('Domain does not support specified action') and legacy 'launchctl load' segfaults (exit 134) remotely. To start the Wax HTTP server remotely: spawn ~/.local/share/waxmcp/bin/start-wax-mcp-http.sh detached via python3 subprocess.Popen(start_new_session=True). The LaunchAgent ai.wax.mcp-http.plist is installed and takes over supervision at next login/reboot.",
                type: "lesson", project: nil
            )
            let hits = try await store.hookRecall(
                "I'm SSH'd into my home Mac and need to start the shared Wax MCP HTTP server (the LaunchAgent one) from the SSH session. launchctl isn't cooperating. What's the reliable way to start it from SSH?",
                project: "Wax"
            )
            #expect(hits.prefix(Self.hookSlots).contains { $0.contains("subprocess.Popen") }, "got \(hits)")
        }
    }

    @Test
    func unscopedNotesAndHandoffsStayOutOfProjectRecall() async throws {
        try await withLessonRecallStore { store in
            try await store.remember(
                "Claude Code session ended (other) while debugging the RVDomain RulePreview shadowing.",
                type: "handoff", project: nil, durability: "durable"
            )
            try await store.remember(
                "Scratch note: RVDomain RulePreview shadowing repro in a temp folder.",
                type: "note", project: nil, durability: "durable"
            )
            let hits = try await store.hookRecall(
                "Why does RVDomain.RulePreview fail to compile in RVPolicy?",
                project: "rv"
            )
            #expect(!hits.contains { $0.contains("session ended") }, "got \(hits)")
            #expect(!hits.contains { $0.contains("Scratch note") }, "got \(hits)")
        }
    }

    @Test
    func otherProjectsLessonsStayFenced() async throws {
        try await withLessonRecallStore { store in
            try await store.remember(
                "MetalANNS: RVDomain-style module shadowing also bit the MetalANNSCore enum; rename the enum.",
                type: "lesson", project: "MetalANNS"
            )
            let hits = try await store.hookRecall(
                "Why does RVDomain.RulePreview fail to compile in RVPolicy?",
                project: "rv"
            )
            #expect(!hits.contains { $0.contains("MetalANNSCore") }, "got \(hits)")
        }
    }
}

// MARK: - Fixture

private struct LessonRecallStore {
    let service: AgentBrokerService

    func remember(
        _ content: String,
        type: String,
        project: String?,
        confidence: Double? = nil,
        durability: String? = nil,
        locked: Bool = false
    ) async throws {
        var arguments: [String: AgentBrokerValue] = [
            "content": .string(content),
            "memory_type": .string(type),
        ]
        if let project {
            arguments["project"] = .string(project)
            arguments["repo"] = .string(project)
        }
        if let confidence { arguments["confidence"] = .double(confidence) }
        if let durability { arguments["durability"] = .string(durability) }
        if locked { arguments["locked"] = .bool(true) }
        let response = await service.handle(.init(command: "remember", arguments: arguments))
        #expect(response.ok == true, "remember failed: \(response.error ?? "nil")")
    }

    /// The prompt hook's recall probe (`MCPPromptPrefetch`): default mode,
    /// project scope, five memory types, limit 8. Returns result texts in order.
    func hookRecall(_ prompt: String, project: String) async throws -> [String] {
        let response = await service.handle(.init(
            command: "recall",
            arguments: [
                "query": .string(prompt),
                "limit": .from(8),
                "scope": .string("project"),
                "project": .string(project),
                "repo": .string(project),
                "memory_types": .array([
                    .string("lesson"), .string("fact"), .string("decision"),
                    .string("constraint"), .string("note"),
                ]),
            ]
        ))
        #expect(response.ok == true, "recall failed: \(response.error ?? "nil")")
        let payload = try #require(response.payload?.objectValue)
        return (payload["results"]?.arrayValue ?? []).compactMap { $0.objectValue?["text"]?.stringValue }
    }

    /// Project rules, decisions and notes that share each prompt's plain words
    /// (rv, type, module, public, Swift, pipe, status, Wax, server, start) but
    /// none of its symbols or error strings. Several are locked, as the live
    /// store's standing rules are.
    func seedDistractors() async throws {
        let rv: [(String, String, Bool)] = [
            ("rv access-control law: public only for Mac-app facing types; every other type in a module stays package or internal.", "constraint", true),
            ("Package visibility campaign on refactor/compose-host-ask-resolve: move rv module types from public to package where no other module needs them.", "decision", false),
            ("UnlockableDeny grill lock: RVDomain enum; matches(result:cwd:)->Bool stays a pure function in the domain module.", "note", false),
            ("Type-system review rv worktree-green-field-2b13: the module graph is Domain -> Policy -> Host; do not import Host from Domain.", "decision", false),
            ("What: 84bf10dd T1 second review APPROVE at 07185eb for the rv policy module type cleanup.", "note", false),
            ("2026-09-20 type-system pipeline run a282218e on rv main@4432a1f: Swift code compiles clean, all module tests green.", "note", false),
            ("Stale Wax frames for rv (do not follow): durable:1219 says the evaluate agent is in gui; it is not.", "constraint", true),
            ("rv is a Swift 6.3 macOS 26 Apple Silicon destructive-command guard; it spawns children under Seatbelt and keeps status in rvd.", "fact", false),
            ("SUPERSEDES stale kickoffs. rv now/next (2026-09-01): finish the status command, then the spawn pipeline for children.", "constraint", true),
            ("A goal prompt is a termination contract: in rv, stop when the stated check passes, and say what you would look at next.", "constraint", true),
            ("RV single-runtime Seatbelt wait: spawned children in rv must be waited on by the one runtime, never from Swift code in a second process.", "constraint", true),
            ("rv code review rule: every public type change in a module needs a changelog line and a test in this repo.", "constraint", true),
        ]
        for (text, type, locked) in rv {
            try await remember(
                text, type: type, project: "rv",
                durability: type == "note" ? "durable" : nil, locked: locked
            )
        }
        let wax: [(String, String, Bool)] = [
            ("Darwin NSHomeDirectory() ignores HOME, so Wax tests must inject an environment dictionary instead of setting HOME for the shared server.", "constraint", true),
            ("Wax operator paste lives in Resources/skills/public/wax-mcp; keep the MCP server instructions there, not in the README.", "constraint", true),
            ("Coding-agent Wax contract on this machine: start each task with the shared Wax MCP server's recall, and remember what you learn before you stop.", "decision", true),
            ("The shared Wax MCP HTTP server listens on port 3000 and serves /viewer when started with --transport http.", "fact", false),
            ("Wax MCP server start order: the first wax-mcp starts the shared broker and every later server reuses it.", "fact", false),
        ]
        for (text, type, locked) in wax {
            try await remember(text, type: type, project: "Wax", locked: locked)
        }
    }
}

private func withLessonRecallStore(
    _ body: (LessonRecallStore) async throws -> Void
) async throws {
    let rootURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("wax-lesson-recall-\(UUID().uuidString)", isDirectory: true)
    let storeURL = rootURL.appendingPathComponent("memory.wax")
    let sessionRootURL = rootURL.appendingPathComponent("sessions", isDirectory: true)
    try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: rootURL) }

    var config = OrchestratorConfig.default
    config.enableVectorSearch = false
    config.enableTextSearch = true
    config.rag.searchMode = .hybrid(alpha: 0.5)
    config.liveSetRewriteSchedule = .disabled

    let service = try await AgentBrokerService(
        storePath: storeURL.path,
        sessionRootPath: sessionRootURL.path,
        noEmbedder: true,
        embedderChoice: "auto",
        requireVector: false,
        orchestratorConfig: config
    )
    let store = LessonRecallStore(service: service)
    do {
        try await store.seedDistractors()
        try await body(store)
        try await service.close()
    } catch {
        try? await service.close()
        throw error
    }
}
