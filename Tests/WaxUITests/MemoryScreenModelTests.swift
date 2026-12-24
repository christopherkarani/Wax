import Foundation
import Testing
import Wax
@testable import WaxUI

@MainActor
struct MemoryScreenModelTests {
    private func withModel(
        pageSize: Int = 50,
        _ body: (MemoryScreenModel, Memory) async throws -> Void
    ) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wax")
        defer { try? FileManager.default.removeItem(at: url) }
        let memory = try await Memory(at: url) { $0.enableVectorSearch = false }
        try await body(MemoryScreenModel(memory: memory, pageSize: pageSize), memory)
        try? await memory.close()
    }

    @Test func showsFactsAndMemoriesNewestFirst() async throws {
        try await withModel { model, memory in
            await model.reload()
            #expect(model.hasLoaded)
            #expect(model.isEmpty)

            try await memory.remember("I live in Utrecht.")
            try await memory.remember("I have a sister.")
            try await memory.learn("Lives in Utrecht", key: "home city")
            try await memory.user("ana").remember("Not for this screen.")
            await model.reload()
            #expect(model.entries.map(\.text) == ["I have a sister.", "I live in Utrecht."])
            #expect(model.facts.map(\.topic) == ["home city"])
        }
    }

    @Test func correctingAndForgettingChangeTheStoreAndTheList() async throws {
        try await withModel { model, memory in
            try await memory.remember("My sister's name is Priya")
            let quoted = try await memory.remember("I live in Utrecht now. It rains.")
            try await memory.learn("Lives in Utrecht", from: [.init(quoted, quote: "I live in Utrecht now.")])
            await model.reload()

            #expect(await model.correct(model.entries[1], to: " My sister's name is Nadia\n"))
            #expect(model.entries[1].text == "My sister's name is Nadia")
            #expect(try await memory.entries().map(\.text).contains("My sister's name is Nadia"))

            await model.forget(model.facts[0])
            #expect(model.facts.isEmpty)
            #expect(model.entries[0].text.contains("Utrecht") == false)

            await model.forgetEverything()
            #expect(model.isEmpty)
            #expect(try await memory.entries().isEmpty)
            #expect(model.errorMessage == nil)
        }
    }

    @Test func aFailedEditIsReportedAndKeepsTheMemory() async throws {
        try await withModel { model, memory in
            try await memory.remember("Keep me")
            await model.reload()
            #expect(await model.correct(model.entries[0], to: "  ") == false)
            #expect(model.errorMessage != nil)
            #expect(model.entries.map(\.text) == ["Keep me"])
        }
    }

    @Test func loadsOlderMemoriesPageByPage() async throws {
        try await withModel(pageSize: 4) { model, memory in
            for index in 0..<10 { try await memory.remember("Memory \(index)") }
            let all = (0..<10).reversed().map { "Memory \($0)" }
            await model.reload()
            #expect(model.entries.map(\.text) == Array(all.prefix(4)))
            await model.loadMoreEntries()
            #expect(model.entries.count == 8)
            // A change keeps what was already loaded.
            await model.forget(model.entries[0])
            #expect(model.entries.map(\.text) == Array(all[1..<8]))
            await model.loadMoreEntries()
            #expect(model.entries.map(\.text) == Array(all.dropFirst()))
            #expect(!model.hasMoreEntries)
            await model.loadMoreEntries()
            #expect(model.entries.count == 9)
        }
    }

    /// Views and view models run on the main actor, and most apps open and search from there.
    @Test func memoryIsConfiguredFromTheMainActor() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wax")
        defer { try? FileManager.default.removeItem(at: url) }
        let usesVectors = false
        let memory = try await Memory(at: url) { config in
            config.enableVectorSearch = usesVectors
        }
        try await memory.remember("I live in Utrecht.")
        let limit = 3
        let results = try await memory.recall("Utrecht") { $0.limit = limit }
        #expect(results.items.map(\.text) == ["I live in Utrecht."])
        try await memory.close()
    }
}
