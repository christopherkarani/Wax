import Foundation
import Testing
@testable import Wax
@testable import WaxBroker

/// Regression cases from the waxmcp 0.1.52 stress test. Recall folded memories that
/// shared a subject or template into one row (`collapsed` > 0) and dropped the rest,
/// even when the query was the exact stored text. Only restatements and rows that
/// another row fully subsumes may fold.
@Suite("RecallCollapseRegressionTests")
struct RecallCollapseRegressionTests {
    /// The five near-duplicate pairs: same subject, one detail different.
    static let precisionPairs: [(String, String)] = [
        ("Project Orca deploys on Tuesday.", "Project Orca deploys on Thursday."),
        ("Nadia Ferreira's favorite editor is Vim.", "Nadia Ferreira's favorite editor is Emacs."),
        ("Project Wren uses PostgreSQL 15 as its primary store.", "Project Wren uses MySQL 8 as its primary store."),
        ("The Basalt team standup starts at 9:15.", "The Basalt team standup starts at 9:45."),
        ("Juno Abernathy lives in Toronto.", "Juno Abernathy lives in Vancouver."),
    ]

    /// Templated deploy and stack facts. Same region, language or database used to
    /// chain whole groups of projects into one row.
    static let templatedFacts = [
        "Project Mink deploys to sa-east-1 every Saturday.",
        "Project Ibis deploys to sa-east-1 every Thursday.",
        "Project Dingo deploys to sa-east-1 every Friday.",
        "Project Urchin deploys to sa-east-1 every Sunday.",
        "Project Dugong deploys to sa-east-1 every Monday.",
        "Project Mink is written in Clojure and stores data in Redis.",
        "Project Heron is written in Rust and stores data in CockroachDB.",
        "Project Raven is written in Rust and stores data in CockroachDB.",
        "Fenna Yamamura's primary code editor is Kakoune.",
        "Bettina Oyelaran's primary code editor is Kakoune.",
    ]

    static func canary(_ agent: Character, _ n: Int) -> String {
        let id = "\(agent)\(String(format: "%02d", n))"
        return "[wax-stress-test] Process canary pq\(id)x: locker \(id) contains \(n * 11) spare fuses."
    }

    @Test
    func nearDuplicatePairsAllComeBack() {
        let texts = Self.precisionPairs.flatMap { [$0.0, $0.1] }
        let hits = texts.enumerated().map { index, text in
            collapseHit(frameID: UInt64(index + 1), score: 0.9, text: text, timestampMs: Int64(index + 1) * 1_000)
        }
        let merged = LayeredRecall.mergeHits(
            sessionHits: [],
            durableHits: hits,
            limit: 20,
            nowMs: 0,
            query: "Orca deploy day Tuesday"
        )
        #expect(Set(merged.map(\.text)) == Set(texts))
        #expect(LayeredRecall.collapsedTotal(in: merged) == 0)
    }

    @Test(arguments: RecallCollapseRegressionTests.precisionPairs)
    func olderPairMemberComesBackWhenTheQueryNamesItsDetail(_ olderText: String, _ newerText: String) {
        // The older memory scores higher: the query names its detail.
        let older = collapseHit(frameID: 1, score: 0.95, text: olderText, timestampMs: 1_000)
        let newer = collapseHit(frameID: 2, score: 0.80, text: newerText, timestampMs: 2_000)
        let merged = LayeredRecall.mergeHits(
            sessionHits: [],
            durableHits: [older, newer],
            limit: 5,
            nowMs: 0,
            query: olderText
        )
        #expect(merged.count == 2)
        #expect(merged.first?.frameID == 1)
        #expect(merged.allSatisfy { $0.collapsedCount == 1 })
    }

    @Test
    func exactStoredTextComesBackFirstBesideItsTemplateSiblings() throws {
        let target = "Project Mink deploys to sa-east-1 every Saturday."
        let hits = Self.templatedFacts.enumerated().map { index, text in
            collapseHit(
                frameID: UInt64(index + 1),
                score: text == target ? 0.99 : 0.80 - Float(index) * 0.01,
                text: text,
                // The target is the oldest, which the old cluster winner never picked.
                timestampMs: text == target ? 1 : Int64(index + 1) * 1_000
            )
        }
        let merged = LayeredRecall.mergeHits(
            sessionHits: [],
            durableHits: hits,
            limit: 5,
            nowMs: 0,
            query: target
        )
        #expect(merged.count == 5)
        #expect(merged.first?.text == target)
        #expect(LayeredRecall.collapsedTotal(in: merged) == 0)
    }

