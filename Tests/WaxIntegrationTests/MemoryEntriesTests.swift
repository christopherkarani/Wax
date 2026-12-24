import Foundation
import Testing
import Wax
import WaxCore
import WaxTestSupport

/// Facts, corrections, users and forgetting through the public API, and through
/// `MemoryOrchestrator.perform(_:)` for what a background writer does.
private enum Entries {
    static func config(vectors: Bool = true) -> Memory.Config {
        vectors
            ? Memory.Config(embedding: .custom(SeededHashEmbedder(dimensions: 16)))
            : Memory.Config(enableVectorSearch: false)
    }

    static func withMemory(
        vectors: Bool = true,
        _ body: @Sendable (Memory, URL) async throws -> Void
    ) async throws {
        try await TempFiles.withTempFile { url in
            let memory = try await Memory(at: url, config: config(vectors: vectors))
            try await body(memory, url)
            // Already closed when the body reopened the store.
            try? await memory.close()
        }
    }

    /// Runs `body` on the store after closing `memory` and opening it again.
    static func reopening(
        _ memory: Memory,
        at url: URL,
        _ body: @Sendable (Memory) async throws -> Void
    ) async throws {
        try await memory.close()
        let reopened = try await Memory(at: url, config: config())
        try await body(reopened)
        try await reopened.close()
    }

    static func found(_ memory: Memory, _ query: String) async throws -> [String] {
        try await memory.recall(query, options: .init(limit: 20)).items.map(\.text)
    }

    /// Every string the store returns through any reading call.
    static func everythingReadable(_ memory: Memory, _ query: String) async throws -> String {
        var texts = try await found(memory, query)
        texts += try await memory.recall(query, options: .init(limit: 20, mode: .textOnly)).items.map(\.text)
        texts += try await memory.entries(limit: 1_000).map(\.text)
        for fact in try await memory.facts(includeOutdated: true) {
            texts.append(fact.text)
            texts += fact.sources.compactMap(\.quote)
        }
        return texts.joined(separator: "\n")
    }

    static func longText(ending: String) -> String {
        (0..<1_200).map { "word\($0 % 97)x\($0)" }.joined(separator: " ") + " " + ending
    }

    static func day(_ day: Int) -> Date {
        Date(timeIntervalSince1970: 1_700_000_000 + Double(day) * 86_400)
    }
}

// MARK: - Facts

@Test func aFactWithTheSameKeyTakesOverAndTheOldOneStaysAsHistory() async throws {
    try await Entries.withMemory { memory, url in
        try await memory.learn("Lives in Lisbon", key: "home city", since: Entries.day(0))
        let said = try await memory.remember("We finally moved. I live in Utrecht now.")
        let home = try await memory.learn(
            "Lives in Utrecht", key: "Home City ", from: [.init(said, quote: "i live in utrecht now")]
        )

        let check: @Sendable (Memory) async throws -> Void = { memory in
            let current = try await memory.facts()
            #expect(current.map(\.text) == ["Lives in Utrecht"])
            #expect(current.first?.id == home)
            #expect(current.first?.sources == [.init(said, quote: "I live in Utrecht now")])
            let history = try await memory.facts(key: "home city", includeOutdated: true)
            #expect(history.map(\.text) == ["Lives in Lisbon", "Lives in Utrecht"])
            #expect(history.map(\.isCurrent) == [false, true])
            #expect(history[0].validTo == history[1].validFrom)
            let found = try await Entries.found(memory, "Lives in Lisbon Utrecht")
            #expect(found.contains("Lives in Utrecht"))
            #expect(!found.contains("Lives in Lisbon"))
        }
        try await check(memory)
        try await Entries.reopening(memory, at: url, check)
    }
}

@Test func aFactOlderThanTheCurrentOneIsKeptAsOutdated() async throws {
    try await Entries.withMemory { memory, _ in
        try await memory.learn("Works at Acme", key: "job", since: Entries.day(10))
        let old = try await memory.learn("Works at Initech", key: "job", since: Entries.day(1))
        #expect(try await memory.facts().map(\.text) == ["Works at Acme"])
        let history = try await memory.facts(key: "job", includeOutdated: true)
        #expect(history.map(\.text) == ["Works at Initech", "Works at Acme"])
        #expect(history.first?.validTo == Entries.day(10))
        // Hearing the old news again adds nothing.
        #expect(try await memory.learn("works at initech", key: "job", since: Entries.day(2)) == old)
        #expect(try await memory.facts(includeOutdated: true).count == 2)
    }
}

