import Foundation
import Testing
@testable import Wax
@testable import WaxBroker

/// Remaining-holes paraphrases share C01/C02/C03 + PascalCase names and stay
/// under the 0.88 write Jaccard so identifier overlap / recall clustering
/// have to do the work.
private let holesA =
    "Remaining holes: C01 GitLiveProbe, C02 UniqueRanking, C03 CompactSummary. Do not re-propose."
private let holesB =
    "Still open on this tree: GitLiveProbe (C01), UniqueRanking (C02), CompactSummary (C03) — skip if already listed."
private let holesC =
    "Skip list for remaining work: C01 GitLiveProbe not landed; C02 UniqueRanking collapse; C03 CompactSummary field."
private let holesD =
    "Do not re-run C01 GitLiveProbe / C02 UniqueRanking / C03 CompactSummary this session."
private let sessionScorecard =
    "69/100 for this session; would use it again"

@Suite("UniqueRecallTests")
struct UniqueRecallTests {
    @Test
    func extractsPascalCaseIssueSHAAndTicketIdentifiers() {
        let ids = MemorySemantics.extractIdentifiers(
            "C01 GitLiveProbe on #211 at 466c1e6; T1 UniqueRanking"
        )
        #expect(ids.contains("c01"))
        #expect(ids.contains("gitliveprobe"))
        #expect(ids.contains("#211"))
        #expect(ids.contains("466c1e6"))
        #expect(ids.contains("t1"))
        #expect(ids.contains("uniqueranking"))
        #expect(!ids.contains("on"))
        #expect(!ids.contains("at"))
    }

    @Test
    func remainingHolesParaphrasesShareIdentifiersBelowTextJaccard() {
        #expect(MemorySemantics.similarity(lhs: holesA, rhs: holesB) < 0.88)
        #expect(MemorySemantics.identifiersMatch(holesA, holesB))
        #expect(MemorySemantics.identifiersMatch(holesA, holesC))
        #expect(MemorySemantics.identifiersMatch(holesA, holesD))
    }

    @Test
    func oneSharedIdentifierDoesNotMatchWhenJaccardIsLow() {
        let left = "C01 GitLiveProbe UniqueRanking CompactSummary ExtraTokenAlpha ExtraTokenBeta ExtraTokenGamma"
        let right = "C01 mentioned among UnrelatedTopic OtherSubject DifferentMatter"
        #expect(MemorySemantics.identifiersMatch(left, right) == false)
    }

    @Test
    func hexTokenTailIsNotAlsoExtractedAsPascalCase() {
        #expect(MemorySemantics.extractIdentifiers("HIT-SCOPE-AC1F4B6A") == ["ac1f4b6a"])
        #expect(MemorySemantics.extractIdentifiers("UniqueSessionLane").contains("uniquesessionlane"))
    }

