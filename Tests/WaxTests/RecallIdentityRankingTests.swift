import Foundation
import Testing
@testable import Wax
@testable import WaxBroker

private let brokerCwdScope = MemoryScopeContext(
    cwdPath: "/tmp/broker-cwd",
    repoName: "broker-cwd",
    projectName: "broker-cwd"
)

private func withRecallIdentityMemory<T>(
    defaultScopeContext: MemoryScopeContext = brokerCwdScope,
    _ body: (MemoryOrchestrator) async throws -> T
) async throws -> T {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("wax-recall-identity-" + UUID().uuidString)
        .appendingPathExtension("wax")
    var config = OrchestratorConfig.default
    config.enableTextSearch = true
    config.enableVectorSearch = false
    config.enableStructuredMemory = false
    config.enableAccessStatsScoring = false
    config.rag.searchMode = .textOnly
    config.defaultScopeContext = defaultScopeContext

    let memory = try await MemoryOrchestrator(at: url, config: config)
    do {
        let result = try await body(memory)
        try await memory.close()
        try? FileManager.default.removeItem(at: url)
        return result
    } catch {
        try? await memory.close()
        try? FileManager.default.removeItem(at: url)
        throw error
    }
}

private func identityStores(memory: MemoryOrchestrator) -> LayeredRecall.Stores {
    LayeredRecall.Stores(
        longTermMemory: memory,
        workingLane: { _ in nil },
        inferWriteScope: { _, _ in LayeredRecall.Identity() },
        preview: { text in String((text ?? "").prefix(180)) },
        canonicalFrameID: { frameID, _ in frameID },
        endedSessions: InMemoryEndedSessionStore()
    )
}

