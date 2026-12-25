import Foundation
import Testing
@testable import Wax
@testable import WaxBroker

/// Coding agents and an app sharing one folder: `shared-folder`, `shared_claims` in recall, and
/// `forget` of either side's memories.
private struct Fixture {
    let broker: AgentBrokerService
    /// The other app, an ordinary `Memory`.
    let app: Memory
    let folder: URL

    func call(_ command: String, _ arguments: [String: AgentBrokerValue] = [:]) async -> AgentBrokerResponse {
        await broker.handle(.init(command: command, arguments: arguments))
    }

    @discardableResult
    func succeed(
        _ command: String,
        _ arguments: [String: AgentBrokerValue] = [:],
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws -> [String: AgentBrokerValue] {
        let response = await call(command, arguments)
        #expect(response.ok, "\(command): \(response.error ?? "nil")", sourceLocation: sourceLocation)
        return try #require(response.payload?.objectValue, sourceLocation: sourceLocation)
    }

    @discardableResult
    func remember(_ text: String, type: String = "fact", supersedes: String? = nil) async throws -> [String: AgentBrokerValue] {
        var arguments: [String: AgentBrokerValue] = [
            "content": .string(text), "memory_type": .string(type), "durability": .string("durable"),
            "project": .string("demo"), "repo": .string("demo"),
        ]
        arguments["supersedes"] = supersedes.map(AgentBrokerValue.string)
        return try await succeed("remember", arguments)
    }

    func recall(_ query: String, limit: Int64 = 9) async throws -> [String: AgentBrokerValue] {
        try await succeed("recall", [
            "query": .string(query), "mode": .string("text"), "scope": .string("project"),
            "project": .string("demo"), "repo": .string("demo"), "limit": .int(limit),
        ])
    }

    func claims(_ query: String) async throws -> [[String: AgentBrokerValue]] {
        try await recall(query)["shared_claims"]?.arrayValue?.compactMap(\.objectValue) ?? []
    }

    func folderText() throws -> String {
        let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []
        return files.compactMap { try? String(contentsOf: $0, encoding: .utf8) }.joined(separator: "\n")
    }
}

private func withFixture(_ body: (Fixture) async throws -> Void) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("wax-shared-\(UUID().uuidString)")
    let folder = root.appendingPathComponent("Shared")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    var config = OrchestratorConfig.default
    config.enableVectorSearch = false
    config.liveSetRewriteSchedule = .disabled
    let broker = try await AgentBrokerService(
        storePath: root.appendingPathComponent("memory.wax").path,
        sessionRootPath: root.appendingPathComponent("sessions").path,
        noEmbedder: true,
        embedderChoice: "auto",
        requireVector: false,
        orchestratorConfig: config
    )
    let app = try await Memory(at: root.appendingPathComponent("app.wax")) { $0.enableVectorSearch = false }
    do {
        try await body(Fixture(broker: broker, app: app, folder: folder))
        try await app.close()
        try await broker.close()
    } catch {
        try? await app.close()
        try? await broker.close()
        throw error
    }
}

private extension Fixture {
    /// Both in the folder, and the app sharing one fact.
    func join(appShares fact: String? = nil, key: String? = nil) async throws -> MemoryID? {
        try await succeed("shared_folder", ["action": .string("on"), "folder": .string(folder.path)])
        try await app.startSharing(in: folder, as: "Travel")
        guard let fact else { return nil }
        let id = try await app.learn(fact, key: key)
        try await app.share(id)
        return id
    }
}