@Test func factsWithoutAKeyAreTrueTogether() async throws {
    try await Entries.withMemory { memory, _ in
        let nuts = try await memory.learn("Allergic to nuts")
        try await memory.learn("Allergic to shellfish")
        #expect(try await memory.learn("allergic to nuts ") == nuts)
        #expect(Set(try await memory.facts().map(\.text)) == ["Allergic to nuts", "Allergic to shellfish"])
    }
}

@Test func aFactHeardTwiceSurvivesForgettingOneSource() async throws {
    try await Entries.withMemory { memory, _ in
        let first = try await memory.remember("I'm vegetarian, by the way.")
        let second = try await memory.remember("No bacon please, I'm vegetarian.")
        let old = try await memory.learn("Is vegetarian", key: "diet", from: [.init(first)])
        try await memory.learn("Is vegetarian", key: "diet", from: [.init(second)])
        #expect(try await memory.facts().first?.sources.map(\.id) == [first, second])

        try await memory.forget(first)
        #expect(try await memory.facts().map(\.text) == ["Is vegetarian"])
        try await memory.forget(second)
        #expect(try await memory.facts(includeOutdated: true).isEmpty)
        // The first version's ID still names it, and forgetting twice is fine.
        try await memory.forget(old)
    }
}

@Test func aQuoteMustBeInItsSource() async throws {
    try await Entries.withMemory { memory, _ in
        let said = try await memory.remember("I like tea.")
        await #expect(throws: Memory.EntryError.quoteNotFound("I like coffee", in: said)) {
            try await memory.learn("Likes coffee", from: [.init(said, quote: "I like coffee")])
        }
        let unknown = MemoryID(uuid: UUID())
        await #expect(throws: Memory.EntryError.notFound(unknown)) {
            try await memory.learn("Likes coffee", from: [.init(unknown)])
        }
        await #expect(throws: Memory.EntryError.emptyText) { try await memory.learn(" \n") }
        #expect(try await memory.facts().isEmpty)
        // A refused call leaves the store writable.
        try await memory.learn("Likes tea", from: [.init(said, quote: "like tea")])
        #expect(try await memory.facts().count == 1)
    }
}

@Test func concurrentFactsForOneKeyLeaveOneCurrent() async throws {
    try await Entries.withMemory { memory, _ in
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<12 {
                group.addTask {
                    try await memory.learn("Mood is \(index)", key: "mood")
                    try await memory.remember("Message \(index)")
                }
            }
            try await group.waitForAll()
        }
        #expect(try await memory.facts(key: "mood").count == 1)
        #expect(try await memory.facts(key: "mood", includeOutdated: true).count == 12)
        #expect(try await memory.entries().count == 12)
    }
}

// MARK: - Correcting

@Test func correctingAFactKeepsTheOldVersionAndItsID() async throws {
    try await Entries.withMemory { memory, url in
        let said = try await memory.remember("I live in Utrecht now.")
        let home = try await memory.learn("Lives in Utrecht", key: "home city", from: [.init(said, quote: "live in Utrecht")])
        let better = try await memory.correct(home, to: "Lives in Utrecht, near the station")
        // Through the first ID, which is no longer the current version.
        let best = try await memory.correct(home, to: "Lives in Utrecht, by the canal")
        #expect(Set([home, better, best]).count == 3)

        try await Entries.reopening(memory, at: url) { memory in
            let current = try await memory.facts(key: "home city")
            #expect(current.map(\.text) == ["Lives in Utrecht, by the canal"])
            #expect(current.first?.isCorrectedByPerson == true)
            #expect(current.first?.sources == [.init(said, quote: "live in Utrecht")])
            #expect(try await memory.facts(includeOutdated: true).count == 3)
            try await memory.forget(better)
            #expect(try await memory.facts(includeOutdated: true).isEmpty)
        }
    }
}

