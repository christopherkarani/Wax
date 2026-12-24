import Foundation
import Testing
@testable import Wax
@testable import WaxBroker

private func stalenessHit(
    frameID: UInt64,
    score: Float,
    text: String,
    type: MemoryType,
    project: String? = nil,
    timestampMs: Int64 = 0,
    horizon: LayeredRecall.Horizon = .durable,
    durability: MemoryDurability? = nil
) -> LayeredRecall.Hit {
    var metadata = [MemoryMetadataKeys.type: type.rawValue]
    if let project {
        metadata[MemoryMetadataKeys.project] = project
    }
    if let durability {
        metadata[MemoryMetadataKeys.durability] = durability.rawValue
    }
    let id: BrokerMemoryID
    switch horizon {
    case .durable:
        id = .durable(frameID: frameID)
    case .working:
        id = .working(sessionID: UUID(), frameID: frameID)
    case .episodic:
        id = .episodic(sessionID: UUID(), frameID: frameID)
    }
    return LayeredRecall.Hit(
        id: id,
        score: score,
        text: text,
        preview: text,
        metadata: metadata,
        explanations: [],
        timestampMs: timestampMs
    )
}

/// Same topic: 11/12 term Jaccard, above the near-twin threshold.
private let staleOldDecision = "Prefer project-scoped recall and never auto-widen an empty project lane."
private let staleNewDecision = "Prefer project-scoped recall and never auto-widen an empty project lane now."
/// Same type, unrelated topic.
private let unrelatedDecision = "Ship the Homebrew formula from the release workflow, not by hand."

@Test
func recallStaleHintFlagsOlderSameTypeSameTopicHit() throws {
    let old = stalenessHit(frameID: 1, score: 0.9, text: staleOldDecision, type: .decision, timestampMs: 1_000)
    let new = stalenessHit(frameID: 2, score: 0.8, text: staleNewDecision, type: .decision, timestampMs: 2_000)
    #expect(RecallPresent.staleHints(for: [old, new]) == [true, false])
    #expect(RecallPresent.staleHints(for: [new]) == [false])

    let flagged = try #require(
        RecallPresent.renderRecallHit(old, rank: 2, verbose: false, nowMs: 3_000, staleHint: true).objectValue
    )
    #expect(try #require(flagged["stale_hint"]?.boolValue))
    let clean = try #require(
        RecallPresent.renderRecallHit(new, rank: 1, verbose: false, nowMs: 3_000).objectValue
    )
    #expect(clean["stale_hint"] == nil)
}

@Test
func recallStaleHintIgnoresDifferentType() {
    let old = stalenessHit(frameID: 1, score: 0.9, text: staleOldDecision, type: .decision, timestampMs: 1_000)
    let new = stalenessHit(frameID: 2, score: 0.8, text: staleNewDecision, type: .fact, timestampMs: 2_000)
    #expect(RecallPresent.staleHints(for: [old, new]) == [false, false])
}

@Test
func recallStaleHintIgnoresSameTypeDifferentTopic() {
    let old = stalenessHit(frameID: 1, score: 0.9, text: staleOldDecision, type: .decision, timestampMs: 1_000)
    let new = stalenessHit(frameID: 2, score: 0.8, text: unrelatedDecision, type: .decision, timestampMs: 2_000)
    #expect(RecallPresent.staleHints(for: [old, new]) == [false, false])
}

@Test
func recallStaleHintLeavesUnknownAndTiedTimestampsUnflagged() {
    let unknown = stalenessHit(frameID: 1, score: 0.9, text: staleOldDecision, type: .decision, timestampMs: 0)
    let known = stalenessHit(frameID: 2, score: 0.8, text: staleNewDecision, type: .decision, timestampMs: 2_000)
    #expect(RecallPresent.staleHints(for: [unknown, known]) == [false, false])

    let tiedOld = stalenessHit(frameID: 3, score: 0.9, text: staleOldDecision, type: .decision, timestampMs: 5_000)
    let tiedNew = stalenessHit(frameID: 4, score: 0.8, text: staleNewDecision, type: .decision, timestampMs: 5_000)
    #expect(RecallPresent.staleHints(for: [tiedOld, tiedNew]) == [false, false])
}