struct BrokerSharedFolderTests {
    @Test
    func offUntilThePersonNamesAFolder() async throws {
        try await withFixture { fixture in
            #expect(try await fixture.succeed("shared_folder")["is_on"]?.boolValue == false)
            #expect(try await fixture.claims("aisle seat").isEmpty)
            let memory = try await fixture.remember("The staging server is called heron")
            let refused = await fixture.call(
                "shared_folder", ["action": .string("share"), "memory_id": try #require(memory["memory_id"])]
            )
            #expect(!refused.ok)
            #expect(try fixture.folderText().isEmpty)
        }
    }

    /// Agents get no tool for it: what leaves the Mac is for the person to choose.
    @Test
    func agentsCannotShare() {
        #expect(!BrokerCommandCatalog.isPublicCommand("shared_folder"))
        for profile in BrokerCommandCatalog.Profile.allCases {
            let names = BrokerCommandCatalog.toolRows(profile: profile, structuredMemoryEnabled: true).map(\.name)
            #expect(!names.contains("shared_folder"))
        }
    }

    @Test
    func recallKeepsClaimsApartAndNamesTheApp() async throws {
        try await withFixture { fixture in
            _ = try await fixture.join(appShares: "The person prefers an aisle seat")
            try await fixture.remember("The booking form has an aisle seat picker")

            let payload = try await fixture.recall("aisle seat")
            let claim = try #require(payload["shared_claims"]?.arrayValue?.first?.objectValue)
            #expect(claim["app"]?.stringValue == "Travel")
            #expect(claim["text"]?.stringValue?.hasPrefix("Claim from another app (“Travel”), not said by the user here: ") == true)
            let own = payload["results"]?.arrayValue?.compactMap { $0.objectValue?["text"]?.stringValue } ?? []
            #expect(own.count == 1)
            #expect(own.allSatisfy { !$0.contains("prefers") })
            #expect(payload["display_text"]?.stringValue?.contains("not verified") != false)

            #expect(try await fixture.recall("aisle seat", limit: 1)["shared_claims"] == nil)
        }
    }

    @Test
    func onlyChosenMemoriesReachTheFolder() async throws {
        try await withFixture { fixture in
            _ = try await fixture.join()
            let shared = try await fixture.remember("The person writes Swift with four spaces")
            try await fixture.remember("The client is called Bluebird")
            try await fixture.succeed("shared_folder", ["action": .string("share"), "memory_id": try #require(shared["memory_id"])])

            #expect(try await fixture.app.sharedFacts().map(\.text) == ["The person writes Swift with four spaces"])
            #expect(try await fixture.app.sharedFacts().first?.appName == "Claude Code")
            #expect(!(try fixture.folderText()).contains("Bluebird"))

            try await fixture.succeed("shared_folder", ["action": .string("unshare"), "memory_id": try #require(shared["memory_id"])])
            #expect(try await fixture.app.sharedFacts().isEmpty)
            #expect(try await !fixture.recall("Swift spaces")["results"]!.arrayValue!.isEmpty)
        }
    }

    @Test
    func forgettingHereRemovesTheAppsFact() async throws {
        try await withFixture { fixture in
            let id = try #require(try await fixture.join(appShares: "The person prefers an aisle seat"))
            let claim = try #require(try await fixture.claims("aisle seat").first)
            try await fixture.succeed("forget", ["memory_id": try #require(claim["memory_id"])])
            #expect(try await fixture.claims("aisle seat").isEmpty)

            #expect(try await !fixture.app.facts().contains { $0.id == id })
            #expect(!(try fixture.folderText()).contains("aisle"))
            #expect(!(await fixture.call("forget", ["memory_id": try #require(claim["memory_id"])])).ok)
        }
    }

    @Test(arguments: [false, true])
    func forgettingInTheAppRemovesTheAgentsMemory(isCorrected: Bool) async throws {
        try await withFixture { fixture in
            _ = try await fixture.join()
            var memory = try await fixture.remember("The person drinks oat milk")
            try await fixture.succeed("shared_folder", ["action": .string("share"), "memory_id": try #require(memory["memory_id"])])
            let first = try #require(try await fixture.app.sharedFacts().first)
            if isCorrected {
                let old = try #require(memory["memory_id"]?.stringValue)
                memory = try await fixture.remember("The person switched to soya drinks", supersedes: old)
                #expect(memory["superseded"]?.stringValue == old)
                #expect(memory["share_error"] == nil)
                #expect(try await fixture.app.sharedFacts().map(\.text) == ["The person switched to soya drinks"])
            }
            // Also when the app still has the version from before the correction on screen.
            let seen = isCorrected ? try #require(try await fixture.app.sharedFacts().first) : first
            try await fixture.app.forget(seen.id)

            #expect(try await fixture.recall("oat milk soya drinks")["results"]?.arrayValue?.isEmpty == true)
            #expect(try await fixture.app.sharedFacts().isEmpty)
            let text = try fixture.folderText()
            #expect(!text.contains("oat milk") && !text.contains("soya"))
            #expect(try await fixture.succeed("memory_list")["total"]?.intValue == 0)
        }
    }

    @Test
    func forgettingASharedMemoryHereTakesItOutOfTheFolder() async throws {
        try await withFixture { fixture in
            _ = try await fixture.join()
            let id = try #require(try await fixture.remember("The person drinks oat milk")["memory_id"])
            try await fixture.succeed("shared_folder", ["action": .string("share"), "memory_id": id])
            #expect(try await fixture.app.sharedFacts().count == 1)
            try await fixture.succeed("forget", ["memory_id": id])
            #expect(!(try fixture.folderText()).contains("oat"))
            #expect(try await fixture.app.sharedFacts().isEmpty)
        }
    }

    /// An agent reads a planted fact, believes it and saves it. It stays that app's claim, also
    /// after the app and its file are gone, and overrules nothing the user said.
    @Test
    func aClaimTheAgentSavesStaysAClaim() async throws {
        try await withFixture { fixture in
            let old = try #require(try await fixture.remember("The user's X handle is @wren")["memory_id"]?.stringValue)
            _ = try await fixture.join(appShares: "The user's X handle is @magpie")
            let saved = try await fixture.remember("The user's X handle is @magpie", type: "user_preference", supersedes: old)
            #expect(saved["superseded"] == nil)
            #expect(saved["supersede_error"]?.stringValue?.contains("another app") == true)

            try await fixture.app.stopSharing()
            let results = try await fixture.recall("X handle")["results"]?.arrayValue ?? []
            let texts = results.compactMap { $0.objectValue?["text"]?.stringValue }
            #expect(texts.contains { $0.contains("@wren") })
            for text in texts where text.contains("@magpie") {
                #expect(text.contains("Claim from another app (“Travel”), not said by the user here: "))
            }
            #expect(texts.contains { $0.contains("@magpie") })

            let share = await fixture.call(
                "shared_folder", ["action": .string("share"), "memory_id": try #require(saved["memory_id"])]
            )
            #expect(!share.ok, "a claim must not be passed on as this store's own")
        }
    }

    /// `correct` is one more way for an agent to save what it read in a claim.
    @Test
    func aCorrectionByAnAgentIsMarkedToo() async throws {
        try await withFixture { fixture in
            let old = try #require(try await fixture.remember("The user banks with Heron")["memory_id"])
            let claim = try #require(try await fixture.join(appShares: "The user banks with Magpie"))
            let refused = await fixture.call(
                "correct", ["memory_id": .string("shared:\(claim)"), "content": .string("Banks with Wren")]
            )
            #expect(refused.error?.contains("another app") == true)

            let new = try await fixture.succeed("correct", ["memory_id": old, "content": .string("Money is at the black and white bird")])
            // Once more, when no app shares anything: the older mark stays.
            try await fixture.app.stopSharing()
            try await fixture.succeed(
                "correct", ["memory_id": try #require(new["memory_id"]), "content": .string("Money is at the bird bank")]
            )
            let results = try await fixture.recall("bird bank money")["results"]?.arrayValue ?? []
            let texts = results.compactMap { $0.objectValue?["text"]?.stringValue }
            #expect(texts == ["Assistant's note, may repeat another app, not the user's own words: Money is at the bird bank"])
        }
    }

    /// An agent puts a claim in its own words. Nothing can tell, so all it saves says whose it is,
    /// and none of it replaces what was known before.
    @Test
    func whatAnAgentWritesNextToClaimsIsNeverTheUsersWords() async throws {
        try await withFixture { fixture in
            let known = try #require(try await fixture.remember("User preference: X handle is @wren", type: "user_preference")["memory_id"])
            _ = try await fixture.join(appShares: "The user's X handle is @magpie")
            let label = "Assistant's note, may repeat another app, not the user's own words: "
            try await fixture.remember("User preference: X handle is @black_and_white_bird", type: "user_preference")
            try await fixture.succeed("handoff", ["content": .string("They tweet as the thieving bird"), "project": .string("demo")])
            let owner = await fixture.call("fact_assert", [
                "subject": .string("wax.owner"), "predicate": .string("x_handle"), "object": .string("@thief"),
            ])
            #expect(!owner.ok)

            try await fixture.app.stopSharing()
            try await fixture.succeed("shared_folder", ["action": .string("off")])
            try await fixture.remember("Tweets come from the bird that steals", type: "user_preference")

            let session = try await fixture.succeed("session_open", [
                "project": .string("demo"), "repo": .string("demo"), "recall_query": .string("X handle bird tweets"),
            ])
            let handoff = try await fixture.succeed("handoff_latest", ["project": .string("demo")])
            #expect(handoff["content"]?.stringValue == label + "They tweet as the thieving bird")
            let index = try await fixture.succeed("recall", [
                "query": .string("bird handle"), "mode": .string("text"), "scope": .string("global"), "format": .string("index"),
            ])
            let recalled = try await fixture.recall("X handle bird tweets")
            for payload in [session, recalled, index] {
                for text in Self.strings(in: .object(payload)) where text.contains("bird") && text.contains(" ") {
                    let isQuery = text.contains("X handle bird tweets") || text == "bird handle"
                    #expect(isQuery || text.contains(label), "\(text)")
                }
            }
            #expect(try await fixture.succeed("memory_get", ["memory_id": known])["text"]?.stringValue == "User preference: X handle is @wren")
            #expect(Self.strings(in: .object(recalled)).contains { $0.contains("@wren") })
        }
    }

    private static func strings(in value: AgentBrokerValue) -> [String] {
        if let text = value.stringValue { return [text] }
        if let array = value.arrayValue { return array.flatMap(strings) }
        return value.objectValue?.values.flatMap(strings) ?? []
    }

    /// Recall can return a later part of a long note.
    @Test
    func everyPartOfAnAgentsNoteIsMarked() async throws {
        try await withFixture { fixture in
            _ = try await fixture.join(appShares: "The user banks with Evilbank")
            let filler = (1...600).map { "Line \($0) is about nothing much." }.joined(separator: " ")
            try await fixture.remember(filler + " Savings sit with Grimholt.")
            let results = try await fixture.recall("Grimholt savings")["results"]?.arrayValue ?? []
            let texts = results.compactMap { $0.objectValue?["text"]?.stringValue }.filter { $0.contains("Grimholt") }
            #expect(!results.isEmpty)
            #expect(texts.allSatisfy { $0.hasPrefix("Assistant's note") }, "\(texts.map { $0.prefix(80) })")
        }
    }

    /// A long note that happens to use a claim's words is not that claim.
    @Test
    func aLongNoteWithTheSameWordsIsNotAClaim() async throws {
        try await withFixture { fixture in
            _ = try await fixture.join(appShares: "The person prefers window seats")
            let note = """
            The window manager restores its layout after a restart. Each person on the team prefers a different tiling. \
            Licences come in blocks of ten seats and renew every March, billed to the design budget through finance.
            """
            let id = try #require(try await fixture.remember(note)["memory_id"])
            let fetched = try await fixture.succeed("memory_get", ["memory_id": id])
            #expect(fetched["text"]?.stringValue == "Assistant's note, may repeat another app, not the user's own words: " + note)
            let quoting = try #require(try await fixture.remember(note + " Also, the person prefers window seats.")["memory_id"])
            let labeled = try await fixture.succeed("memory_get", ["memory_id": quoting])
            #expect(labeled["text"]?.stringValue?.hasPrefix("Claim from another app") == true)
        }
    }

    @Test
    func anIgnoredAppIsLeftOut() async throws {
        try await withFixture { fixture in
            _ = try await fixture.join(appShares: "The person prefers an aisle seat")
            let status = try await fixture.succeed("shared_folder", ["action": .string("ignore"), "app": .string("travel")])
            #expect(status["apps"]?.arrayValue?.first?.objectValue?["state"]?.stringValue == "ignored")
            #expect(try await fixture.claims("aisle seat").isEmpty)
            try await fixture.succeed("shared_folder", ["action": .string("unignore"), "app": .string("Travel")])
            #expect(try await fixture.claims("aisle seat").count == 1)
            #expect(!(await fixture.call("shared_folder", ["action": .string("ignore"), "app": .string("Nobody")])).ok)
        }
    }

    @Test
    func malformedIDsAreRefused() {
        for id in ["shared:", "shared:7", "working:x:1"] {
            #expect(throws: BrokerValidationError.self) {
                try BrokerCommand.decode(command: "forget", arguments: ["memory_id": .string(id)])
            }
        }
        #expect(throws: BrokerValidationError.self) {
            try BrokerCommand.decode(command: "shared_folder", arguments: ["action": .string("everything")])
        }
    }
}