@Test func correctingAMemoryKeepsItsPlaceAndDate() async throws {
    try await Entries.withMemory { memory, url in
        let first = try await memory.remember("Dentist on Tuesday", metadata: ["source": "chat"])
        try await Task.sleep(for: .milliseconds(5))
        let second = try await memory.remember("Buy milk")
        let savedAt = try await memory.entries().last?.savedAt
        let fixed = try await memory.correct(first, to: "Dentist on Wednesday")

        let check: @Sendable (Memory) async throws -> Void = { memory in
            let entries = try await memory.entries()
            #expect(entries.map(\.id) == [second, fixed])
            #expect(entries.last?.text == "Dentist on Wednesday")
            #expect(entries.last?.savedAt == savedAt)
            #expect(entries.last?.metadata["source"] == "chat")
            let results = try await memory.recall("Dentist")
            #expect(results.items.contains { $0.memoryID == fixed })
            #expect(!results.items.contains { $0.text.contains("Tuesday") })
        }
        try await check(memory)
        #expect(try await memory.correct(fixed, to: "Dentist on Wednesday") == fixed)
        try await Entries.reopening(memory, at: url, check)
    }
}

/// Two saves often share a millisecond. Storing the older one again must not move it up.
@Test func memoriesSavedInOneMillisecondKeepTheirPlaces() async throws {
    try await TempFiles.withTempFile { url in
        var config = OrchestratorConfig.default
        config.enableVectorSearch = false
        let store = try await MemoryOrchestrator(at: url, config: config)
        var ids: [MemoryID] = []
        for text in ["I live in Utrecht. It rains.", "Dentist on Tuesday", "Buy milk"] {
            let id = MemoryID()
            ids.append(id)
            try await store.remember(text, metadata: [
                MemoryID.metadataKey: id.description,
                MemoryMetadataKeys.createdAtMs: "1700000000000",
            ])
        }
        let fixed = try #require(try await store.perform(
            .correct(ids[1], text: "Dentist on Wednesday", user: nil, resolvesRelativeDates: false)
        ).first?.id)
        let fact = try #require(try await store.perform(.learn(FactDraft(
            statement: "Lives in Utrecht",
            sources: [.init(id: ids[0], location: .quote("I live in Utrecht."))],
            writer: "test"
        ))).first?.id)
        try await store.perform(.forget(fact, user: nil))

        func check(_ store: MemoryOrchestrator) async throws {
            let all = try await store.memories(user: nil, limit: 10, before: nil)
            #expect(all.map(\.id) == [ids[2], fixed, ids[0]])
            #expect(all.last?.text.contains("Utrecht") == false)
            var paged: [MemoryID] = []
            while let next = try await store.memories(user: nil, limit: 1, before: paged.last).first {
                paged.append(next.id)
                guard paged.count <= 3 else { break }
            }
            #expect(paged == all.map(\.id))
        }
        try await check(store)
        try await store.close()
        let reopened = try await MemoryOrchestrator(at: url, config: config)
        try await check(reopened)
        try await reopened.close()
    }
}

@Test func aLongMemoryIsCorrectedAndForgottenWithItsChunks() async throws {
    try await Entries.withMemory { memory, _ in
        let long = try await memory.remember(Entries.longText(ending: "zanzibar"))
        #expect(try await memory.recall("zanzibar").items.first?.memoryID == long)
        let fixed = try await memory.correct(long, to: Entries.longText(ending: "madagascar"))
        #expect(try await Entries.everythingReadable(memory, "zanzibar").contains("zanzibar") == false)
        #expect(try await memory.recall("madagascar").items.first?.memoryID == fixed)
        try await memory.forget(long)
        #expect(try await memory.entries().isEmpty)
        #expect(try await Entries.everythingReadable(memory, "madagascar").contains("madagascar") == false)
    }
}

// MARK: - Forgetting

