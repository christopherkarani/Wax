import Foundation
import Testing
@testable import Wax
import WaxCore
import WaxTestSupport

/// `Mutex` needs macOS 15, and Wax supports 14.
private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func withLock<Result>(_ body: (inout Value) throws -> Result) rethrows -> Result {
        try lock.withLock { try body(&value) }
    }
}

/// Answers each prompt with what `answer` makes of its new messages.
private final class ScriptedModel: FactModel {
    let name = "scripted"
    private let answer: @Sendable (_ messages: [String], _ call: Int) throws -> String
    private let revision: @Sendable (_ prompt: String) async -> String
    private let calls = Locked<[String]>([])

    init(
        revision: @escaping @Sendable (_ prompt: String) async -> String = { _ in "BOTH" },
        _ answer: @escaping @Sendable (_ messages: [String], _ call: Int) throws -> String
    ) {
        self.revision = revision
        self.answer = answer
    }

    /// The prompts about chats.
    var prompts: [String] { calls.withLock { $0 } }

    func reply(instructions: String, prompt: String) async throws -> String {
        if instructions == FactRevision.instructions { return await revision(prompt) }
        if instructions == FactRevision.kindInstructions {
            let fact = prompt.prefix { !$0.isNewline }
            return fact.contains("home") ? "HOME" : fact.contains("nurse") ? "JOB" : "OTHER"
        }
        let call = calls.withLock { $0.append(prompt); return $0.count }
        let new = prompt.components(separatedBy: "New messages:\n").last ?? ""
        return try answer(new.split(separator: "\n").filter { $0.hasPrefix("[") }.map(String.init), call)
    }

    /// One fact per message, which repeats it.
    static let echo: @Sendable ([String], Int) -> String = { messages, _ in
        messages.enumerated().map { index, line in
            let text = line.components(separatedBy: ": ").dropFirst().joined(separator: ": ")
            return "\(index + 1) | \(text) | User said \(text.lowercased())"
        }.joined(separator: "\n")
    }
}

private struct Killed: Error {}

private func openStore(_ url: URL) async throws -> MemoryOrchestrator {
    var config = OrchestratorConfig.default
    config.enableVectorSearch = false
    return try await MemoryOrchestrator(at: url, config: config)
}

private func writer(_ store: MemoryOrchestrator, _ model: ScriptedModel, messages: Int = 10) -> FactWriter {
    FactWriter(lease: StoreLease(pinned: store), model: model, limits: .init(messages: messages))
}

private func window(_ texts: [String], speaker: String? = "User") -> FactWindow {
    FactWindow(user: nil, earlier: [], messages: texts.map {
        .init(id: MemoryID(), speaker: speaker, text: $0, savedAtMs: 0, isFromPerson: true)
    })
}

@Test func aFactLinksToTheWordsItCameFromAndTheChatIsKept() async throws {
    try await TempFiles.withTempFile { url in
        let store = try await openStore(url)
        let memory = Memory(orchestrator: store)
        let said = try await memory.remember("Big news. We finally moved, I live in Utrecht now!")
        let model = ScriptedModel { _, _ in "1 | i live in Utrecht now | User lives in Utrecht." }
        let report = try await writer(store, model).run()
        #expect(report == .init(windows: 1, written: 1, isFinished: true))
        let fact = try #require(try await memory.facts().first)
        #expect(fact.text == "User lives in Utrecht.")
        #expect(fact.sources == [.init(said, quote: "I live in Utrecht now")])
        #expect(try await memory.entries().map(\.id) == [said])
        #expect(try await store.storedFacts().first?.writer == "scripted/\(FactPrompt.version)")
        try await memory.close()
    }
}

@Test func factsThatTheChatDoesNotSupportAreDropped() throws {
    let chat = window(["I ran 5 miles with Eva on Friday.", "It’s my “best” time yet, 42:10!"])
    func check(_ quote: String, _ statement: String) throws -> FactGrounding.Grounded {
        try FactGrounding.check(.init(message: 1, quote: quote, statement: statement), in: chat)
    }
    #expect(try check("ran 5 miles with eva", "User ran 5 miles with Eva.").message == 0)
    // The model gave the wrong message number; straight quotation marks match curly ones.
    let second = try check("It's my \"best\" time", "User's best time is 42:10.")
    #expect(second.message == 1)
    #expect(EntryText.text(in: second.range, of: chat.messages[1].text) == "It’s my “best” time")
    #expect(throws: FactGrounding.Rejection.quoteNotFound) { try check("ran 6 miles", "User ran 6 miles.") }
    #expect(throws: FactGrounding.Rejection.unsupported(["anna"])) { try check("ran 5 miles", "User ran with Anna.") }
    #expect(throws: FactGrounding.Rejection.unsupported(["50"])) { try check("ran 5 miles", "User ran 50 miles.") }
    #expect(throws: FactGrounding.Rejection.namesNobody) { try check("ran 5 miles", "it was a run of 5 miles.") }
}