    @Test
    func templatedFactsFillTheLimitInsteadOfOneCollapsedRow() {
        let hits = Self.templatedFacts.enumerated().map { index, text in
            collapseHit(frameID: UInt64(index + 1), score: 0.9 - Float(index) * 0.01, text: text)
        }
        let merged = LayeredRecall.mergeHits(
            sessionHits: [],
            durableHits: hits,
            limit: Self.templatedFacts.count,
            nowMs: 0,
            query: "Project deploys sa-east-1"
        )
        #expect(merged.count == Self.templatedFacts.count)
        #expect(LayeredRecall.collapsedTotal(in: merged) == 0)
    }

    @Test
    func rareTokenPlusSharedWordingKeepsTheRareTokenMemory() throws {
        let target = "Canary zqA05k: warehouse bay A05 holds 55 spare fuses."
        let siblings = (6...12).map { n in
            "Canary zqA\(String(format: "%02d", n))k: warehouse bay A\(String(format: "%02d", n)) holds \(n * 11) spare fuses."
        }
        let hits = ([target] + siblings).enumerated().map { index, text in
            collapseHit(
                frameID: UInt64(index + 1),
                score: text == target ? 0.95 : 0.85,
                text: text,
                timestampMs: Int64(index + 1) * 1_000
            )
        }
        let merged = LayeredRecall.mergeHits(
            sessionHits: [],
            durableHits: hits,
            limit: 5,
            nowMs: 0,
            query: "zqA05k warehouse bay A05"
        )
        #expect(merged.count == 5)
        #expect(merged.first?.text == target)
        #expect(LayeredRecall.collapsedTotal(in: merged) == 0)
    }

    @Test
    func crossAgentCanariesAreAllRecallable() throws {
        let agents: [Character] = ["P", "Q", "R", "S", "T"]
        var hits: [LayeredRecall.Hit] = []
        var frameID: UInt64 = 1
        for agent in agents {
            for n in 1...6 {
                hits.append(collapseHit(
                    frameID: frameID,
                    score: (agent == "Q" && n == 5) ? 0.95 : 0.80,
                    text: Self.canary(agent, n),
                    timestampMs: Int64(frameID) * 1_000
                ))
                frameID += 1
            }
        }
        let merged = LayeredRecall.mergeHits(
            sessionHits: [],
            durableHits: hits,
            limit: 5,
            nowMs: 0,
            query: "pqQ05x locker Q05 spare fuses"
        )
        #expect(merged.count == 5)
        #expect(merged.first?.text == Self.canary("Q", 5))
        #expect(LayeredRecall.collapsedTotal(in: merged) == 0)
    }

    @Test
    func subsumedRowFoldsIntoEachSupersetWithoutChaining() {
        // "deploys on Tuesday" is inside both longer rows; the two longer rows say
        // different things, so both stay and the short one folds into one of them.
        let short = collapseHit(frameID: 1, score: 0.9, text: "Project Orca deploys on Tuesday.")
        let morning = collapseHit(frameID: 2, score: 0.8, text: "Project Orca deploys on Tuesday morning.")
        let canary = collapseHit(frameID: 3, score: 0.7, text: "Project Orca deploys on Tuesday behind a canary.")
        let merged = LayeredRecall.mergeHits(
            sessionHits: [],
            durableHits: [short, morning, canary],
            limit: 5,
            nowMs: 0,
            query: "Orca deploy"
        )
        #expect(merged.count == 2)
        #expect(Set(merged.map(\.frameID)) == [2, 3])
        #expect(LayeredRecall.collapsedTotal(in: merged) == 1)
    }