@Test func forgettingAFactCutsTheWordsItCameFrom() async throws {
    try await Entries.withMemory { memory, url in
        let said = try await memory.remember(
            "Call me Sam. My diagnosis is asthma. As I said, MY DIAGNOSIS IS ASTHMA. I run on Sundays."
        )
        let health = try await memory.learn("Has asthma", from: [.init(said, quote: "My diagnosis is asthma")])
        let runs = try await memory.learn("Runs on Sundays", from: [.init(said, quote: "I run on Sundays")])
        let name = try await memory.learn("Is called Sam", from: [.init(said, quote: "Call me Sam")])
        try await memory.forget(health)

        let check: @Sendable (Memory) async throws -> Void = { memory in
            let readable = try await Entries.everythingReadable(memory, "diagnosis asthma Sam Sundays")
            #expect(!readable.lowercased().contains("asthma"))
            #expect(!readable.lowercased().contains("diagnosis"))
            let entry = try #require(try await memory.entries().first)
            #expect(entry.id == said)
            #expect(entry.text == "Call me Sam. . As I said, . I run on Sundays.")
            let facts = try await memory.facts()
            #expect(Set(facts.map(\.id)) == [runs, name])
            #expect(facts.first { $0.id == runs }?.sources == [.init(said, quote: "I run on Sundays")])
        }
        try await check(memory)
        try await Entries.reopening(memory, at: url) { memory in
            try await check(memory)
            // Cut again, in the version that already has a gap.
            try await memory.forget(runs)
            let entry = try #require(try await memory.entries().first)
            #expect(!entry.text.contains("Sundays"))
            #expect(try await memory.facts().map(\.id) == [name])
            // The memory goes with its last words.
            try await memory.forget(said)
            #expect(try await memory.facts().isEmpty)
            #expect(try await memory.entries().isEmpty)
        }
    }
}

@Test func forgettingAFactAlsoCutsTheHiddenVersionsOfItsSource() async throws {
    try await Entries.withMemory { memory, _ in
        let said = try await memory.remember("Hi there. My pin is 4321.")
        let pin = try await memory.learn("Pin is 4321", from: [.init(said, quote: "pin is 4321")])
        let fixed = try await memory.correct(said, to: "Hello there. My pin is 4321.")
        #expect(try await memory.facts().map(\.id) == [pin])
        try await memory.forget(pin)
        let entries = try await memory.entries()
        #expect(entries.map(\.id) == [fixed])
        #expect(try await Entries.everythingReadable(memory, "pin 4321").contains("4321") == false)
    }
}

@Test func forgettingAFactWithoutAQuoteForgetsItsMessage() async throws {
    try await Entries.withMemory { memory, _ in
        let said = try await memory.remember("My cat is called Miso and my dog is Ramen")
        let other = try await memory.remember("Nothing to do with pets")
        let cat = try await memory.learn("Has a cat, Miso", from: [.init(said)])
        try await memory.learn("Has a dog, Ramen", from: [.init(said, quote: "my dog is Ramen")])
        try await memory.forget(cat)
        #expect(try await memory.entries().map(\.id) == [other])
        #expect(try await memory.facts(includeOutdated: true).isEmpty)
    }
}

@Test func aMessageWithNothingButTheQuoteGoesWithIt() async throws {
    try await Entries.withMemory { memory, _ in
        let said = try await memory.remember("I live in Utrecht!")
        let home = try await memory.learn("Lives in Utrecht", from: [.init(said, quote: "I live in Utrecht")])
        try await memory.forget(home)
        #expect(try await memory.entries().isEmpty)
        await #expect(throws: Memory.EntryError.self) { try await memory.correct(said, to: "x") }
    }
}

@Test func quotesAreCutWithTheDateWaxAdded() async throws {
    try await Entries.withMemory { memory, _ in
        let said = try await memory.remember(
            "Hello Kim. I saw a doctor yesterday about my knee. Bye.",
            metadata: [Memory.RelativeDates.observedAtKey: "2023-08-22"]
        )
        let quote = "I saw a doctor yesterday about my knee"
        let doctor = try await memory.learn("Saw a doctor", from: [.init(said, quote: quote)])
        try await memory.forget(doctor)
        let readable = try await Entries.everythingReadable(memory, "doctor yesterday knee Aug")
        #expect(!readable.contains("doctor") && !readable.contains("Aug"))
        #expect(readable.contains("Hello Kim"))
    }
}