@Test func aPersonTheStoreCannotNameIsTheUser() throws {
    let chat = window(["I'm Tomas and I live in Ghent.", "I climb twice a week with Ines. My sister Eva is a doctor."])
    func check(_ quote: String, _ statement: String) throws -> String {
        try FactGrounding.check(.init(message: 1, quote: quote, statement: statement), in: chat).statement
    }
    #expect(try check("I live in Ghent", "The person lives in Ghent.") == "User lives in Ghent.")
    #expect(try check("I live in Ghent", "Tomas lives in Ghent.") == "Tomas lives in Ghent.")
    #expect(try check("My sister Eva is a doctor", "Eva is a doctor.") == "Eva is a doctor.")
    #expect(throws: FactGrounding.Rejection.wrongPerson) {
        try check("I climb twice a week with Ines", "Ines climbs twice a week.")
    }
    #expect(FactPrompt.prompt(for: chat).contains("User adopted a cat yesterday."))
}

@Test func aFactFromAnImportedChatIsAsOldAsTheChat() async throws {
    try await TempFiles.withTempFile { url in
        let store = try await openStore(url)
        let memory = Memory(orchestrator: store)
        for (text, savedAtMs) in [("My home is in Lisbon", 1_600_000_000_000), ("My home is in Utrecht now", 1_650_000_000_000)] {
            try await memory.remember(text, metadata: [MemoryMetadataKeys.createdAtMs: String(savedAtMs)])
        }
        let model = ScriptedModel(revision: { _ in "REPLACED" }, { messages, _ in
            messages.joined().contains("Utrecht")
                ? "1 | home is in Utrecht | User has a home in Utrecht."
                : "1 | home is in Lisbon | User has a home in Lisbon."
        })
        #expect(try await writer(store, model, messages: 1).run().ended == 1)
        let facts = try await store.storedFacts().sorted { $0.validFromMs < $1.validFromMs }
        #expect(facts.map(\.validFromMs) == [1_600_000_000_000, 1_650_000_000_000])
        #expect(facts.first?.validToMs == 1_650_000_000_000)
        try await memory.close()
    }
}

@Test func anAssistantsRepliesGiveContextButNoFacts() async throws {
    try await TempFiles.withTempFile { url in
        let store = try await openStore(url)
        let memory = Memory(orchestrator: store)
        try await memory.remember("Shall I book the table in Paris?", metadata: ["wax.role": "assistant"])
        try await memory.remember("Yes please, I love that place", metadata: ["wax.role": "user"])
        let model = ScriptedModel { _, _ in
            "1 | book the table in Paris | User books a table in Paris.\n2 | I love that place | User loves a place in Paris."
        }
        #expect(try await writer(store, model).run().rejected == 1)
        #expect(try await memory.facts().map(\.text) == ["User loves a place in Paris."])
        #expect(model.prompts.first?.contains("[1] Assistant: Shall I") == true)
        try await memory.close()
    }
}

@Test func whatAnotherAppClaimedIsNeverRead() async throws {
    try await TempFiles.withTempFile { url in
        let store = try await openStore(url)
        let memory = Memory(orchestrator: store)
        try await memory.remember("I own a yacht", metadata: ["wax.shared_from": "Other App"])
        try await memory.remember("I like rowing")
        try await memory.remember("I own a jet", metadata: ["wax.shared_from": "Other App"])
        let model = ScriptedModel(ScriptedModel.echo)
        #expect(try await writer(store, model).run().isFinished)
        #expect(!model.prompts.joined().contains("I own"))
        #expect(try await memory.facts().map(\.text) == ["User said i like rowing"])
        try await memory.close()
    }
}

