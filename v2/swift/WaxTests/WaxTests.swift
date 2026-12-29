import Foundation
import Testing
import Wax

private func temporary() -> URL {
    FileManager.default.temporaryDirectory.appending(path: "wax-\(UUID().uuidString)")
}

@Test func savesFindsCorrectsAndForgets() async throws {
    let folder = temporary()
    defer { try? FileManager.default.removeItem(at: folder) }
    let wax = try await WaxStore.open(at: folder)
    let said = Date(timeIntervalSince1970: 1_750_000_000.5)
    let ids = try await wax.remember([
        NewMemory(
            "Das Café heißt »Mokka« ☕️, and it opens at eight.", in: "berlin", thread: "t", at: said, key: "k",
            meta: ["stars": 4, "id": 9_007_199_254_740_993, "price": 3.5, "tags": ["coffee", nil, true]]),
        NewMemory("The train to Hamburg leaves from platform 7.", from: .agent),
    ])
    var question = Question("when does the coffee place open?", limit: 1, explain: true)
    question.patience = .seconds(60)
    let answer = try await wax.recall(question)
    let hit = try #require(answer.hits.first)
    #expect(answer.isComplete && answer.hits.count == 1 && answer.took.total > 0)
    #expect(hit.memory.id == ids[0] && hit.memory.at == said && hit.memory.key == "k")
    #expect(hit.memory.meta == ["stars": 4, "id": 9_007_199_254_740_993, "price": 3.5, "tags": ["coffee", nil, true]])
    #expect(hit.text == "Das Café heißt »Mokka« ☕️, and it opens at eight.")
    let asked = Array(question.question.utf8)
    let opens = try #require(hit.why.first { String(decoding: asked[$0.asked], as: UTF8.self) == "open" })
    #expect(hit.memory.text![opens.found] == "opens")
    #expect(abs(hit.why.map(\.share).reduce(0, +) - 1) < 0.001)

    let brief = try await wax.brief(question, tokens: 500, minutesAheadOfUTC: 120)
    let source = try #require(brief.sources.first { $0.memory.id == ids[0] })
    #expect(brief.isComplete && (1...500).contains(brief.tokens) && source.parts.map { source.memory.text![$0] } == [hit.text])
    let number = brief.sources.firstIndex { $0.memory.id == ids[0] }! + 1
    #expect(brief.text.hasPrefix("Sun 15 Jun 2025"))
    #expect(brief.text.contains("[m\(number)] User: Das Café heißt »Mokka« ☕️, and it opens at eight.\n"))

    question.spaces = ["hamburg"]
    #expect(try await wax.recall(question).hits.isEmpty)

    let new = try await wax.correct(ids[0], to: "Café Mokka opens at nine now.")
    #expect(try await wax.history(of: new).map(\.id) == [ids[0], new])
    #expect(try await wax.memory(ids[0])?.isCurrent == false)
    #expect(try await wax.memories(limit: 1).map(\.id) == [new])
    let last = try await wax.memories(limit: 1).last
    #expect(try await wax.memories(before: last).map(\.id) == [ids[1]])

    let gone = try await wax.forget(new)
    #expect(Set(gone.ids) == [ids[0], new] && gone.isComplete)
    #expect(try await wax.settle())
    #expect(try await wax.check() == 0)
    let stats = try await wax.stats()
    #expect(stats.current == 1 && stats.unread == 0 && stats.trouble == nil)
    #expect(try await wax.spaces().map(\.name).contains(""))
}

@Test func knowsTheRulesOfTheUser() async throws {
    let folder = temporary()
    defer { try? FileManager.default.removeItem(at: folder) }
    let wax = try await WaxStore.open(at: folder)
    let ids = try await wax.remember([
        NewMemory("Der Bäcker öffnet um 7. Always answer in German, please.", in: "berlin"),
        NewMemory("Always answer in English.", from: .agent, in: "berlin"),
        NewMemory("I like tea.", in: "home"),
    ])
    let rule = try #require(try await wax.rules().first)
    #expect(rule.id == ids[0] && rule.parts.map { rule.memory.text![$0] } == ["Always answer in German, please."])
    let brief = try await wax.brief("When does the baker open?")
    #expect(brief.sources.map(\.isRule) == [true, false, false, false] && brief.sources[1].memory.id == ids[0])
    var question = Question("the baker")
    question.wide = true
    #expect(try await wax.brief(question, rulesIn: []).sources.count == 3)
    try await wax.setRule(true, for: ids[2])
    #expect(try await wax.rules(in: "home").map(\.id) == [ids[2]])
    try await wax.setRule(false, for: ids[0])
    #expect(try await wax.rules().map(\.id) == [ids[2]])
    let wish = try await wax.remember("The user wants short answers.", from: .agent, in: "home", isRule: true)
    #expect(try await wax.suggestions().map(\.id) == [wish])
    #expect(try await wax.suggestions(in: "berlin").isEmpty)
    let agreed = try await wax.setRule(true, for: wish)
    #expect(agreed != wish)
    #expect(try await wax.rules(in: "home").map(\.id) == [agreed, ids[2]])
    #expect(try await wax.suggestions().isEmpty)
}

@Test func saysWhatIsWrong() async throws {
    let folder = temporary()
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data("mine".utf8).write(to: folder.appending(path: "notes.txt"))
    await #expect { _ = try await WaxStore.open(at: folder) } throws: { ($0 as? WaxError)?.kind == .notAStore }
    let wax = try await WaxStore.open(at: folder.appending(path: "a.wax"))
    await #expect { try await wax.correct(UUID(), to: "x") } throws: { ($0 as? WaxError)?.kind == .notFound }
    #expect(try await wax.memory(UUID()) == nil)
}