@Test func forgettingUnknownIDsThrowsAndForgettingTwiceDoesNot() async throws {
    try await Entries.withMemory { memory, _ in
        let unknown = MemoryID(uuid: UUID())
        await #expect(throws: Memory.EntryError.notFound(unknown)) { try await memory.forget(unknown) }
        let said = try await memory.remember("Forget me")
        try await memory.forget(said)
        try await memory.forget(said)
        #expect(try await memory.entries().isEmpty)
        // Saying it again is a new memory.
        #expect(try await memory.remember("Forget me") != said)
        #expect(try await memory.entries().count == 1)
    }
}

// MARK: - Users

@Test func usersNeverSeeEachOther() async throws {
    try await Entries.withMemory { memory, url in
        let ana = memory.user("ana")
        let ben = memory.user("ben")
        let mine = try await memory.remember("The gate code is 1111")
        let anas = try await ana.remember("The gate code is 2222")
        let bensFrame = try await ben.save("The gate code is 3333")
        try await ana.learn("Allergic to nuts", key: "allergy")
        try await ben.learn("Allergic to cats", key: "allergy")

        for (person, code) in [(memory, "1111"), (ana, "2222"), (ben, "3333")] {
            let readable = try await Entries.everythingReadable(person, "gate code allergic")
            for other in ["1111", "2222", "3333"] {
                #expect(readable.contains(other) == (other == code))
            }
        }
        #expect(try await memory.facts().isEmpty)
        #expect(try await ana.facts().map(\.text) == ["Allergic to nuts"])
        await #expect(throws: Memory.EntryError.notFound(anas)) { try await memory.forget(anas) }
        await #expect(throws: Memory.EntryError.notFound(mine)) { try await ana.correct(mine, to: "x") }
        await #expect(throws: Memory.EntryError.notFound(anas)) { try await ben.learn("x", from: [.init(anas)]) }
        await #expect(throws: WaxError.self) { try await ana.delete(frameID: bensFrame) }

        try await ana.forgetEverything()
        #expect(try await ana.entries().isEmpty)
        #expect(try await ana.facts(includeOutdated: true).isEmpty)
        try await Entries.reopening(memory, at: url) { memory in
            #expect(try await memory.entries().map(\.id) == [mine])
            #expect(try await memory.user("ben").facts().count == 1)
            #expect(try await memory.user("ana").entries().isEmpty)
            try await memory.forgetEverything()
            #expect(try await memory.entries().isEmpty)
            #expect(try await memory.user("ben").entries().count == 1)
        }
    }
}

@Test func anEmptyUserIDIsRefusedEverywhere() async throws {
    try await Entries.withMemory { memory, _ in
        try await memory.remember("Default person's secret")
        let nobody = memory.user(" ")
        await #expect(throws: Memory.EntryError.emptyUserID) { try await nobody.remember("x") }
        await #expect(throws: Memory.EntryError.emptyUserID) { try await nobody.save("x") }
        await #expect(throws: Memory.EntryError.emptyUserID) { try await nobody.save("x", "y") }
        await #expect(throws: Memory.EntryError.emptyUserID) { try await nobody.learn("x") }
        await #expect(throws: Memory.EntryError.emptyUserID) { try await nobody.recall("secret") }
        await #expect(throws: Memory.EntryError.emptyUserID) { try await nobody.entries() }
        await #expect(throws: Memory.EntryError.emptyUserID) { try await nobody.facts() }
        await #expect(throws: Memory.EntryError.emptyUserID) { try await nobody.forgetEverything() }
        #expect(try await memory.entries().count == 1)
    }
}

@Test(arguments: [true, false])
func aQuietUserIsFoundAmongAnothersManyMatches(vectors: Bool) async throws {
    try await Entries.withMemory(vectors: vectors) { memory, _ in
        let loud = memory.user("loud")
        try await loud.importDocuments((0..<3_000).map { (text: "garden plan \($0)", metadata: [:]) })
        let quiet = memory.user("quiet")
        let id = try await quiet.remember("One long sentence that only mentions the garden near its end")
        #expect(try await quiet.recall("garden plan").items.map(\.memoryID) == [id])
        #expect(try await memory.recall("garden plan").items.isEmpty)
    }
}

// MARK: - Keep on device