@Test func aRefusedWindowIsSkippedAndAFailedOneIsReadAgain() async throws {
    try await TempFiles.withTempFile { url in
        let store = try await openStore(url)
        let memory = Memory(orchestrator: store)
        for index in 0..<3 { try await memory.remember("Message number \(index)") }
        let model = ScriptedModel { messages, call in
            if call == 1 { throw FactModelRefusal(reason: "sensitive") }
            if call == 2 { throw Killed() }
            return ScriptedModel.echo(messages, call)
        }
        let facts = writer(store, model, messages: 1)
        await #expect(throws: Killed.self) { try await facts.run() }
        #expect(try await facts.run() == .init(windows: 2, written: 2, isFinished: true))
        #expect(try await memory.facts().map(\.text) == ["User said message number 1", "User said message number 2"])
        #expect(try await facts.run() == .init(isFinished: true))
        #expect(model.prompts.count == 4)
        try await memory.close()
    }
}

@Test func eachPersonsChatIsReadOnItsOwn() async throws {
    try await TempFiles.withTempFile { url in
        let store = try await openStore(url)
        let memory = Memory(orchestrator: store)
        try await memory.user("ana").remember("I keep bees")
        try await memory.user("ben").remember("I keep goats")
        let model = ScriptedModel(ScriptedModel.echo)
        try await writer(store, model).run()
        #expect(model.prompts.count == 2)
        #expect(model.prompts.last?.contains("bees") == false)
        #expect(try await memory.user("ana").facts().map(\.text) == ["User said i keep bees"])
        #expect(try await memory.user("ben").facts().map(\.text) == ["User said i keep goats"])
        #expect(try await memory.facts().isEmpty)
        try await memory.close()
    }
}

@Test func aMemoryTooLongForOnePromptIsReadInPartsThatKeepTheirPlace() async throws {
    try await TempFiles.withTempFile { url in
        let store = try await openStore(url)
        let memory = Memory(orchestrator: store)
        let filler = (0..<1_500).map { "wörd\($0)" }.joined(separator: " ")
        let said = try await memory.remember("\(filler) and I adopted a dog")
        let model = ScriptedModel { messages, _ in
            messages.joined().contains("adopted") ? "1 | I adopted a dog | User adopted a dog." : "NONE"
        }
        #expect(try await writer(store, model).run().windows == 1)
        #expect(model.prompts.count > 1)
        #expect(try await memory.facts().first?.sources == [.init(said, quote: "I adopted a dog")])
        try await memory.close()
    }
}

/// Kills the run at every moment it can lose something: while the model thinks, and right
/// before each commit, by continuing from a copy of the store file made there.
@Test func aRunKilledAnywhereEndsWithTheSameFacts() async throws {
    try await TempFiles.withTempFile { url in
        let store = try await openStore(url)
        let memory = Memory(orchestrator: store)
        for index in 0..<7 { try await memory.remember("Message number \(index)") }
        let copies = Locked<[URL]>([])
        let copy: @Sendable () -> Void = {
            let next = copies.withLock { copies in
                copies.append(url.deletingPathExtension().appendingPathExtension("kill\(copies.count).wax"))
                return copies[copies.count - 1]
            }
            try? FileManager.default.copyItem(at: url, to: next)
        }
        defer { for file in copies.withLock({ $0 }) { try? FileManager.default.removeItem(at: file) } }
        await store.setFrameImportCommitHookForTesting(copy)
        let model = ScriptedModel { messages, call in
            copy()
            return ScriptedModel.echo(messages, call)
        }
        try await writer(store, model, messages: 2).run()
        await store.setFrameImportCommitHookForTesting(nil)
        let expected = (0..<7).map { "User said message number \($0)" }
        #expect(try await memory.facts().map(\.text) == expected)
        try await memory.close()

        let killed = copies.withLock { $0 }
        #expect(killed.count == 8)
        for file in killed {
            let reopened = try await openStore(file)
            let before = try await reopened.storedFacts().count
            let report = try await writer(reopened, ScriptedModel(ScriptedModel.echo), messages: 2).run()
            #expect(before + report.written == 7, "nothing is written twice")
            let facts = try await reopened.storedFacts()
            #expect(facts.map(\.statement).sorted() == expected)
            #expect(facts.allSatisfy { $0.isLive && $0.sources.count == 1 })
            try await reopened.close()
        }
    }
}

