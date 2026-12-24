import Foundation
import Testing
@testable import Wax
@testable import WaxBroker

private let dayMs: Int64 = 86_400_000
private let nowMs: Int64 = 1_800_000_000_000

private func gateCandidate(
    _ text: String,
    type: String = "lesson",
    durability: String? = "durable",
    ageDays: Int64 = 3,
    files: [String] = []
) -> HookInjectionGate.Candidate {
    HookInjectionGate.Candidate(
        text: text,
        memoryType: type,
        durability: durability,
        createdAtMs: nowMs - ageDays * dayMs,
        files: files
    )
}

private func verdict(
    _ candidate: HookInjectionGate.Candidate,
    prompt: String,
    ignoring: [String?] = ["Wax"]
) -> HookInjectionGate.Verdict {
    HookInjectionGate.evaluate(
        candidate,
        topic: HookInjectionGate.Topic(text: prompt, ignoring: ignoring),
        nowMs: nowMs
    )
}

@Test
func hookGateKeepsMemoriesThatShareTopicWords() {
    let result = verdict(
        gateCandidate("Key the broker socket on one canonical store path."),
        prompt: "How do we keep the broker socket path stable?"
    )
    #expect(result.isKept)
}

@Test
func hookGateDropsMemoriesThatShareOneOrdinaryWord() {
    let result = verdict(
        gateCandidate("Never start a broker from a hook."),
        prompt: "How do we keep the broker socket path stable?"
    )
    #expect(result == .drop(.irrelevant))
}

@Test
func hookGateDropsMemoriesThatShareOnlyStopwordsOrTheProjectName() {
    // "implementor: grok-build" style preferences and job constraints were
    // injected into dozens of unrelated sessions.
    let result = verdict(
        gateCandidate("Wax job: rewrite the AGENTS file for the design pass; do not touch the code.", type: "constraint"),
        prompt: "Why does Wax recall miss the pipe lesson when I paste an error?"
    )
    #expect(result == .drop(.irrelevant))
}

@Test
func hookGateMatchesIdentifiersPathsAndQuotedErrorsOnTheirOwn() {
    // One strong token is enough: identifiers, file names and quoted errors
    // are specific in a way ordinary words are not.
    #expect(verdict(
        gateCandidate("MCPPrimeAssembly ranks constraints first."),
        prompt: "What does MCPPrimeAssembly do with notes?"
    ).isKept)
    #expect(verdict(
        gateCandidate("Prime timeouts live in HostHookInstaller.swift."),
        prompt: "Look at Sources/WaxCLI/HostHookInstaller.swift please"
    ).isKept)
    #expect(verdict(
        gateCandidate("pipe2 is missing on Darwin; use pipe plus fcntl."),
        prompt: "Build fails on macOS around pipe2"
    ).isKept)
    #expect(verdict(
        gateCandidate("If you see \"Lock unavailable\" an old broker still holds the store."),
        prompt: "wax-mcp says \"Lock unavailable\" again"
    ).isKept)
    #expect(verdict(
        gateCandidate("Tie prime output to the hook event that fired.", files: ["Sources/WaxCLI/MCPRunHookRunner.swift"]),
        prompt: "Why is MCPRunHookRunner.swift printing nothing?"
    ).isKept)
}

@Test
func hookGateNeedsMoreWordsForLongTexts() {
    // Two long texts share a couple of words by chance; that is not a topic.
    let prompt = """
    The broker restarts whenever the plugin upgrades, and the viewer page then shows an empty \
    list until the session reconnects, which makes it look like memory was lost after release.
    """
    let chance = gateCandidate("""
    Release notes go in CHANGELOG under Unreleased, then move into the version section with the \
    date, the merged PR numbers and the session author.
    """)
    let onTopic = gateCandidate("""
    When the plugin upgrades, the broker restarts and the viewer loses its session until it reconnects.
    """)
    let topic = HookInjectionGate.Topic(text: prompt)
    // "release" and "session" overlap, but 2 of 12 comparable words is chance.
    let chanceMatch = HookInjectionGate.match(topic, text: chance.text)
    #expect(chanceMatch.sharedWords == 2)
    #expect(chanceMatch.requiredWords == 3)
    #expect(chanceMatch.passes == false)
    #expect(HookInjectionGate.match(topic, text: onTopic.text).passes)
}
@Test
func hookGateNeverInjectsCaptureBoilerplate() {
    let line = "Claude Code session ended (other). Captured automatically by Wax hooks."
    #expect(HookInjectionGate.isBoilerplate(line))
    #expect(verdict(gateCandidate(line, type: "note"), prompt: "Claude Code session ended early again") == .drop(.boilerplate))
    #expect(verdict(gateCandidate(line, durability: "locked"), prompt: "anything") == .drop(.boilerplate))
}