    @Test
    func oneSharedPascalCaseIdentifierDoesNotMatchEvenAtJaccardOne() {
        #expect(MemorySemantics.extractIdentifiers("AgentBroker exact").contains("agentbroker"))
        #expect(MemorySemantics.identifiersMatch("AgentBroker exact", "AgentBroker prefix") == false)
        #expect(
            MemorySemantics.identifiersMatch(
                "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa home ranking identity note",
                "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa foreign ranking identity note"
            ) == false
        )
    }

    @Test
    func threeSharedIdentifiersMatchEvenWhenJaccardIsLow() {
        let left = "C01 C02 C03 ExtraOne ExtraTwo ExtraThree ExtraFour ExtraFive"
        let right = "C01 C02 C03 OtherOne OtherTwo OtherThree OtherFour OtherFive OtherSix OtherSeven"
        let overlap = MemorySemantics.identifierOverlap(lhs: left, rhs: right)
        #expect(overlap.shared >= 3)
        #expect(overlap.jaccard < 0.5)
        #expect(MemorySemantics.identifiersMatch(left, right))
    }

    @Test
    func mergeHitsRanksIntentDecisionAboveUnlandedSkipList() throws {
        let shaA = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        let shaB = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        let live = GitCheckoutSnapshot(sha: shaB, branch: "main", worktree: nil)
        let execute = uniqueHit(
            frameID: 1,
            score: 0.70,
            text: "C01 GitLiveProbe Strong execute on this checkout. Types are not on the other tree.",
            horizon: .durable,
            metadata: [
                MemoryMetadataKeys.type: MemoryType.decision.rawValue,
                MemoryMetadataKeys.checkoutStatus: MemoryCheckoutStatus.intent.rawValue,
                MemoryMetadataKeys.gitSHA: shaA,
            ]
        )
        let skip = uniqueHit(
            frameID: 2,
            score: 0.99,
            text: holesD,
            horizon: .durable,
            metadata: [
                MemoryMetadataKeys.type: MemoryType.fact.rawValue,
                MemoryMetadataKeys.gitSHA: shaA,
            ]
        )
        let landed = uniqueHit(
            frameID: 3,
            score: 0.70,
            text: "Do not re-propose landed doors: evaluation door, Policy gate, File tool, ScanClassify world, UnlockableDeny.",
            horizon: .durable,
            metadata: [
                MemoryMetadataKeys.type: MemoryType.constraint.rawValue,
                MemoryMetadataKeys.checkoutStatus: MemoryCheckoutStatus.intent.rawValue,
                MemoryMetadataKeys.gitSHA: shaA,
            ]
        )
        let merged = LayeredRecall.mergeHits(
            sessionHits: [],
            durableHits: [execute, skip, landed],
            limit: 5,
            nowMs: 0,
            query: "remaining holes GitLiveProbe",
            liveCheckout: live
        )
        let texts = merged.map(\.text)
        let executeAt = try #require(texts.firstIndex { $0.contains("Strong execute") })
        let skipAt = try #require(texts.firstIndex { $0.contains("Do not re-run") })
        let landedAt = try #require(texts.firstIndex { $0.contains("evaluation door") })
        #expect(executeAt < skipAt)
        #expect(landedAt < skipAt)
        #expect(merged[skipAt].explanations.contains("unlanded skip-list demoted"))
        #expect(merged[skipAt].flags.contains(.unlandedDemoted))
        #expect(merged[landedAt].explanations.contains("unlanded skip-list demoted") == false)
        #expect(merged[landedAt].flags.contains(.unlandedDemoted) == false)
    }

    @Test
    func mergeHitsReservesWorkingHorizonWithoutCurrentSessionPrefix() async throws {
        // A durable decoy already carries the historical working-lane string.
        // Reservation must follow horizon, not explanations.contains.
        let durable = (1...5).map { index in
            uniqueHit(
                frameID: UInt64(index),
                score: 1.0 - Float(index) * 0.01,
                text: "durable unique lane \(index) DurableToken\(index)",
                horizon: .durable,
                explanations: index == 1 ? ["current session"] : []
            )
        }
        let session = [
            uniqueHit(
                frameID: 99,
                score: 0.05,
                text: "working reserved without prefix WorkingToken99",
                horizon: .working
            )
        ]
        let merged = LayeredRecall.mergeHits(
            sessionHits: session,
            durableHits: durable,
            limit: 5,
            nowMs: 0
        )
        #expect(merged.count == 5)
        let reserved = try #require(merged.first { $0.frameID == 99 })
        #expect(reserved.horizon == .working)
        #expect(session[0].explanations.contains("current session") == false)
        #expect(reserved.explanations.contains("current session"))

        let packed = await CompactAssembly.pack(
            query: "q",
            working: [reserved],
            episodic: [],
            durable: [],
            tokenBudget: 10_000,
            maxItems: 4,
            tokenizer: .character
        )
        #expect(packed.short.first?.explanations.contains("current session") == true)
        #expect(packed.compactedText.contains("current session"))
    }

    @Test
    func mergeHitsPrefersRemainingOpenWordingOverSkipThisSession() {
        let paraphrases = [holesA, holesB, holesC, holesD].enumerated().map { index, text in
            uniqueHit(
                frameID: UInt64(index + 1),
                score: 0.90,
                text: text,
                horizon: .durable,
                metadata: [MemoryMetadataKeys.type: MemoryType.fact.rawValue],
                timestampMs: Int64((index + 1) * 1_000)
            )
        }
        let merged = LayeredRecall.mergeHits(
            sessionHits: [],
            durableHits: paraphrases,
            limit: 5,
            nowMs: 0,
            query: "remaining holes GitLiveProbe"
        )
        #expect(merged.count == 1)
        #expect(merged.first?.text == holesC)
    }

    @Test
    func mergeHitsCollapsesRemainingHolesParaphrasesAndDropsScorecard() {
        let nowMs: Int64 = 0
        let holes = [holesA, holesB, holesC, holesD].enumerated().map { index, text in
            uniqueHit(
                frameID: UInt64(index + 1),
                score: 0.90 - Float(index) * 0.01,
                text: text,
                horizon: .durable,
                metadata: [MemoryMetadataKeys.type: MemoryType.note.rawValue],
                timestampMs: Int64((index + 1) * 1_000)
            )
        }
        let rating = uniqueHit(
            frameID: 99,
            score: 0.88,
            text: sessionScorecard,
            horizon: .durable,
            metadata: [MemoryMetadataKeys.type: MemoryType.note.rawValue],
            timestampMs: 5_000
        )
        let merged = LayeredRecall.mergeHits(
            sessionHits: [],
            durableHits: holes + [rating],
            limit: 5,
            nowMs: nowMs,
            query: "remaining holes GitLiveProbe"
        )
        #expect(merged.count == 1)
        #expect(merged.contains { $0.text.contains("/100") } == false)
        #expect(merged.contains { $0.text.contains("GitLiveProbe") })
        #expect(merged.first?.collapsedCount == 4)
        #expect(LayeredRecall.collapsedTotal(in: merged) == 3)
    }

    @Test
    func mergeHitsKeepsScorecardWhenQueryAsksForRating() {
        let holes = uniqueHit(
            frameID: 1,
            score: 0.91,
            text: holesA,
            horizon: .durable,
            metadata: [MemoryMetadataKeys.type: MemoryType.constraint.rawValue]
        )
        let rating = uniqueHit(
            frameID: 2,
            score: 0.90,
            text: sessionScorecard,
            horizon: .durable,
            metadata: [MemoryMetadataKeys.type: MemoryType.note.rawValue]
        )
        let merged = LayeredRecall.mergeHits(
            sessionHits: [],
            durableHits: [holes, rating],
            limit: 5,
            nowMs: 0,
            query: "session rating"
        )
        #expect(merged.contains { $0.text.contains("/100") })
        #expect(merged.contains { $0.text.contains("GitLiveProbe") })
    }

    @Test
    func mergeHitsPrefersStandingTypeOverNewerNoteInACluster() {
        let note = uniqueHit(
            frameID: 2,
            score: 0.95,
            text: holesB,
            horizon: .durable,
            metadata: [MemoryMetadataKeys.type: MemoryType.note.rawValue],
            timestampMs: 2_000
        )
        let constraint = uniqueHit(
            frameID: 1,
            score: 0.70,
            text: holesA,
            horizon: .durable,
            metadata: [MemoryMetadataKeys.type: MemoryType.constraint.rawValue],
            timestampMs: 1_000
        )
        let merged = LayeredRecall.mergeHits(
            sessionHits: [],
            durableHits: [note, constraint],
            limit: 5,
            nowMs: 0,
            query: "remaining holes"
        )
        #expect(merged.count == 1)
        #expect(merged.first?.frameID == 1)
        #expect(merged.first?.metadata[MemoryMetadataKeys.type] == MemoryType.constraint.rawValue)
    }

    @Test
    func mergeHitsDoesNotReserveACollapsedTwin() {
        let session = (1...5).map { index in
            uniqueHit(
                frameID: UInt64(index),
                score: 1.0 - Float(index) * 0.01,
                text: index == 1 ? holesA : "session unique lane \(index) AlphaToken\(index)",
                horizon: .working
            )
        }
        let durableTwin = uniqueHit(
            frameID: 50,
            score: 0.20,
            text: holesB,
            horizon: .durable,
            metadata: [MemoryMetadataKeys.type: MemoryType.note.rawValue]
        )
        let merged = LayeredRecall.mergeHits(
            sessionHits: session,
            durableHits: [durableTwin],
            limit: 5,
            nowMs: 0,
            query: "remaining holes"
        )
        #expect(merged.count == 5)
        let gitLive = merged.filter { $0.text.contains("GitLiveProbe") }
        #expect(gitLive.count == 1)
        #expect(merged.contains { $0.text == holesB } == false)
    }

    @Test
    func mergeHitsDoesNotReserveAScorecardForTheDurableHorizon() {
        let session = (1...5).map { index in
            uniqueHit(
                frameID: UInt64(index),
                score: 1.0 - Float(index) * 0.01,
                text: "session unique lane \(index) AlphaToken\(index)",
                horizon: .working
            )
        }
        let rating = uniqueHit(
            frameID: 99,
            score: 0.05,
            text: sessionScorecard,
            horizon: .durable
        )
        let merged = LayeredRecall.mergeHits(
            sessionHits: session,
            durableHits: [rating],
            limit: 5,
            nowMs: 0,
            query: "remaining holes"
        )
        #expect(merged.count == 5)
        #expect(merged.contains { $0.text.contains("/100") } == false)
        #expect(merged.contains { $0.explanations.contains("current session") })
    }

    @Test
    func mergeHitsReservesDurableClusterWinnerNotARawParaphrase() throws {
        let session = (1...5).map { index in
            uniqueHit(
                frameID: UInt64(index),
                score: 1.0 - Float(index) * 0.01,
                text: "session unique lane \(index) AlphaToken\(index)",
                horizon: .working
            )
        }
        let constraint = uniqueHit(
            frameID: 10,
            score: 0.10,
            text: holesA,
            horizon: .durable,
            metadata: [MemoryMetadataKeys.type: MemoryType.constraint.rawValue],
            timestampMs: 100
        )
        let louderNote = uniqueHit(
            frameID: 11,
            score: 0.30,
            text: holesB,
            horizon: .durable,
            metadata: [MemoryMetadataKeys.type: MemoryType.note.rawValue],
            timestampMs: 300
        )
        let otherNote = uniqueHit(
            frameID: 12,
            score: 0.20,
            text: holesC,
            horizon: .durable,
            metadata: [MemoryMetadataKeys.type: MemoryType.note.rawValue],
            timestampMs: 200
        )
        let merged = LayeredRecall.mergeHits(
            sessionHits: session,
            durableHits: [constraint, louderNote, otherNote],
            limit: 5,
            nowMs: 0,
            query: "remaining holes"
        )
        #expect(merged.count == 5)
        let reserved = try #require(merged.first { $0.text.contains("GitLiveProbe") })
        #expect(reserved.frameID == 10)
        #expect(reserved.collapsedCount == 3)
        #expect(reserved.metadata[MemoryMetadataKeys.type] == MemoryType.constraint.rawValue)
    }

    @Test
    func mergeHitsKeepsLockedIdenticalTextBesideUnlockedTwin() {
        let locked = uniqueHit(
            frameID: 1,
            score: 0.90,
            text: holesA,
            horizon: .durable,
            metadata: [
                MemoryMetadataKeys.type: MemoryType.constraint.rawValue,
                MemoryMetadataKeys.durability: MemoryDurability.locked.rawValue,
            ]
        )
        let unlocked = uniqueHit(
            frameID: 2,
            score: 0.91,
            text: holesA,
            horizon: .durable,
            metadata: [MemoryMetadataKeys.type: MemoryType.constraint.rawValue]
        )
        let merged = LayeredRecall.mergeHits(
            sessionHits: [],
            durableHits: [locked, unlocked],
            limit: 5,
            nowMs: 0,
            query: "remaining holes"
        )
        #expect(merged.contains { $0.frameID == 1 })
        #expect(merged.contains { $0.frameID == 2 })
    }

    @Test
    func mergeHitsDoesNotDropStandingTextThatOnlySaysForThisSession() {
        let constraint = uniqueHit(
            frameID: 1,
            score: 0.92,
            text: "Pass cwd for this session when the host has no roots.",
            horizon: .durable,
            metadata: [MemoryMetadataKeys.type: MemoryType.constraint.rawValue]
        )
        let fact = uniqueHit(
            frameID: 2,
            score: 0.80,
            text: "Mac desktop window lives in private rv-app.",
            horizon: .durable,
            metadata: [MemoryMetadataKeys.type: MemoryType.fact.rawValue]
        )
        let merged = LayeredRecall.mergeHits(
            sessionHits: [],
            durableHits: [constraint, fact],
            limit: 2,
            nowMs: 0,
            query: "remaining holes"
        )
        #expect(merged.contains { $0.frameID == 1 })
        #expect(LayeredRecall.looksScorecard(constraint.text) == false)
    }

    @Test
    func mergeHitsClustersHighTextJaccardWithoutIdentifiers() {
        let original = uniqueHit(
            frameID: 1,
            score: 0.90,
            text: "Prefer project-scoped recall and never auto-widen an empty project lane.",
            horizon: .durable,
            metadata: [MemoryMetadataKeys.type: MemoryType.decision.rawValue]
        )
        let similar = uniqueHit(
            frameID: 2,
            score: 0.89,
            text: "Prefer project-scoped recall and never auto-widen an empty project lane now.",
            horizon: .durable,
            metadata: [MemoryMetadataKeys.type: MemoryType.decision.rawValue],
            timestampMs: 2_000
        )
        #expect(MemorySemantics.identifiersMatch(original.text, similar.text) == false)
        #expect(MemorySemantics.similarity(lhs: original.text, rhs: similar.text) >= 0.55)
        let merged = LayeredRecall.mergeHits(
            sessionHits: [],
            durableHits: [original, similar],
            limit: 5,
            nowMs: 0,
            query: "project-scoped recall"
        )
        #expect(merged.count == 1)
        #expect(merged.first?.collapsedCount == 2)
        #expect(merged.first?.frameID == 2)
    }

    @Test
    func mergeHitsDoesNotCollapseALockedTwin() {
        let locked = uniqueHit(
            frameID: 1,
            score: 0.90,
            text: holesA,
            horizon: .durable,
            metadata: [
                MemoryMetadataKeys.type: MemoryType.constraint.rawValue,
                MemoryMetadataKeys.durability: MemoryDurability.locked.rawValue,
            ]
        )
        let newer = uniqueHit(
            frameID: 2,
            score: 0.91,
            text: holesB,
            horizon: .durable,
            metadata: [MemoryMetadataKeys.type: MemoryType.constraint.rawValue]
        )
        let merged = LayeredRecall.mergeHits(
            sessionHits: [],
            durableHits: [locked, newer],
            limit: 5,
            nowMs: 0,
            query: "remaining holes"
        )
        #expect(merged.contains { $0.frameID == 1 })
        #expect(merged.contains { $0.frameID == 2 })
    }

    @Test
    func mergeHitsDoesNotTreatSkipListConstraintsAsScorecards() {
        let skip = uniqueHit(
            frameID: 1,
            score: 0.92,
            text: "Stale Wax frames (do not follow): leftover 69/100 for this session dump.",
            horizon: .durable,
            metadata: [
                MemoryMetadataKeys.type: MemoryType.constraint.rawValue,
                MemoryMetadataKeys.durability: MemoryDurability.locked.rawValue,
            ]
        )
        let fact = uniqueHit(
            frameID: 2,
            score: 0.80,
            text: "Mac desktop window lives in private rv-app.",
            horizon: .durable,
            metadata: [MemoryMetadataKeys.type: MemoryType.fact.rawValue]
        )
        let merged = LayeredRecall.mergeHits(
            sessionHits: [],
            durableHits: [skip, fact],
            limit: 2,
            nowMs: 0,
            query: "remaining holes"
        )
        #expect(merged.contains { $0.frameID == 1 })
        #expect(merged.contains { $0.frameID == 2 })
    }

    @Test
    func mergeHitsKeepsSessionMentionBesideDurableFact() {
        let token = "HIT-SCOPE-AC1F4B6A"
        let sessionText = "\(token) session mention that should be recorded UniqueSessionLane."
        let durableText = "\(token) durable fact that shares no session store UniqueDurableLane."
        #expect(MemorySemantics.similarity(lhs: sessionText, rhs: durableText) < 0.55)
        #expect(MemorySemantics.identifiersMatch(sessionText, durableText) == false)
        let session = uniqueHit(
            frameID: 1,
            score: 0.40,
            text: sessionText,
            horizon: .working,
            metadata: [MemoryMetadataKeys.type: MemoryType.note.rawValue]
        )
        let durable = uniqueHit(
            frameID: 2,
            score: 0.90,
            text: durableText,
            horizon: .durable,
            metadata: [
                MemoryMetadataKeys.type: MemoryType.fact.rawValue,
                MemoryMetadataKeys.project: "Wax",
            ]
        )
        let merged = LayeredRecall.mergeHits(
            sessionHits: [session],
            durableHits: [durable],
            limit: 10,
            nowMs: 0,
            query: token
        )
        #expect(merged.contains { $0.text.contains("session mention") })
        #expect(merged.contains { $0.text.contains("durable fact") })
        #expect(LayeredRecall.collapsedTotal(in: merged) == 0)
    }

    @Test
    func mergeHitsKeepsHomeAndUnscopedStandingCorrections() {
        let token = "WAXPERSONLANE-OTHER-abcd1234"
        let homeText = "\(token) home standing correction: short answers and bullets."
        let unscopedText = "\(token) unscoped standing correction: prefer plain language."
        let foreignText = "\(token) foreign standing correction: do not pick up rv tickets."
        #expect(MemorySemantics.similarity(lhs: homeText, rhs: unscopedText) < 0.55)
        #expect(MemorySemantics.identifiersMatch(homeText, unscopedText) == false)
        let home = uniqueHit(
            frameID: 1,
            score: 0.90,
            text: homeText,
            horizon: .durable,
            metadata: [
                MemoryMetadataKeys.type: MemoryType.userPreference.rawValue,
                MemoryMetadataKeys.project: "recall-project",
                MemoryMetadataKeys.repo: "recall-repo",
            ]
        )
        let unscoped = uniqueHit(
            frameID: 2,
            score: 0.88,
            text: unscopedText,
            horizon: .durable,
            metadata: [MemoryMetadataKeys.type: MemoryType.userPreference.rawValue]
        )
        let foreign = uniqueHit(
            frameID: 3,
            score: 0.89,
            text: foreignText,
            horizon: .durable,
            metadata: [
                MemoryMetadataKeys.type: MemoryType.userPreference.rawValue,
                MemoryMetadataKeys.project: "foreign-project",
                MemoryMetadataKeys.repo: "foreign-repo",
            ]
        )
        let merged = LayeredRecall.mergeHits(
            sessionHits: [],
            durableHits: [home, unscoped, foreign],
            limit: 5,
            nowMs: 0,
            query: token
        )
        #expect(merged.contains { $0.text.contains("home standing correction") })
        #expect(merged.contains { $0.text.contains("unscoped standing correction") })
        #expect(merged.contains { $0.text.contains("foreign standing correction") })
    }

    @Test
    func mergeHitsDoesNotCollapseDifferentProjects() {
        let home = uniqueHit(
            frameID: 1,
            score: 0.90,
            text: "Canonical WAXRANKWIRE home ranking identity note.",
            horizon: .durable,
            metadata: [
                MemoryMetadataKeys.type: MemoryType.fact.rawValue,
                MemoryMetadataKeys.project: "recall-project",
            ]
        )
        let foreign = uniqueHit(
            frameID: 2,
            score: 0.89,
            text: "Canonical WAXRANKWIRE foreign ranking identity note.",
            horizon: .durable,
            metadata: [
                MemoryMetadataKeys.type: MemoryType.fact.rawValue,
                MemoryMetadataKeys.project: "foreign-project",
            ]
        )
        #expect(MemorySemantics.similarity(lhs: home.text, rhs: foreign.text) >= 0.55)
        let merged = LayeredRecall.mergeHits(
            sessionHits: [],
            durableHits: [home, foreign],
            limit: 5,
            nowMs: 0,
            query: "WAXRANKWIRE"
        )
        #expect(merged.count == 2)
        #expect(merged.contains { $0.metadata[MemoryMetadataKeys.project] == "recall-project" })
        #expect(merged.contains { $0.metadata[MemoryMetadataKeys.project] == "foreign-project" })
    }

    @Test
    func mergeHitsDoesNotCollapseExactIdentifierAndPrefixNotes() {
        let durable = uniqueHit(
            frameID: 1,
            score: 0.95,
            text: "Canonical AgentBroker name from durable memory.",
            horizon: .durable,
            metadata: [MemoryMetadataKeys.type: MemoryType.note.rawValue]
        )
        let session = uniqueHit(
            frameID: 2,
            score: 0.40,
            text: "AgentBroker-Client prefix from the current session.",
            horizon: .working,
            metadata: [MemoryMetadataKeys.type: MemoryType.note.rawValue]
        )
        let merged = LayeredRecall.mergeHits(
            sessionHits: [session],
            durableHits: [durable],
            limit: 5,
            nowMs: 0,
            query: "AgentBroker"
        )
        #expect(merged.count == 2)
        #expect(merged.contains { $0.text.contains("Canonical AgentBroker") })
        #expect(merged.contains { $0.text.contains("AgentBroker-Client") })
        #expect(merged.first?.text.contains("Canonical AgentBroker") == true)
    }

    @Test
    func mergeHitsStampsSharedOtherSHAOnEveryHit() {
        let live = GitCheckoutSnapshot(sha: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")
        let hits = (1...5).map { index in
            uniqueHit(
                frameID: UInt64(index),
                score: 0.9,
                text: "distinct lane \(index) ExtraToken\(index)",
                horizon: .durable,
                metadata: [MemoryMetadataKeys.gitSHA: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"]
            )
        }
        let merged = LayeredRecall.mergeHits(
            sessionHits: [],
            durableHits: hits,
            limit: 5,
            nowMs: 0,
            query: "distinct lane",
            liveCheckout: live
        )
        #expect(merged.count == 5)
        #expect(merged.allSatisfy { $0.metadata[MemoryMetadataKeys.onThisTree] == OnThisTree.other.rawValue })
    }

    @Test
    func mergeHitsDemotesButKeepsNumericOutOf100Memory() {
        let testPass = uniqueHit(
            frameID: 1,
            score: 0.90,
            text: "CI after the WAL fix: 99/100 tests pass; the flaky one is BrokerSoakTests.",
            horizon: .durable,
            metadata: [MemoryMetadataKeys.type: MemoryType.fact.rawValue]
        )
        let other = uniqueHit(
            frameID: 2,
            score: 0.70,
            text: "WAL fix landed behind the replay guard.",
            horizon: .durable,
            metadata: [MemoryMetadataKeys.type: MemoryType.fact.rawValue]
        )
        #expect(LayeredRecall.looksScorecard(testPass.text))
        #expect(!LayeredRecall.looksSessionRubric(testPass.text))
        let merged = LayeredRecall.mergeHits(
            sessionHits: [],
            durableHits: [testPass, other],
            limit: 5,
            nowMs: 0,
            query: "WAL fix tests"
        )
        #expect(merged.map(\.frameID) == [2, 1])
        let demoted = merged.first { $0.frameID == 1 }
        #expect(abs((demoted?.score ?? 0) - (0.90 - LayeredRecall.scorecardRankPenalty)) < 0.0001)
    }

    @Test(arguments: [
        ("session rating", true),
        ("what was the score", true),
        ("scores from the eval", true),
        ("show the scorecard", true),
        ("underscore naming in the parser", false),
        ("scoreboard component layout", false),
        ("operating plan", false),
        ("", false),
    ])
    func queryAsksForRatingMatchesWholeWordsOnly(_ query: String, _ expected: Bool) {
        let asks = LayeredRecall.queryAsksForRating(query)
        if expected {
            #expect(asks, "\(query)")
        } else {
            #expect(!asks, "\(query)")
        }
    }

    @Test
    func rankingAdjustedScoreDemotesScorecardsUnlessQueryAsks() {
        let card = uniqueHit(
            frameID: 1,
            score: 0.90,
            text: sessionScorecard,
            horizon: .durable,
            metadata: [MemoryMetadataKeys.type: MemoryType.note.rawValue]
        )
        #expect(
            abs(
                LayeredRecall.rankingAdjustedScore(card, nowMs: 1, query: "remaining holes")
                    - (0.90 - LayeredRecall.scorecardRankPenalty)
            ) < 0.0001
        )
        #expect(
            abs(LayeredRecall.rankingAdjustedScore(card, nowMs: 1, query: "session rating") - 0.90) < 0.0001
        )
    }

    @Test
    func recallSummaryNumbersTypeShortSHAAndOnThisTree() {
        let hit = uniqueHit(
            frameID: 7,
            score: 0.9,
            text: holesA,
            horizon: .durable,
            metadata: [
                MemoryMetadataKeys.type: MemoryType.constraint.rawValue,
                MemoryMetadataKeys.gitSHA: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
                MemoryMetadataKeys.onThisTree: OnThisTree.other.rawValue,
            ]
        )
        let line = RecallPresent.summaryLine(index: 1, hit: hit)
        #expect(line.hasPrefix("1. [constraint]"))
        #expect(line.contains("aaaaaaa"))
        #expect(line.contains("other"))
        #expect(line.contains("GitLiveProbe"))
        #expect(RecallPresent.summary(for: [hit]) == line)
    }

    @Test
    func fourNotesPlusScorecardRecallShowsOneCluster() async throws {
        let project = "unique-recall-\(UUID().uuidString.prefix(8))"
        try await withUniqueRecallBroker { service in
            for text in [holesA, holesB, holesC, holesD] {
                let write = await service.handle(.init(
                    command: "remember",
                    arguments: [
                        "content": .string(text),
                        "memory_type": .string("note"),
                        "durability": .string("durable"),
                        "project": .string(project),
                        "repo": .string(project),
                    ]
                ))
                #expect(write.ok == true, "remember holes failed: \(write.error ?? "nil")")
            }
            let ratingWrite = await service.handle(.init(
                command: "remember",
                arguments: [
                    "content": .string(
                        "69/100 for this session; remaining holes GitLiveProbe UniqueRanking CompactSummary would use it again"
                    ),
                    "memory_type": .string("note"),
                    "durability": .string("durable"),
                    "project": .string(project),
                    "repo": .string(project),
                ]
            ))
            #expect(ratingWrite.ok == true, "remember rating failed: \(ratingWrite.error ?? "nil")")

            let recall = await service.handle(.init(
                command: "recall",
                arguments: [
                    "query": .string("remaining holes GitLiveProbe UniqueRanking CompactSummary"),
                    "mode": .string("text"),
                    "scope": .string("project"),
                    "project": .string(project),
                    "repo": .string(project),
                    "limit": .int(5),
                ]
            ))
            #expect(recall.ok == true, "recall failed: \(recall.error ?? "nil")")
            let payload = try #require(recall.payload?.objectValue)
            let hits = payload["results"]?.arrayValue ?? []
            let texts = hits.compactMap { $0.objectValue?["text"]?.stringValue }
            #expect(texts.filter { $0.contains("GitLiveProbe") }.count == 1)
            #expect(texts.contains { $0.contains("/100") } == false)
            #expect((payload["collapsed"]?.intValue ?? 0) >= 3)
            let summary = try #require(payload["summary"]?.stringValue)
            #expect(summary.contains("[note]"))
            #expect(summary.contains("1."))
            #expect(hits.first?.objectValue?["collapsed_count"]?.intValue == 4)
        }
    }
}

private func uniqueHit(
    frameID: UInt64,
    score: Float,
    text: String,
    horizon: LayeredRecall.Horizon,
    metadata: [String: String] = [:],
    timestampMs: Int64 = 0,
    explanations: [String] = []
) -> LayeredRecall.Hit {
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
        explanations: explanations,
        timestampMs: timestampMs
    )
}

private func withUniqueRecallBroker<T>(
    _ body: (AgentBrokerService) async throws -> T
) async throws -> T {
    let rootURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("wax-unique-recall-\(UUID().uuidString)", isDirectory: true)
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