@Test func whatComesFromAKeptMemoryIsKeptToo() async throws {
    try await TempFiles.withTempFile { url in
        let memory = try await Memory(at: url, config: Entries.config())
        let said = try await memory.remember("My salary is 90k, and I like jazz", keepOnDevice: true)
        let salary = try await memory.learn("Earns 90k", key: "salary", from: [.init(said, quote: "salary is 90k")])
        try await memory.correct(salary, to: "Earns 95k")
        #expect(try await memory.facts(includeOutdated: true).map(\.isKeptOnDevice) == [true, true])
        #expect(try await memory.entries().map(\.isKeptOnDevice) == [true])
        try await memory.forget(salary)
        try await memory.close()

        let wax = try await Wax.open(at: url)
        let frames = await wax.frameMetas()
        #expect(frames.contains { $0.kind == EntryMetadata.closeKind })
        #expect(frames.contains { $0.kind == EntryMetadata.forgetKind })
        #expect(frames.contains { $0.kind == EntryMetadata.redactKind })
        #expect(frames.filter { $0.metadata != nil && !$0.isDeviceOnly }.isEmpty)
        try await wax.close()
    }
}

// MARK: - Stores from before IDs

@Test func memoriesSavedBeforeIDsCanBeReadCorrectedAndForgotten() async throws {
    try await TempFiles.withTempFile { url in
        let old = try await Memory(at: url, config: Entries.config())
        // `save` writes what it always has: no ID, user or other new key.
        try await old.save("Old memory one")
        try await Task.sleep(for: .milliseconds(3))
        try await old.save("Old memory two", metadata: ["source": "chat"])
        try await old.close()
        let before = try Data(contentsOf: url)

        let memory = try await Memory(at: url, config: Entries.config())
        let entries = try await memory.entries()
        #expect(entries.map(\.text) == ["Old memory two", "Old memory one"])
        #expect(entries.allSatisfy { $0.metadata[MemoryID.metadataKey] == nil })
        #expect(try await memory.recall("Old memory one").items.contains { $0.memoryID == entries[1].id })
        try await memory.close()
        #expect(try Data(contentsOf: url) == before, "reading rewrites nothing")

        let again = try await Memory(at: url, config: Entries.config())
        let fixed = try await again.correct(entries[0].id, to: "New memory two")
        let fact = try await again.learn("One is old", from: [.init(entries[1].id, quote: "memory")])
        #expect(try await again.entries().map(\.id) == [fixed, entries[1].id])
        try await again.forget(fact)
        #expect(try await again.entries().map(\.text) == ["New memory two", "Old one"])
        #expect(try await again.entries().map(\.id) == [fixed, entries[1].id], "cutting words keeps the ID")
        try await again.forget(entries[1].id)
        #expect(try await again.entries().map(\.id) == [fixed])
        try await again.close()
    }
}

@Test func entriesArePagedNewestFirst() async throws {
    try await Entries.withMemory(vectors: false) { memory, _ in
        for index in 0..<7 { try await memory.remember("Entry \(index)") }
        let first = try await memory.entries(limit: 3)
        let second = try await memory.entries(limit: 3, before: first.last?.id)
        let third = try await memory.entries(limit: 3, before: second.last?.id)
        #expect((first + second + third).map(\.text) == (0..<7).reversed().map { "Entry \($0)" })
        #expect(try await memory.entries(limit: 0).isEmpty)
    }
}

@Test func cutWordsStayCutInAVersionHiddenWithoutARecord() async throws {
    try await TempFiles.withTempFile { url in
        var store = try await openStore(url)
        var memory = Memory(orchestrator: store)
        let old = try await store.remember("Old note. The code is 4321.").frameId
        let id = try #require(await store.memoryIDs(ofFrames: [old])[old])
        let fact = try await memory.learn("Code is 4321", from: [.init(id, quote: "code is 4321")])
        let new = try await store.remember("New note.").frameId
        try await store.close()
        let direct = try await Wax.open(at: url)
        try await direct.supersede(supersededId: old, supersedingId: new)
        try await direct.commit()
        try await direct.close()
        store = try await openStore(url)
        memory = Memory(orchestrator: store)
        try await memory.forget(fact)
        #expect(try await memory.entries().map(\.text) == ["New note."])
        try await memory.close()

        let wax = try await Wax.open(at: url)
        let frames = await wax.frameMetas()
        let rewritten = frames.filter { $0.entry(EntryMetadata.redactionsApplied) != nil }
        #expect(rewritten.map { $0.entry(EntryMetadata.redactionsApplied) } == ["14-26"])
        #expect(frames.contains { $0.kind == EntryMetadata.closeKind && $0.entry(EntryMetadata.target) == id.description })
        try await wax.close()
    }
}