@Test
func mergeHitsDemotesSupersededButUnmarkedNearTwin() {
    // 11/12 Jaccard ≈ 0.917, above the 0.88 auto-supersede threshold, but the
    // cross-lane pair was never marked, so both reach the merge.
    let oldText = "Prefer project-scoped recall and never auto-widen an empty project lane."
    let newText = "Prefer project-scoped recall and never auto-widen an empty project lane now."
    let dayMs: Int64 = 24 * 60 * 60 * 1_000
    let old = stalenessHit(
        frameID: 1, score: 0.90, text: oldText, type: .decision,
        project: "Wax", timestampMs: 1_000, horizon: .durable
    )
    let new = stalenessHit(
        frameID: 2, score: 0.80, text: newText, type: .decision,
        project: "Wax", timestampMs: 2_000, horizon: .working
    )
    let merged = LayeredRecall.mergeHits(
        sessionHits: [new], durableHits: [old], limit: 2, nowMs: 60 * dayMs
    )
    #expect(merged.count == 2)
    #expect(merged[0].text == newText)
    #expect(merged[1].text == oldText)
    #expect(merged[1].explanations.contains(LayeredRecall.staleTwinExplanation))
    #expect(merged[0].explanations.contains(LayeredRecall.staleTwinExplanation) == false)
}

@Test
func staleTwinDemotionSkipsLockedAndForeignProjectFrames() {
    let oldText = "Prefer project-scoped recall and never auto-widen an empty project lane."
    let newText = "Prefer project-scoped recall and never auto-widen an empty project lane now."
    let locked = stalenessHit(
        frameID: 1, score: 0.9, text: oldText, type: .decision,
        project: "Wax", timestampMs: 1_000, durability: .locked
    )
    let foreign = stalenessHit(
        frameID: 3, score: 0.9, text: oldText, type: .decision,
        project: "Other", timestampMs: 1_000
    )
    let new = stalenessHit(
        frameID: 2, score: 0.8, text: newText, type: .decision,
        project: "Wax", timestampMs: 2_000
    )
    let demoted = LayeredRecall.demoteStaleNearTwins([locked, foreign, new])
    #expect(demoted[0].score == 0.9)
    #expect(demoted[0].explanations.isEmpty)
    #expect(demoted[1].score == 0.9)
    #expect(demoted[1].explanations.isEmpty)
    #expect(abs(demoted[2].score - 0.8) < 0.0001)
}

/// A 20-term memory and its typo fix: term Jaccard 19/21 ≈ 0.905, but the newer
/// text substitutes a term, so it does not subsume the older one.
private let typoLesson =
    "Lesson: the settings panel renderd every theme swatch twice after each window resize because layout invalidation fired before cache refresh."
private let typoFixedLesson =
    "Lesson: the settings panel rendered every theme swatch twice after each window resize because layout invalidation fired before cache refresh."

@Test
func nearIdenticalRewriteIsHintedAndDemotedButNeverAutoSuperseded() {
    #expect(MemorySemantics.similarity(lhs: typoLesson, rhs: typoFixedLesson) >= 0.88)
    // Destructive path stays strict.
    #expect(!MemorySemantics.isNearTwin(older: typoLesson, newer: typoFixedLesson))

    let old = stalenessHit(frameID: 1, score: 0.9, text: typoLesson, type: .lesson, timestampMs: 1_000)
    let new = stalenessHit(frameID: 2, score: 0.8, text: typoFixedLesson, type: .lesson, timestampMs: 2_000)
    #expect(RecallPresent.staleHints(for: [old, new]) == [true, false])
    let demoted = LayeredRecall.demoteStaleNearTwins([old, new])
    #expect(demoted[0].explanations.contains(LayeredRecall.staleTwinExplanation))
    #expect(demoted[1].explanations.isEmpty)

    let envelope = primeStaleEnvelope([
        primeDecision(typoLesson, createdAtMs: 1_000, score: 0.9),
        primeDecision(typoFixedLesson, createdAtMs: 9_000),
    ])
    #expect(envelope.projectItems.first { $0.text == typoLesson }?.staleHint == true)
    #expect(envelope.projectItems.first { $0.text == typoFixedLesson }?.staleHint == false)
}

@Test
func advisoryTwinIsDirectionalOnIdentifiersAndNegation() {
    // The newer text drops the #212 reference: not a restatement, even at high Jaccard.
    let withRef = "Lesson: the settings panel rendered every theme swatch twice after each window resize because layout invalidation fired before cache refresh (#212)."
    let flags = StaleHint.flags(for: [
        StaleHint.Entry(memoryType: "lesson", createdAtMs: 1_000, text: withRef),
        StaleHint.Entry(memoryType: "lesson", createdAtMs: 2_000, text: typoFixedLesson),
    ])
    #expect(flags == [false, false])
    let negated = typoFixedLesson.replacingOccurrences(of: "rendered every", with: "never rendered any")
    let negatedFlags = StaleHint.flags(for: [
        StaleHint.Entry(memoryType: "lesson", createdAtMs: 1_000, text: typoFixedLesson),
        StaleHint.Entry(memoryType: "lesson", createdAtMs: 2_000, text: negated),
    ])
    #expect(negatedFlags == [false, false])
}