@Test
func hookGateDropsOtherSessionsWorkingMemory() {
    let working = gateCandidate("Broker socket refactor: step 3 of 5 done.", type: "note", durability: "working")
    #expect(verdict(working, prompt: "What is left of the broker socket refactor?") == .drop(.notDurable))
    let ephemeral = gateCandidate("Broker socket refactor scratch.", durability: "ephemeral")
    #expect(verdict(ephemeral, prompt: "What is left of the broker socket refactor?") == .drop(.notDurable))
}

@Test
func hookGateKeepsLockedMemoriesWithoutATopic() {
    let empty = HookInjectionGate.Topic()
    #expect(empty.isEmpty)
    let locked = gateCandidate("Never push to main.", type: "constraint", durability: "locked", ageDays: 400)
    #expect(HookInjectionGate.evaluate(locked, topic: empty, nowMs: nowMs).isKept)
    let durable = gateCandidate("Never push to main.", type: "constraint")
    #expect(HookInjectionGate.evaluate(durable, topic: empty, nowMs: nowMs) == .drop(.irrelevant))
}

@Test
func hookGateRaisesTheBarAndFlagsMemoriesPastSixtyDays() {
    let prompt = "How do we keep the broker socket path stable?"
    let fresh = verdict(gateCandidate("Key the broker socket on one canonical store path.", ageDays: 10), prompt: prompt)
    #expect(fresh == .keep(relevance: 3, old: false))
    // Two shared words carry a fresh memory but not a 72-day-old one.
    let twoWords = "Key the broker socket on one canonical store."
    #expect(verdict(gateCandidate(twoWords, ageDays: 10), prompt: prompt).isKept)
    #expect(verdict(gateCandidate(twoWords, ageDays: 72), prompt: prompt) == .drop(.old))
    // Three shared words still carry an old memory, flagged for checking.
    let old = verdict(gateCandidate("Key the broker socket on one canonical store path.", ageDays: 72), prompt: prompt)
    #expect(old == .keep(relevance: 3, old: true))
    // An identifier plus a word still does, and the result is flagged.
    let strong = verdict(
        gateCandidate("BrokerHandoff stops outdated brokers holding the socket.", ageDays: 110),
        prompt: "Does BrokerHandoff ever stop a newer socket owner?"
    )
    guard case .keep(_, let flagged) = strong else {
        Issue.record("expected keep, got \(strong)")
        return
    }
    #expect(flagged)
    // Unknown timestamps are not treated as old.
    #expect(!HookInjectionGate.isOld(createdAtMs: 0, nowMs: nowMs))
    #expect(HookInjectionGate.isOld(createdAtMs: nowMs - 61 * dayMs, nowMs: nowMs))
    #expect(!HookInjectionGate.isOld(createdAtMs: nowMs - 60 * dayMs, nowMs: nowMs))
}

@Test
func hookGateBranchTopicDropsToolPrefixesAndRandomSuffixes() {
    let topic = HookInjectionGate.Topic(branch: "claude/project-thread-mllxwq")
    #expect(topic.isEmpty)
    let named = HookInjectionGate.Topic(branch: "fix/broker-lock-timeouts")
    #expect(named.words == ["broker", "lock", "timeout"])
    #expect(HookInjectionGate.Topic(branch: "main").isEmpty)
    #expect(HookInjectionGate.Topic(branch: nil).isEmpty)
}

@Test
func hookGateStemsPluralsAndVerbForms() {
    #expect(HookInjectionGate.stem("locks") == "lock")
    #expect(HookInjectionGate.stem("locked") == "lock")
    #expect(HookInjectionGate.stem("locking") == "lock")
    #expect(HookInjectionGate.stem("entries") == "entry")
    #expect(HookInjectionGate.stem("status") == "status")
    #expect(HookInjectionGate.stem("class") == "class")
}