@Test func aFactThatEndedIsClosedAndARepeatedOneGainsASource() async throws {
    try await TempFiles.withTempFile { url in
        let store = try await openStore(url)
        let memory = Memory(orchestrator: store)
        let lisbon = try await memory.remember("My home is in Lisbon")
        try await Task.sleep(for: .milliseconds(5))
        let again = try await memory.remember("Lisbon has been my home for years")
        try await Task.sleep(for: .milliseconds(5))
        let utrecht = try await memory.remember("My home is in Utrecht now")
        let model = ScriptedModel(revision: { prompt in
            guard prompt.hasPrefix("Earlier fact: User has a home in Lisbon.") else { return "BOTH" }
            return prompt.contains("Later fact: User has a home in Utrecht.") ? "REPLACED" : "SAME"
        }, { messages, _ in
            let text = messages.joined()
            if text.contains("Utrecht") { return "1 | home is in Utrecht | User has a home in Utrecht." }
            if text.contains("years") { return "1 | been my home for years | User calls Lisbon home." }
            return "1 | home is in Lisbon | User has a home in Lisbon."
        })
        let report = try await writer(store, model, messages: 1).run()
        #expect(report.ended == 1)
        #expect(try await memory.facts().map(\.text) == ["User has a home in Utrecht."])
        let ended = try await memory.facts(includeOutdated: true)
            .filter { $0.text.contains("Lisbon") && $0.sources.map(\.id) == [lisbon, again] }
        #expect(ended.count == 1)
        let entries = try await memory.entries()
        #expect(ended.first?.validTo == entries.first { $0.id == utrecht }?.savedAt)
        #expect(Set(entries.map(\.id)) == [lisbon, again, utrecht])
        try await memory.close()
    }
}

@Test func aFactOfAnotherKindEndsNothing() async throws {
    try await TempFiles.withTempFile { url in
        let store = try await openStore(url)
        let memory = Memory(orchestrator: store)
        let texts = ["I have a peanut allergy", "I have a home in Ghent", "I have a new laptop", "I have a nurse job"]
        for text in texts {
            try await memory.remember(text)
            try await Task.sleep(for: .milliseconds(5))
        }
        // A model that calls everything replaced.
        let model = ScriptedModel(revision: { _ in "REPLACED" }, ScriptedModel.echo)
        let report = try await writer(store, model, messages: 1).run()
        #expect(report.written == 4)
        #expect(report.ended == 0)
        #expect(try await memory.facts().count == 4)
        try await memory.close()
    }
}

@Test func aMessageCorrectedWhileItIsReadEndsNothing() async throws {
    try await TempFiles.withTempFile { url in
        let store = try await openStore(url)
        let memory = Memory(orchestrator: store)
        try await memory.remember("My home is in Lisbon")
        try await Task.sleep(for: .milliseconds(5))
        let utrecht = try await memory.remember("My home is in Utrecht now")
        let model = ScriptedModel(revision: { _ in
            _ = try? await memory.correct(utrecht, to: "My office is in Utrecht now")
            return "REPLACED"
        }, { messages, _ in
            messages.joined().contains("Utrecht")
                ? "1 | home is in Utrecht | User has a home in Utrecht."
                : "1 | home is in Lisbon | User has a home in Lisbon."
        })
        let report = try await writer(store, model, messages: 1).run()
        #expect(report.ended == 0)
        #expect(try await memory.entries().contains { $0.text == "My office is in Utrecht now" })
        #expect(try await memory.facts().map(\.text) == ["User has a home in Lisbon."])
        try await memory.close()
    }
}

@Test func onlyAClearVerdictChangesAFact() {
    #expect(FactRevision.verdict(in: "SAME") == .same)
    #expect(FactRevision.verdict(in: "Replaced.") == .replaced)
    #expect(FactRevision.verdict(in: "BOTH") == .both)
    #expect(FactRevision.verdict(in: "SAME or REPLACED") == .both)
    #expect(FactRevision.verdict(in: "") == .both)
    #expect(FactRevision.kind(in: "Home.") == .home)
    #expect(FactRevision.kind(in: "OTHER") == nil)
    #expect(FactRevision.kind(in: "HOME and JOB") == nil)
    #expect(FactRevision.kind(in: "JOB or OTHER") == nil)
}