@Test func canBePaused() async throws {
    let wax = try await WaxStore.open(at: temporary())
    try await wax.remember("The rent is due on the first.")
    await withCheckedContinuation { paused in wax.pause { paused.resume() } }
    let error = await #expect(throws: WaxError.self) { try await wax.remember("Too late.") }
    #expect(error?.kind == .paused)
    wax.resume()
    #expect(try await wax.recall("rent").hits.count == 1)
    // The last one counts, however quickly they follow each other.
    for _ in 0..<200 {
        wax.pause()
        wax.resume()
        _ = try await wax.stats()
        wax.resume()
        await withCheckedContinuation { paused in wax.pause { paused.resume() } }
        await #expect(throws: WaxError.self) { try await wax.stats() }
        wax.resume()
    }
}

@Test func sharesWithAnotherDevice() async throws {
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let mac = try await WaxStore.open(at: folder.appending(path: "mac.wax"))
    let phone = try await WaxStore.open(at: folder.appending(path: "phone.wax"))
    let shared = folder.appending(path: "a folder")
    try await mac.remember("The boat is called Seabird.")
    #expect(try await mac.sharing() == nil)
    let code = try await mac.share(through: shared, as: "Mac").code
    await #expect(throws: WaxError.self) { try await phone.join(shared, code: "hello", as: "Phone") }
    try await phone.join(shared, code: code, as: "Phone")
    try await mac.sync()
    let harbour = try await phone.remember("The harbour closes at ten.")
    try await phone.sync()
    try await mac.sync()
    #expect(try await Set(mac.memories().map(\.text)) == ["The boat is called Seabird.", "The harbour closes at ten."])
    try await phone.forget(harbour)
    let done = try #require(try await phone.sync())
    #expect(done.isClean && done.devices.map(\.name) == ["Phone", "Mac"] && done.devices[1].toForget > 0)
    try await mac.sync()
    #expect(try await mac.memories().map(\.text) == ["The boat is called Seabird."])
    try await phone.remove(done.devices[1])
    #expect(try await phone.sharing()?.devices.map(\.name) == ["Phone"])
    try await phone.stopSharing()
    #expect(try await phone.sharing() == nil)
}

@Test func aTeamRemembersTogether() async throws {
    let top = temporary()
    defer { try? FileManager.default.removeItem(at: top) }
    let ana = try await WaxStore.open(at: top.appending(path: "ana"))
    let ben = try await WaxStore.open(at: top.appending(path: "ben"))
    let place = top.appending(path: "garden")
    let shed = try await ana.remember("The shed key is under the blue pot.", in: "beds")
    try await ana.remember("Ana is moving house.")
    let garden = try await ana.beginTeam("Garden", as: "Ana", through: place)
    #expect(try await garden.memories().isEmpty)
    let copies = try await ana.share([shed], with: garden)
    #expect(try await ana.copies(of: shed).map(\.id) == copies)
    try await garden.sync()

    await #expect(throws: WaxError.self) { try await ben.joinTeam("hello", as: "Ben", folder: place) }
    let theirs = try await ben.joinTeam(garden.invitation(), as: "Ben", folder: place)
    try await theirs.remember("The hose leaks at the tap.")
    try await theirs.sync()
    try await garden.sync()
    try await ben.settle()
    try await theirs.settle()
    #expect(try await ben.teams() == [theirs])
    var question = Question("where is the key of the shed?", limit: 1)
    let found = try #require(try await ben.recall(question).hits.first?.memory)
    #expect((found.who, found.by, found.team, found.space) == (.member, "Ana", "Garden", "beds"))
    #expect(try await ben.brief(question).text.contains("Teammate \"Ana\": The shed key"))
    question.onlyOwn = true
    #expect(try await ben.recall(question).hits.isEmpty)
    #expect(try await garden.memories().map(\.by) == ["Ben", "Ana"])
    #expect(try await garden.sharing()?.devices.map(\.name) == ["Ana", "Ben"])

    try await ana.forget(shed)
    try await garden.sync()
    #expect(try await theirs.sync()?.erased == 1)
    let new = try await garden.renew(through: top.appending(path: "again"))
    #expect(try await theirs.invitation() != new)
    #expect(try await ben.leave(theirs))
    #expect(try await ben.teams().isEmpty)
    await #expect(throws: WaxError.self) { try await theirs.memories() }
}

@Test func manyTasksAtOnce() async throws {
    let folder = temporary()
    defer { try? FileManager.default.removeItem(at: folder) }
    let wax = try await WaxStore.open(at: folder)
    try await withThrowingTaskGroup(of: Void.self) { group in
        for i in 0..<100 {
            group.addTask {
                try await wax.remember("Box \(i) is on shelf \(i % 7).")
                _ = try await wax.recall("where is box \(i)?")
            }
        }
        try await group.waitForAll()
    }
    #expect(try await wax.stats().current == 100)
}

@Test func takesOddTimesAndStopsWhenCancelled() async throws {
    let folder = temporary()
    defer { try? FileManager.default.removeItem(at: folder) }
    let wax = try await WaxStore.open(at: folder)
    try await wax.remember([
        NewMemory("One.", at: .distantPast), NewMemory("Two.", at: Date(timeIntervalSince1970: .infinity)),
    ])
    #expect(try await wax.settle(patience: .seconds(Int64.max)))
    #expect(try await wax.memories().map(\.text) == ["Two.", "One."])
    let late = Task {
        while !Task.isCancelled { await Task.yield() }
        try await wax.remember("Three.")
    }
    late.cancel()
    await #expect(throws: CancellationError.self) { try await late.value }
    #expect(try await wax.stats().ever == 2)
}