@Suite("Recall identity ranking wire")
struct RecallIdentityRankingTests {
    @Test
    func layeredRecallIdentityMakeRejectsSessionWithoutSessionID() {
        #expect(
            throws: BrokerValidationError.invalid("scope session requires session_id")
        ) {
            _ = try RecallIdentity.make(scope: .session, sessionID: nil)
        }
    }

    @Test
    func layeredRecallIdentityMakeAllowsProjectAndGlobalWithoutSessionID() throws {
        #expect(try RecallIdentity.make(scope: .project, sessionID: nil) == .project(workingSessionID: nil))
        #expect(try RecallIdentity.make(scope: .global, sessionID: nil) == .global(workingSessionID: nil))
        let sessionID = UUID()
        #expect(
            try RecallIdentity.make(scope: .project, sessionID: sessionID)
                == .project(workingSessionID: sessionID)
        )
        #expect(
            try RecallIdentity.make(scope: .global, sessionID: sessionID)
                == .global(workingSessionID: sessionID)
        )
        #expect(
            try RecallIdentity.make(scope: .session, sessionID: sessionID)
                == .session(workingSessionID: sessionID)
        )
    }

    @Test
    func compactAssemblyRequestRejectsSessionWithoutSessionID() {
        #expect(
            throws: BrokerValidationError.invalid("scope session requires session_id")
        ) {
            _ = try CompactAssembly.Request(
                query: "q",
                sessionID: nil,
                mode: .textOnly,
                tokenBudget: 1,
                maxItems: 1,
                scope: .session
            )
        }
    }

    @Test
    func compactAssemblyRequestKeepsWorkingSessionOnProjectAndGlobal() throws {
        let sessionID = UUID()
        let project = try CompactAssembly.Request(
            query: "q",
            sessionID: sessionID,
            mode: .textOnly,
            tokenBudget: 1,
            maxItems: 1
        )
        #expect(project.identity == .project(workingSessionID: sessionID))
        #expect(project.sessionID == sessionID)

        let global = try CompactAssembly.Request(
            query: "q",
            sessionID: nil,
            mode: .textOnly,
            tokenBudget: 1,
            maxItems: 1,
            scope: .global
        )
        #expect(global.identity == .global(workingSessionID: nil))
        #expect(global.sessionID == nil)

        let session = try CompactAssembly.Request(
            query: "q",
            sessionID: sessionID,
            mode: .textOnly,
            tokenBudget: 1,
            maxItems: 1,
            scope: .session
        )
        #expect(session.identity == .session(workingSessionID: sessionID))
        #expect(session.sessionID == sessionID)
    }

    @Test
    func recallExecutionTagsSameRepoFromRequestIdentityNotBrokerCwd() async throws {
        let token = "WAXRANKWIRE-REPO-\(UUID().uuidString.prefix(8))"
        let recallIdentity = MemoryScopeContext(
            cwdPath: "/tmp/other-cwd",
            repoName: "recall-repo",
            projectName: "recall-project"
        )
        try await withRecallIdentityMemory { memory in
            try await memory.remember(
                "Canonical \(token) ranking identity note.",
                metadata: [
                    MemoryMetadataKeys.project: "recall-project",
                    MemoryMetadataKeys.repo: "recall-repo",
                    MemoryMetadataKeys.type: MemoryType.note.rawValue,
                    MemoryMetadataKeys.durability: MemoryDurability.durable.rawValue,
                ]
            )
            try await memory.flush()

            let execution = try await memory.recallExecution(
                query: token,
                mode: .textOnly,
                topK: 5,
                scopeContext: recallIdentity
            )
            let hit = try #require(execution.context.items.first { $0.text.contains(token) })
            #expect(hit.explanations.contains("same repo"))
            #expect(hit.explanations.contains("same project"))
        }
    }

    @Test
    func layeredRecallUsesIdentityForSameRepoNotBrokerCwd() async throws {
        let token = "WAXRANKWIRE-LANE-\(UUID().uuidString.prefix(8))"
        try await withRecallIdentityMemory { memory in
            try await memory.remember(
                "Canonical \(token) layered identity note.",
                metadata: [
                    MemoryMetadataKeys.project: "recall-project",
                    MemoryMetadataKeys.repo: "recall-repo",
                    MemoryMetadataKeys.type: MemoryType.note.rawValue,
                    MemoryMetadataKeys.durability: MemoryDurability.durable.rawValue,
                ]
            )
            try await memory.flush()

            let result = try await LayeredRecall.recall(
                request: LayeredRecall.RecallRequest(
                    query: token,
                    identity: .project(workingSessionID: nil),
                    limit: 5,
                    searchTopK: 5,
                    mode: .textOnly,
                    explicitProject: "recall-project",
                    explicitRepo: "recall-repo"
                ),
                stores: identityStores(memory: memory)
            )
            let hit = try #require(result.hits.first { $0.text.contains(token) })
            #expect(hit.explanations.contains("same repo"))
            #expect(hit.explanations.contains("same project"))
            #expect(result.identity.repo == "recall-repo")
            #expect(result.identity.project == "recall-project")
        }
    }

    @Test
    func layeredRecallProjectScopeDoesNotExposeLouderForeignHitMetadata() async throws {
        let token = "WAXRANKWIRE-DROP-\(UUID().uuidString.prefix(8))"
        try await withRecallIdentityMemory { memory in
            try await memory.remember(
                "\(token) swarmy operator note.",
                metadata: [
                    MemoryMetadataKeys.project: "Swarmy",
                    MemoryMetadataKeys.type: MemoryType.note.rawValue,
                    MemoryMetadataKeys.durability: MemoryDurability.durable.rawValue,
                ]
            )
            try await memory.remember(
                "\(token) wax operator lessons wax operator lessons wax operator lessons.",
                metadata: [
                    MemoryMetadataKeys.project: "Wax",
                    MemoryMetadataKeys.repo: "Wax",
                    MemoryMetadataKeys.type: MemoryType.decision.rawValue,
                    MemoryMetadataKeys.durability: MemoryDurability.locked.rawValue,
                    MemoryMetadataKeys.confidence: "0.95",
                ]
            )
            try await memory.flush()

            let result = try await LayeredRecall.recall(
                request: LayeredRecall.RecallRequest(
                    query: "\(token) wax operator lessons",
                    identity: .project(workingSessionID: nil),
                    limit: 5,
                    searchTopK: 5,
                    mode: .textOnly,
                    explicitProject: "Swarmy"
                ),
                stores: identityStores(memory: memory)
            )

            #expect(result.projectMiss == false)
            #expect(result.hits.isEmpty == false)
            #expect(result.hits.allSatisfy { $0.metadata[MemoryMetadataKeys.project] == "Swarmy" })
            #expect(result.hits.contains { $0.metadata[MemoryMetadataKeys.project] == "Wax" } == false)
            #expect(result.scopeDropped.count == 0)
            #expect(result.scopeDropped.top.isEmpty)
        }
    }

    @Test
    func layeredRecallProjectScopeKeepsHomeHitWhenForeignHitsFillOverfetch() async throws {
        let token = "WAXCROWD-\(UUID().uuidString.prefix(8))"
        try await withRecallIdentityMemory { memory in
            for index in 1...20 {
                try await memory.remember(
                    "\(token) \(token) \(token) foreign crowding \(index) \(token) \(token)",
                    metadata: [
                        MemoryMetadataKeys.project: "Foreign-\(index)",
                        MemoryMetadataKeys.type: MemoryType.decision.rawValue,
                        MemoryMetadataKeys.durability: MemoryDurability.locked.rawValue,
                        MemoryMetadataKeys.confidence: "0.95",
                    ]
                )
            }
            try await memory.remember(
                "\(token) home project note",
                metadata: [
                    MemoryMetadataKeys.project: "Home",
                    MemoryMetadataKeys.type: MemoryType.note.rawValue,
                    MemoryMetadataKeys.durability: MemoryDurability.durable.rawValue,
                ]
            )
            try await memory.flush()

            let result = try await LayeredRecall.recall(
                request: LayeredRecall.RecallRequest(
                    query: token,
                    identity: .project(workingSessionID: nil),
                    limit: 5,
                    searchTopK: 5,
                    mode: .textOnly,
                    explicitProject: "Home"
                ),
                stores: identityStores(memory: memory)
            )

            #expect(result.projectMiss == false)
            #expect(result.hits.contains { $0.metadata[MemoryMetadataKeys.project] == "Home" })
            #expect(result.hits.allSatisfy { $0.metadata[MemoryMetadataKeys.project] == "Home" })
            #expect(result.scopeDropped.count == 0)
        }
    }

    @Test
    func layeredRecallGlobalScopeDisablesCurrentProjectBoost() async throws {
        let token = "WAXRANKWIRE-GLOBAL-\(UUID().uuidString.prefix(8))"
        let homeScope = MemoryScopeContext(
            repoName: "recall-repo",
            projectName: "recall-project"
        )
        try await withRecallIdentityMemory(defaultScopeContext: homeScope) { memory in
            try await memory.remember(
                "Canonical \(token) home ranking identity note.",
                metadata: [
                    MemoryMetadataKeys.project: "recall-project",
                    MemoryMetadataKeys.repo: "recall-repo",
                    MemoryMetadataKeys.type: MemoryType.fact.rawValue,
                    MemoryMetadataKeys.durability: MemoryDurability.durable.rawValue,
                ]
            )
            try await memory.remember(
                "Canonical \(token) foreign ranking identity note.",
                metadata: [
                    MemoryMetadataKeys.project: "foreign-project",
                    MemoryMetadataKeys.repo: "foreign-repo",
                    MemoryMetadataKeys.type: MemoryType.fact.rawValue,
                    MemoryMetadataKeys.durability: MemoryDurability.durable.rawValue,
                ]
            )
            try await memory.flush()

            let result = try await LayeredRecall.recall(
                request: LayeredRecall.RecallRequest(
                    query: token,
                    identity: .global(workingSessionID: nil),
                    limit: 5,
                    searchTopK: 5,
                    mode: .textOnly,
                    explicitProject: "recall-project",
                    explicitRepo: "recall-repo"
                ),
                stores: identityStores(memory: memory)
            )

            let hits = result.hits.filter { $0.text.contains(token) }
            #expect(hits.count == 2)
            #expect(hits.contains { $0.metadata[MemoryMetadataKeys.project] == "recall-project" })
            #expect(hits.contains { $0.metadata[MemoryMetadataKeys.project] == "foreign-project" })
            #expect(hits.allSatisfy { $0.explanations.contains("same project") == false })
            #expect(hits.allSatisfy { $0.explanations.contains("same repo") == false })
            let home = try #require(hits.first { $0.metadata[MemoryMetadataKeys.project] == "recall-project" })
            let foreign = try #require(hits.first { $0.metadata[MemoryMetadataKeys.project] == "foreign-project" })
            #expect(home.score - foreign.score < 0.5)
        }
    }

    @Test
    func layeredRecallMemoryTypesSurviveHigherScoringOtherTypes() async throws {
        let token = "WAXPERSONLANE-\(UUID().uuidString.prefix(8))"
        try await withRecallIdentityMemory { memory in
            // retrievalTopK(searchTopK: 1) is 12. More than 12 exact-query
            // lessons means a pre-merge-only filter never sees the preference.
            for index in 1...20 {
                try await memory.remember(
                    "\(token) crowding lesson \(index): facts about this person standing corrections are not user preferences.",
                    metadata: [
                        MemoryMetadataKeys.type: MemoryType.lesson.rawValue,
                        MemoryMetadataKeys.durability: MemoryDurability.durable.rawValue,
                    ]
                )
            }
            try await memory.remember(
                "\(token) Chris wants short answers and bullets.",
                metadata: [
                    MemoryMetadataKeys.type: MemoryType.userPreference.rawValue,
                    MemoryMetadataKeys.durability: MemoryDurability.durable.rawValue,
                ]
            )
            try await memory.flush()

            let result = try await LayeredRecall.recall(
                request: LayeredRecall.RecallRequest(
                    query: "\(token) facts about this person standing corrections",
                    identity: .global(workingSessionID: nil),
                    limit: 1,
                    searchTopK: 1,
                    mode: .textOnly,
                    memoryTypes: [.userPreference]
                ),
                stores: identityStores(memory: memory)
            )
            let hit = try #require(result.hits.first)
            #expect(hit.metadata[MemoryMetadataKeys.type] == MemoryType.userPreference.rawValue)
            #expect(hit.text.contains("short answers"))
        }
    }

    @Test
    func layeredRecallGlobalPersonLaneDropsOtherProjectPreferences() async throws {
        let token = "WAXPERSONLANE-OTHER-\(UUID().uuidString.prefix(8))"
        try await withRecallIdentityMemory { memory in
            try await memory.remember(
                "\(token) home standing correction: short answers and bullets.",
                metadata: [
                    MemoryMetadataKeys.project: "recall-project",
                    MemoryMetadataKeys.repo: "recall-repo",
                    MemoryMetadataKeys.type: MemoryType.userPreference.rawValue,
                    MemoryMetadataKeys.durability: MemoryDurability.durable.rawValue,
                ]
            )
            try await memory.remember(
                "\(token) foreign standing correction: do not pick up rv tickets.",
                metadata: [
                    MemoryMetadataKeys.project: "foreign-project",
                    MemoryMetadataKeys.repo: "foreign-repo",
                    MemoryMetadataKeys.type: MemoryType.userPreference.rawValue,
                    MemoryMetadataKeys.durability: MemoryDurability.durable.rawValue,
                ]
            )
            try await memory.remember(
                "\(token) unscoped standing correction: prefer plain language.",
                metadata: [
                    MemoryMetadataKeys.type: MemoryType.userPreference.rawValue,
                    MemoryMetadataKeys.durability: MemoryDurability.durable.rawValue,
                ]
            )
            try await memory.flush()

            let result = try await LayeredRecall.recall(
                request: LayeredRecall.RecallRequest(
                    query: token,
                    identity: .global(workingSessionID: nil),
                    limit: 5,
                    searchTopK: 5,
                    mode: .textOnly,
                    explicitProject: "recall-project",
                    explicitRepo: "recall-repo",
                    memoryTypes: [.userPreference]
                ),
                stores: identityStores(memory: memory)
            )
            let hits = result.hits.filter { $0.text.contains(token) }
            let hasHome = hits.contains { $0.text.contains("home standing correction") }
            let hasUnscoped = hits.contains { $0.text.contains("unscoped standing correction") }
            let hasForeignText = hits.contains { $0.text.contains("foreign standing correction") }
            let hasForeignProject = hits.contains { $0.metadata[MemoryMetadataKeys.project] == "foreign-project" }
            #expect(hasHome, "hits=\(hits.map(\.text))")
            #expect(hasUnscoped, "hits=\(hits.map(\.text))")
            #expect(!hasForeignText, "hits=\(hits.map(\.text))")
            #expect(!hasForeignProject)
        }
    }

    @Test
    func layeredRecallGlobalPersonLaneSurvivesForeignPreferenceCrowding() async throws {
        let token = "WAXPERSONLANE-CROWD-\(UUID().uuidString.prefix(8))"
        try await withRecallIdentityMemory { memory in
            // retrievalTopK(searchTopK: 1) is 12. Foreign prefs can fill that
            // window; person-lane unions a project-scoped typed fetch for home.
            for index in 1...20 {
                try await memory.remember(
                    "\(token) foreign standing correction \(index): do not pick up rv tickets.",
                    metadata: [
                        MemoryMetadataKeys.project: "foreign-project",
                        MemoryMetadataKeys.repo: "foreign-repo",
                        MemoryMetadataKeys.type: MemoryType.userPreference.rawValue,
                        MemoryMetadataKeys.durability: MemoryDurability.durable.rawValue,
                    ]
                )
            }
            try await memory.remember(
                "\(token) home standing correction: short answers and bullets.",
                metadata: [
                    MemoryMetadataKeys.project: "recall-project",
                    MemoryMetadataKeys.repo: "recall-repo",
                    MemoryMetadataKeys.type: MemoryType.userPreference.rawValue,
                    MemoryMetadataKeys.durability: MemoryDurability.durable.rawValue,
                ]
            )
            try await memory.remember(
                "\(token) unscoped standing correction: prefer plain language.",
                metadata: [
                    MemoryMetadataKeys.type: MemoryType.userPreference.rawValue,
                    MemoryMetadataKeys.durability: MemoryDurability.durable.rawValue,
                ]
            )
            try await memory.flush()

            let result = try await LayeredRecall.recall(
                request: LayeredRecall.RecallRequest(
                    query: "\(token) facts about this person standing corrections",
                    identity: .global(workingSessionID: nil),
                    limit: 5,
                    searchTopK: 1,
                    mode: .textOnly,
                    explicitProject: "recall-project",
                    explicitRepo: "recall-repo",
                    memoryTypes: [.userPreference]
                ),
                stores: identityStores(memory: memory)
            )
            let hits = result.hits.filter { $0.text.contains(token) }
            let hasHome = hits.contains { $0.text.contains("home standing correction") }
            let hasUnscoped = hits.contains { $0.text.contains("unscoped standing correction") }
            let hasForeign = hits.contains { $0.text.contains("foreign standing correction") }
            #expect(hasHome)
            #expect(hasUnscoped)
            #expect(!hasForeign)
        }
    }
}