// MARK: - Background writers and crashes

@Test func whatWasRememberedSurvivesAnAppThatIsKilled() async throws {
    try await Entries.withMemory { memory, url in
        try await memory.remember("My sister's name is Priya")
        // iOS kills apps without a word: no flush, no close.
        let killed = url.deletingLastPathComponent().appendingPathComponent("\(UUID().uuidString).wax")
        try FileManager.default.copyItem(at: url, to: killed)
        defer { try? FileManager.default.removeItem(at: killed) }

        let reopened = try await Memory(at: killed, config: Entries.config())
        #expect(try await reopened.entries().map(\.text) == ["My sister's name is Priya"])
        #expect(try await Entries.found(reopened, "sister name") == ["My sister's name is Priya"])
        try await reopened.close()
    }
}

@Test func aBackgroundFactFromWordsCorrectedMeanwhileIsNotWritten() async throws {
    try await TempFiles.withTempFile { url in
        let store = try await openStore(url)
        let memory = Memory(orchestrator: store)
        let read = try await memory.remember("Dinner is on Friday.")
        let other = try await memory.remember("Bring wine to the dinner.")
        let corrected = try await memory.correct(read, to: "Dinner is on Saturday.")

        func outcomes(_ sources: [MemoryID]) async throws -> [FactOutcome] {
            try await store.perform(.write(EntryBatch(facts: [
                FactDraft(statement: "Dinner on Friday", sources: sources.map { .init(id: $0) }, writer: "night"),
            ])))
        }
        #expect(try await outcomes([read]) == [.sourcesForgotten])
        #expect(try await memory.facts().isEmpty)
        // What is left of its sources still counts, and so does the corrected version.
        _ = try await outcomes([read, other, corrected])
        #expect(try await memory.facts().first?.sources.map(\.id) == [other, corrected])
        try await memory.close()
    }
}

private func openStore(_ url: URL) async throws -> MemoryOrchestrator {
    var config = OrchestratorConfig.default
    config.enableVectorSearch = false
    return try await MemoryOrchestrator(at: url, config: config)
}

private func draft(_ statement: String, key: String? = nil, from source: MemoryID? = nil) -> FactDraft {
    FactDraft(statement: statement, key: key, sources: source.map { [.init(id: $0)] } ?? [], writer: "test-writer")
}

@Test func aBatchIsWrittenWithItsProgressOrNotAtAll() async throws {
    try await TempFiles.withTempFile { url in
        let store = try await openStore(url)
        let progress = EntryBatch.Progress(name: "nightly", data: Data("page 1".utf8))
        let written = try await store.perform(.write(EntryBatch(
            facts: [draft("Likes tea", key: "drink"), draft("Likes tea", key: "drink")]
                + (0..<20).map { draft("Likes juice \($0)", key: "drink") }
                + [draft("Likes coffee", key: "drink")],
            progress: progress
        )))
        #expect(written.count == 23)
        #expect(written[0].id == written[1].id)
        #expect(try await store.entryProgress(named: "nightly") == progress.data)
        #expect(try await store.entryProgress(named: "other") == nil)
        #expect(try await store.storedFacts().filter(\.isLive).map(\.statement) == ["Likes coffee"])

        await #expect(throws: Memory.EntryError.self) {
            try await store.perform(.write(EntryBatch(
                facts: [draft("Likes water", key: "drink"), draft("Bad", from: MemoryID(uuid: UUID()))],
                progress: .init(name: "nightly", data: Data("page 2".utf8))
            )))
        }
        #expect(try await store.storedFacts().filter(\.isLive).map(\.statement) == ["Likes coffee"])
        #expect(try await store.entryProgress(named: "nightly") == progress.data)

        try await store.perform(.write(EntryBatch(progress: .init(name: "nightly", data: Data("page 3".utf8)))))
        try await store.close()
        let reopened = try await openStore(url)
        #expect(try await reopened.entryProgress(named: "nightly") == Data("page 3".utf8))
        try await reopened.close()
    }
}