    @Test
    func exactDuplicatesStillFold() {
        let first = collapseHit(frameID: 1, score: 0.9, text: "Project Orca deploys on Tuesday.", timestampMs: 1_000)
        let second = collapseHit(frameID: 2, score: 0.8, text: "Project Orca deploys on Tuesday.", timestampMs: 2_000)
        let merged = LayeredRecall.mergeHits(
            sessionHits: [],
            durableHits: [first, second],
            limit: 5,
            nowMs: 0,
            query: "Orca deploy"
        )
        #expect(merged.count == 1)
        #expect(merged.first?.collapsedCount == 2)
    }

    @Test
    func negatedSupersetDoesNotSwallowThePositiveMemory() {
        let positive = collapseHit(frameID: 1, score: 0.9, text: "Project Orca deploys on Tuesday.")
        let negative = collapseHit(frameID: 2, score: 0.8, text: "Project Orca never deploys on Tuesday.")
        let merged = LayeredRecall.mergeHits(
            sessionHits: [],
            durableHits: [positive, negative],
            limit: 5,
            nowMs: 0,
            query: "Orca Tuesday"
        )
        #expect(merged.count == 2)
    }

    @Test
    func brokerRecallReturnsBothNearDuplicateFactsAndTheExactText() async throws {
        let project = "collapse-regression-\(UUID().uuidString.prefix(8))"
        try await withCollapseRegressionBroker { service in
            let texts = Self.precisionPairs.flatMap { [$0.0, $0.1] } + Self.templatedFacts
            for text in texts {
                let write = await service.handle(.init(
                    command: "remember",
                    arguments: [
                        "content": .string(text),
                        "memory_type": .string("fact"),
                        "project": .string(project),
                        "repo": .string(project),
                    ]
                ))
                #expect(write.ok == true, "remember failed: \(write.error ?? "nil")")
            }

            func recallTexts(_ query: String) async throws -> (texts: [String], collapsed: Int64) {
                let recall = await service.handle(.init(
                    command: "recall",
                    arguments: [
                        "query": .string(query),
                        "mode": .string("text"),
                        "scope": .string("project"),
                        "project": .string(project),
                        "repo": .string(project),
                        "limit": .int(5),
                    ]
                ))
                #expect(recall.ok == true, "recall failed: \(recall.error ?? "nil")")
                let payload = try #require(recall.payload?.objectValue)
                let texts = (payload["results"]?.arrayValue ?? []).compactMap {
                    $0.objectValue?["text"]?.stringValue
                }
                return (texts, payload["collapsed"]?.intValue ?? 0)
            }

            // Both members of a near-duplicate pair match; both come back.
            let orca = try await recallTexts("Project Orca deploys")
            #expect(orca.texts.contains { $0.contains("Project Orca deploys on Tuesday.") }, "\(orca.texts)")
            #expect(orca.texts.contains { $0.contains("Project Orca deploys on Thursday.") }, "\(orca.texts)")
            #expect(orca.collapsed == 0)

            // Querying the exact stored text returns that memory.
            let exact = try await recallTexts("Project Mink deploys to sa-east-1 every Saturday.")
            #expect(exact.texts.contains { $0.contains("Project Mink deploys to sa-east-1 every Saturday.") }, "\(exact.texts)")
            #expect(exact.collapsed == 0)

            // Seven templated deploy facts match; limit 5 returns 5, not one collapsed row.
            let templated = try await recallTexts("Project deploys")
            #expect(templated.texts.count == 5, "\(templated.texts)")
            #expect(templated.collapsed == 0)
        }
    }
}

private func collapseHit(
    frameID: UInt64,
    score: Float,
    text: String,
    timestampMs: Int64 = 0
) -> LayeredRecall.Hit {
    LayeredRecall.Hit(
        id: .durable(frameID: frameID),
        score: score,
        text: text,
        preview: text,
        metadata: [MemoryMetadataKeys.type: MemoryType.fact.rawValue],
        explanations: [],
        timestampMs: timestampMs
    )
}

private func withCollapseRegressionBroker<T>(
    _ body: (AgentBrokerService) async throws -> T
) async throws -> T {
    let rootURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("wax-collapse-regression-\(UUID().uuidString)", isDirectory: true)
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