private func primeStaleEnvelope(_ candidates: [MCPPrimeAssembly.Candidate]) -> MCPPrimeAssembly.Envelope {
    MCPPrimeAssembly.assemble(
        MCPPrimeAssembly.Input(
            host: "claude",
            includePerson: false,
            projectMiss: false,
            project: "Wax",
            repo: "Wax",
            personCandidates: [],
            projectCandidates: candidates,
            handoff: nil
        ),
        tokenizer: .character,
        nowMs: 10_000
    )
}

private func primeDecision(_ text: String, createdAtMs: Int64, score: Double = 0.8) -> MCPPrimeAssembly.Candidate {
    MCPPrimeAssembly.Candidate(
        text: text, memoryType: "decision",
        project: "Wax", repo: "Wax", score: score, createdAtMs: createdAtMs
    )
}

@Test
func primeStaleHintFlagsOlderSameTypeSameTopicItem() throws {
    let envelope = primeStaleEnvelope([
        primeDecision(staleOldDecision, createdAtMs: 1_000, score: 0.9),
        primeDecision(staleNewDecision, createdAtMs: 9_000),
    ])
    let old = try #require(envelope.projectItems.first { $0.text == staleOldDecision })
    let new = try #require(envelope.projectItems.first { $0.text == staleNewDecision })
    #expect(old.staleHint)
    #expect(!new.staleHint)
    #expect(envelope.renderedJSON.contains("\"stale_hint\":true"))
    #expect(envelope.hostContext.contains("stale"))
}

@Test
func primeStaleHintIgnoresUnrelatedSameTypeItem() {
    let envelope = primeStaleEnvelope([
        primeDecision(staleOldDecision, createdAtMs: 1_000, score: 0.9),
        primeDecision(unrelatedDecision, createdAtMs: 9_000),
    ])
    #expect(envelope.projectItems.allSatisfy { !$0.staleHint })
    #expect(!envelope.renderedJSON.contains("stale_hint"))
    #expect(!envelope.hostContext.contains(" · stale"))
}

@Test
func primeStaleHintComparesFullTextNotTruncatedPrefix() {
    let sharedLead = "Prefer project-scoped recall and never auto-widen an empty project lane; "
    let sessionTail = sharedLead + "session lanes rank their own working notes first after compaction."
    let releaseTail = sharedLead + "Homebrew formulas ship from the release workflow with pinned checksums."
    #expect(!MemorySemantics.isNearTwin(older: sessionTail, newer: releaseTail))
    let envelope = MCPPrimeAssembly.assemble(
        MCPPrimeAssembly.Input(
            host: "claude",
            includePerson: false,
            projectMiss: false,
            project: "Wax",
            repo: "Wax",
            personCandidates: [],
            projectCandidates: [
                primeDecision(sessionTail, createdAtMs: 1_000, score: 0.9),
                primeDecision(releaseTail, createdAtMs: 9_000),
            ],
            handoff: nil
        ),
        tokenizer: .character,
        maxItemTokens: sharedLead.count,
        nowMs: 10_000
    )
    // Both items render as the same truncated lead; only the full texts differ.
    #expect(envelope.projectItems.count == 2)
    #expect(envelope.projectItems.allSatisfy { !$0.staleHint })
}

@Test
func primeStaleHintLeavesUnknownTimestampUnflagged() throws {
    let envelope = primeStaleEnvelope([
        primeDecision(staleOldDecision, createdAtMs: 0, score: 0.9),
        primeDecision(staleNewDecision, createdAtMs: 9_000),
    ])
    let unknown = try #require(envelope.projectItems.first { $0.text == staleOldDecision })
    #expect(!unknown.staleHint)
}

private func primeStalenessCandidate(
    _ text: String,
    type: String,
    score: Double,
    createdAtMs: Int64
) -> MCPPrimeAssembly.Candidate {
    MCPPrimeAssembly.Candidate(
        text: text, memoryType: type,
        project: "Wax", repo: "Wax", score: score, createdAtMs: createdAtMs
    )
}

private func primeStalenessOrder(_ candidates: [MCPPrimeAssembly.Candidate]) -> [String] {
    MCPPrimeAssembly.assemble(
        MCPPrimeAssembly.Input(
            host: "claude",
            includePerson: false,
            projectMiss: false,
            project: "Wax",
            repo: "Wax",
            personCandidates: [],
            projectCandidates: candidates,
            handoff: nil
        ),
        tokenizer: .character,
        nowMs: 10_000
    ).projectItems.map(\.text)
}