@Test func aBackgroundWriterNeverOverrulesAPerson() async throws {
    try await TempFiles.withTempFile { url in
        let store = try await openStore(url)
        let memory = Memory(orchestrator: store)
        let id = try #require(try await store.perform(.write(EntryBatch(facts: [draft("Born in 1980", key: "birth year")]))).first?.id)
        let fixed = try await memory.correct(id, to: "Born in 1981")
        let outcome = try await store.perform(.write(EntryBatch(
            facts: [draft("Born in 1980", key: "birth year"), draft("Born in 1979", key: "birth year")],
            closings: [.init(id: fixed, endMs: 1)]
        )))
        #expect(!outcome.contains { if case .written = $0 { true } else { false } })
        #expect(try await memory.facts().map(\.text) == ["Born in 1981"])
        // The app itself may.
        try await memory.learn("Born in 1982", key: "birth year")
        #expect(try await memory.facts().map(\.text) == ["Born in 1982"])
        try await memory.close()
    }
}

@Test func correctingAMemoryRetiresOnlyWhatABackgroundWriterTookFromIt() async throws {
    try await TempFiles.withTempFile { url in
        let store = try await openStore(url)
        let memory = Memory(orchestrator: store)
        let said = try await memory.remember("My sister Eva visits on Friday")
        try await store.perform(.write(EntryBatch(facts: [draft("Sister is Eva", key: "sister", from: said)])))
        try await memory.learn("Eva visits on Friday", from: [.init(said, quote: "visits on Friday")])
        try await memory.correct(said, to: "My sister Ada visits on Friday")
        #expect(try await memory.facts().map(\.text) == ["Eva visits on Friday"])
        try await memory.close()
    }
}

/// Copies the store file at the last moment before each operation's commit, which is what a
/// crash there would leave, and checks that the copy opens as the store was before it.
@Test func aCrashDuringAnyChangeLeavesTheStoreAsItWas() async throws {
    try await TempFiles.withTempFile { url in
        let store = try await openStore(url)
        let memory = Memory(orchestrator: store)
        let said = try await memory.remember("I live in Utrecht now. Also, hello.")
        let home = try await memory.learn("Lives in Utrecht", key: "home", from: [.init(said, quote: "I live in Utrecht now")])
        let snapshot: @Sendable (Memory) async throws -> [String] = { memory in
            let entries = try await memory.entries().map { "\($0.id) \($0.text)" }
            let facts = try await memory.facts(includeOutdated: true).map { "\($0.id) \($0.text) \($0.isCurrent) \($0.sources)" }
            return entries + facts
        }
        let changes: [@Sendable () async throws -> Void] = [
            { _ = try await memory.learn("Lives in Delft", key: "home") },
            { _ = try await memory.correct(home, to: "Lived in Utrecht") },
            { _ = try await memory.correct(said, to: "I live in Utrecht now. Also, hi.") },
            { try await memory.forget(home) },
            { try await memory.forgetEverything() },
        ]
        for (index, change) in changes.enumerated() {
            let before = try await snapshot(memory)
            let copy = url.deletingPathExtension().appendingPathExtension("crash\(index).wax")
            defer { try? FileManager.default.removeItem(at: copy) }
            await store.setFrameImportCommitHookForTesting {
                try? FileManager.default.copyItem(at: url, to: copy)
            }
            try await change()
            await store.setFrameImportCommitHookForTesting(nil)
            #expect(try await snapshot(memory) != before)

            let recovered = Memory(orchestrator: try await openStore(copy))
            #expect(try await snapshot(recovered) == before, "change \(index)")
            // And it takes the change again.
            try await recovered.remember("After the crash")
            #expect(try await recovered.entries().contains { $0.text == "After the crash" })
            try await recovered.close()
        }
        try await memory.close()
    }
}