@Test
func primeAssemblyKeepsUnscopedMemoriesForAResolvedProject() {
    let envelope = MCPPrimeAssembly.assemble(
        MCPPrimeAssembly.Input(
            host: "claude",
            includePerson: false,
            projectMiss: false,
            project: "Wax",
            repo: "Wax",
            personCandidates: [],
            projectCandidates: [
                MCPPrimeAssembly.Candidate(text: "unscoped SSH lesson", memoryType: "lesson", project: nil, repo: nil),
                MCPPrimeAssembly.Candidate(text: "other project lesson", memoryType: "lesson", project: "rv", repo: nil),
                MCPPrimeAssembly.Candidate(text: "Wax lesson", memoryType: "lesson", project: "Wax", repo: "Wax"),
            ],
            handoff: nil
        )
    )
    #expect(Set(envelope.projectItems.map(\.text)) == ["unscoped SSH lesson", "Wax lesson"])
}

@Test
func primeAssemblyRendersOldHintsIdsAndGateCounts() throws {
    let envelope = MCPPrimeAssembly.assemble(
        MCPPrimeAssembly.Input(
            host: "claude",
            includePerson: false,
            projectMiss: false,
            project: "Wax",
            repo: "Wax",
            personCandidates: [],
            projectCandidates: [
                MCPPrimeAssembly.Candidate(
                    text: "The norm cache lives in VectorIndex.",
                    memoryType: "fact",
                    project: "Wax",
                    id: "durable:7",
                    oldHint: true
                ),
                MCPPrimeAssembly.Candidate(
                    text: "Claude Code session ended (clear). Captured automatically by Wax hooks.",
                    memoryType: "note",
                    project: "Wax"
                ),
            ],
            handoff: nil,
            gateDropped: [.irrelevant: 4, .seen: 0]
        )
    )
    #expect(envelope.projectItems.map(\.text) == ["The norm cache lives in VectorIndex."])
    #expect(envelope.hostContext.contains("old, verify against the code"))
    #expect(!envelope.hostContext.contains("Captured automatically"))
    let raw = try JSONSerialization.jsonObject(with: Data(envelope.renderedJSON.utf8))
    let object = try #require(raw as? [String: Any])
    let dropped = try #require(object["gate_dropped"] as? [String: Any])
    #expect(dropped["irrelevant"] as? Int == 4)
    #expect(dropped["seen"] == nil)
    let items = try #require(object["project_memories"] as? [[String: Any]])
    #expect(items.first?["old_hint"] as? Bool == true)
    #expect(items.first?["id"] as? String == "durable:7")
}

// MARK: - Abbreviations

@Test
func hookGateMatchesAnAbbreviationInTheMemoryToItsSpelledOutPrompt() {
    let result = verdict(
        gateCandidate("TSan is unavailable on this machine; don't gate releases on it."),
        prompt: "Should the release pipeline require a clean Thread Sanitizer run?"
    )
    #expect(result.isKept)
}

@Test
func hookGateMatchesASpelledOutMemoryToAnAbbreviatedPrompt() {
    let result = verdict(
        gateCandidate("Address Sanitizer builds need the debug toolchain."),
        prompt: "ASan build keeps failing at link time"
    )
    #expect(result.isKept)
}

@Test
func hookGateMatchesCamelCaseSpellings() {
    let result = verdict(
        gateCandidate("UBSan reports are noise from the vendored zlib."),
        prompt: "UndefinedBehaviorSanitizer flagged something in the decoder"
    )
    #expect(result.isKept)
}

@Test
func hookGateDoesNotSpellAbbreviationsFromStopwords() {
    #expect(!HookInjectionGate.spellsOut("tsan", in: ["the", "sanitizer"]))
    #expect(!HookInjectionGate.spellsOut("tsan", in: ["thread"]))
    #expect(HookInjectionGate.spellsOut("tsan", in: ["run", "thread", "sanitizer"]))
    #expect(HookInjectionGate.spellsOut("llvm", in: ["low", "level", "virtual", "machine"]))
    #expect(!HookInjectionGate.spellsOut("tsan", in: ["thread", "", "sanitizer"]))
}

@Test
func hookGateTreatsOnlyCapitalizedShortTokensAsAbbreviations() {
    #expect(HookInjectionGate.isAcronym("TSan"))
    #expect(HookInjectionGate.isAcronym("LLVM"))
    #expect(!HookInjectionGate.isAcronym("Thread"))
    #expect(!HookInjectionGate.isAcronym("JSON"))
    #expect(!HookInjectionGate.isAcronym("tsan"))
    #expect(!HookInjectionGate.isAcronym("VectorIndexStore"))
}

@Test
func hookGateStillDropsUnrelatedMemoriesWithAbbreviations() {
    let result = verdict(
        gateCandidate("MCP server must log to stderr only."),
        prompt: "Why is the thread pool starving during Thread Sanitizer runs?"
    )
    #expect(result == .drop(.irrelevant))
}