@Test
func primeStaleHintDemotesOlderSameTopicTwin() {
    let order = primeStalenessOrder([
        primeStalenessCandidate(staleOldDecision, type: "decision", score: 0.9, createdAtMs: 1_000),
        primeStalenessCandidate(staleNewDecision, type: "decision", score: 0.8, createdAtMs: 9_000),
    ])
    #expect(order == [staleNewDecision, staleOldDecision])
}

@Test
func primeStaleHintKeepsScoreOrderForUnrelatedSameTypeItems() {
    let order = primeStalenessOrder([
        primeStalenessCandidate(staleOldDecision, type: "decision", score: 0.9, createdAtMs: 1_000),
        primeStalenessCandidate(unrelatedDecision, type: "decision", score: 0.8, createdAtMs: 9_000),
    ])
    #expect(order == [staleOldDecision, unrelatedDecision])
}

@Test
func primeStaleHintKeepsTypeRankAboveFreshness() {
    let order = primeStalenessOrder([
        primeStalenessCandidate(staleOldDecision, type: "constraint", score: 0.9, createdAtMs: 1_000),
        primeStalenessCandidate(staleNewDecision, type: "constraint", score: 0.8, createdAtMs: 2_000),
        primeStalenessCandidate("fresh fact", type: "fact", score: 1.0, createdAtMs: 3_000),
    ])
    #expect(order == [staleNewDecision, staleOldDecision, "fresh fact"])
}

@Test
func reviewQueueFrameMatchesUnreviewedDecisionsAndConstraints() {
    #expect(AgentBrokerService.isReviewQueueFrame([MemoryMetadataKeys.type: "decision"]) == true)
    #expect(AgentBrokerService.isReviewQueueFrame([MemoryMetadataKeys.type: "constraint"]) == true)
    #expect(
        AgentBrokerService.isReviewQueueFrame([
            MemoryMetadataKeys.type: "decision",
            MemoryMetadataKeys.reviewed: "true",
        ]) == false
    )
    #expect(
        AgentBrokerService.isReviewQueueFrame([
            MemoryMetadataKeys.type: "constraint",
            MemoryMetadataKeys.reviewed: "false",
        ]) == true
    )
    #expect(AgentBrokerService.isReviewQueueFrame([MemoryMetadataKeys.type: "note"]) == false)
    #expect(AgentBrokerService.isReviewQueueFrame([MemoryMetadataKeys.type: "fact"]) == false)
    #expect(AgentBrokerService.isReviewQueueFrame([:]) == false)
}

private func withStalenessBroker<T>(
    _ body: (AgentBrokerService) async throws -> T
) async throws -> T {
    let rootURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("wax-staleness-\(UUID().uuidString)", isDirectory: true)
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
    do {
        let result = try await body(service)
        try await service.close()
        return result
    } catch {
        try? await service.close()
        throw error
    }
}

private func stalenessRemember(
    _ service: AgentBrokerService,
    content: String,
    memoryType: String,
    reviewed: Bool = false
) async throws {
    var arguments: [String: AgentBrokerValue] = [
        "content": .string(content),
        "memory_type": .string(memoryType),
        "durability": .string("durable"),
        "project": .string("WaxStaleness"),
        "repo": .string("WaxStaleness"),
    ]
    if reviewed {
        arguments["reviewed"] = .bool(true)
    }
    let write = await service.handle(.init(command: "remember", arguments: arguments))
    #expect(write.ok == true, "remember failed: \(write.error ?? "nil")")
}

@Test
func statsReviewQueueDepthCountsUnreviewedDecisionsAndConstraints() async throws {
    try await withStalenessBroker { service in
        let empty = await service.handle(.init(command: "stats"))
        #expect(empty.ok == true)
        #expect(try #require(empty.payload?.objectValue)["review_queue_depth"]?.intValue == 0)

        try await stalenessRemember(service, content: "staleness unreviewed decision", memoryType: "decision")
        try await stalenessRemember(
            service, content: "staleness reviewed constraint", memoryType: "constraint", reviewed: true
        )
        try await stalenessRemember(service, content: "staleness unreviewed note", memoryType: "note")
        try await stalenessRemember(
            service, content: "staleness reviewed decision", memoryType: "decision", reviewed: true
        )

        let stats = await service.handle(.init(command: "stats"))
        #expect(stats.ok == true)
        #expect(try #require(stats.payload?.objectValue)["review_queue_depth"]?.intValue == 1)
    }
}