// MARK: - Standing environment lessons

@Test
func standingEnvironmentLessonsAreRecognized() {
    #expect(HookInjectionGate.isStandingEnvironmentLesson("TSan is unavailable on this machine."))
    #expect(HookInjectionGate.isStandingEnvironmentLesson("xcodebuild test hangs on the iOS 18 simulator; use swift test instead."))
    #expect(HookInjectionGate.isStandingEnvironmentLesson("SSH to the build box doesn't work from the sandbox."))
    #expect(!HookInjectionGate.isStandingEnvironmentLesson("VectorIndex keeps a norm cache beside the mmap path."))
    #expect(!HookInjectionGate.isStandingEnvironmentLesson("Swift type-system job: finish the AGENTS rewrite first."))
    #expect(!HookInjectionGate.isStandingEnvironmentLesson("Docker images are tagged with the commit sha."))
}

@Test
func hookGateTreatsURLPathNamesAsIdentifiers() {
    let result = verdict(
        gateCandidate(
            "Cursor marketplace plugins such as pstack install with a trust flag; do not copy SKILL.md by hand.",
            ageDays: 114
        ),
        prompt: "https://github.com/cursor/plugins/tree/main/pstack add this to my setup"
    )
    #expect(result.isKept)
}

@Test
func hookGateOldMemoryNeedsOneWordMoreThanAFreshOne() {
    let topic = HookInjectionGate.Topic(text: "door lanes scoreboard pins retrained model")
    let fresh = HookInjectionGate.evaluate(
        gateCandidate("Corpus door scoreboard: pins stay put.", ageDays: 3), topic: topic, nowMs: nowMs
    )
    let oldTwoWords = HookInjectionGate.evaluate(
        gateCandidate("Corpus door scoreboard is noisy.", ageDays: 90), topic: topic, nowMs: nowMs
    )
    let oldThreeWords = HookInjectionGate.evaluate(
        gateCandidate("Corpus door scoreboard: pins stay put.", ageDays: 90), topic: topic, nowMs: nowMs
    )
    #expect(fresh.isKept)
    #expect(oldTwoWords == .drop(.old))
    #expect(oldThreeWords.isKept)
}

@Test
func hookGateSupersedesOlderVersionsOfTheSameFact() {
    let day: Int64 = 86_400_000
    let entries: [(text: String, memoryType: String, createdAtMs: Int64)] = [
        ("LaunchAgent ai.wax.mcp-http now runs staged 0.1.41 on 127.0.0.1:3000.", "fact", 10 * day),
        ("LaunchAgent ai.wax.mcp-http now runs staged 0.1.46 on 127.0.0.1:3000.", "fact", 30 * day),
        ("On the home Mac, launchctl bootstrap fails over SSH; run the start script instead.", "lesson", 5 * day),
        ("LaunchAgent ai.wax.mcp-http now runs staged 0.1.45 on 127.0.0.1:3000.", "fact", 20 * day),
    ]
    #expect(HookInjectionGate.supersededIndices(entries) == [0, 3])
}

@Test
func hookGateSupersedesFactsThatOpenWithTheSameWords() {
    let day: Int64 = 86_400_000
    let entries: [(text: String, memoryType: String, createdAtMs: Int64)] = [
        ("LaunchAgent ai.wax.mcp-http now runs staged 0.1.45 on 127.0.0.1:3000 with the broker keepalive and a fresh store.", "fact", 20 * day),
        ("LaunchAgent ai.wax.mcp-http now runs staged 0.1.46 on 127.0.0.1:3000; the old plist was removed by hand.", "fact", 30 * day),
        ("Wax repo lesson: Package.resolved is gitignored.", "lesson", 5 * day),
        ("Wax repo lesson: run the hygiene script first.", "lesson", 6 * day),
    ]
    #expect(HookInjectionGate.supersededIndices(entries) == [0])
}

@Test
func statusRecordsAreNotStandingLessons() {
    #expect(HookInjectionGate.readsAsStatus("Wax PRs #181-#186 squash-merged to main in order."))
    #expect(HookInjectionGate.readsAsStatus("Release 0.2.0 shipped (tag a1797c9)."))
    #expect(!HookInjectionGate.readsAsStatus("MetalANNS environment lessons (2026-08-22): TSan is unavailable on this machine."))
    #expect(!HookInjectionGate.readsAsStatus("On this machine the rv hook blocks shell redirects into TMPDIR."))
}
