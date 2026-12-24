import Foundation
import Testing
import Wax
import WaxTestSupport

/// `remember`, `recall` and `forget` as an app calls them.
struct MemoryRecallTests {
    private func withMemory(_ body: (Memory) async throws -> Void) async throws {
        try await TempFiles.withTempFile { url in
            let memory = try await Memory(at: url) { $0.enableVectorSearch = false }
            try await body(memory)
            try await memory.close()
        }
    }

    @Test
    func limitCapsTheResultsInEveryForm() async throws {
        try await withMemory { memory in
            try await memory.remember(contentsOf: (0..<6).map { "Walnut note number \($0)" })
            #expect(try await memory.recall("walnut").items.count == 6)
            #expect(try await memory.recall("walnut", limit: 2).items.count == 2)
            #expect(try await memory.recall("walnut", options: .init(limit: 3)).items.count == 3)
            let configured = try await memory.recall("walnut") { $0.limit = 4 }
            #expect(configured.items.count == 4)
        }
    }

    @Test
    func batchesReturnTheIDsThatRecallForgetAndRememberUse() async throws {
        try await withMemory { memory in
            let long = "Long walnut report. " + String(repeating: "Every section repeats the plan. ", count: 400)
            let first = try await memory.remember("Walnut one")
            let batch = try await memory.remember(contentsOf: ["Walnut two", "Walnut one", long, "Walnut two"])
            #expect(batch.count == 4)
            #expect(batch[1] == first)
            #expect(batch[0] == batch[3])
            #expect(Set(batch).count == 3)

            let imported = try await memory.remember(importing: [
                (text: "Walnut three", metadata: ["source": "import"]),
                (text: "Walnut one", metadata: [:]),
            ])
            #expect(imported[1] == first)
            #expect(try await memory.remember("Walnut three", metadata: ["source": "import"]) == imported[0])

            let found = Set(try await memory.recall("walnut", limit: 50).items.compactMap(\.memoryID))
            #expect(found == Set(batch + imported))

            try await memory.forget(batch[2])
            try await memory.forget(imported[0])
            let left = Set(try await memory.recall("walnut", limit: 50).items.compactMap(\.memoryID))
            #expect(left == [first, batch[0]])
        }
    }

    @Test
    func batchesKeepUsersApartAndMarkDeviceOnlyMemories() async throws {
        try await withMemory { memory in
            let ana = memory.user("ana")
            try await ana.remember(contentsOf: ["Walnut from Ana"], keepOnDevice: true)
            try await ana.remember(importing: [(text: "Walnut import from Ana", metadata: [:])], keepOnDevice: true)
            try await memory.remember(contentsOf: ["Walnut from the default person"])

            #expect(try await memory.recall("walnut").items.count == 1)
            #expect(try await memory.entries().map(\.text) == ["Walnut from the default person"])
            let entries = try await ana.entries()
            #expect(entries.count == 2)
            let allKeptOnDevice = entries.allSatisfy { $0.isKeptOnDevice }
            #expect(allKeptOnDevice)
        }
    }

    @Test
    func anEmptyTextStopsABatchBeforeItWrites() async throws {
        try await withMemory { memory in
            await #expect(throws: Memory.EntryError.emptyText) {
                try await memory.remember(contentsOf: ["Walnut", "  "])
            }
            await #expect(throws: Memory.EntryError.emptyText) {
                try await memory.remember(importing: [(text: "Walnut", metadata: [:]), (text: "", metadata: [:])])
            }
            let entries = try await memory.entries()
            #expect(entries.isEmpty)
        }
    }
}

/// The old names keep working until 1.0, and an app can move off them one call at a time.
/// The deprecation warnings in this file are expected.
struct DeprecatedMemoryNamesTests {
    private struct FirstOnly: SearchStrategy {
        func configure(_ options: inout Memory.SearchOptions) { options.topK = 1 }
    }

    private struct Reversed: ResultReranker {
        func rerank(query: String, results: Memory.Results) async throws -> Memory.Results {
            var results = results
            results.items.reverse()
            return results
        }
    }

    @Test
    func oldOptionsAreTheNewOnes() {
        var old = Memory.SearchOptions(topK: 7, mode: .textOnly)
        #expect(old == Memory.RecallOptions(limit: 7, mode: .textOnly))
        old.topK = 9
        #expect(old.limit == 9)
        old.limit = 3
        #expect(old.topK == 3)
    }

    @Test
    func oldCallsReturnWhatTheNewOnesDo() async throws {
        try await TempFiles.withTempFile { url in
            let memory = try await Memory(at: url) { $0.enableVectorSearch = false }
            try await memory.save("Walnut one", "Walnut two")
            try await memory.save(contentsOf: ["Walnut three"])
            try await memory.importDocuments([(text: "Walnut four", metadata: [:])])

            let new = try await memory.recall("walnut", limit: 10)
            #expect(new.items.count == 4)
            #expect(try await memory.search("walnut") == new)
            #expect(try await memory.search("walnut", options: .init(topK: 10)) == new)
            let configured = try await memory.search("walnut") { $0.topK = 2 }
            #expect(configured.items.count == 2)
            #expect(try await memory.search("walnut", strategy: FirstOnly()).items.count == 1)
            let reversed = try await memory.search("walnut", strategy: nil, reranker: Reversed())
            #expect(reversed.items == new.items.reversed())
            try await memory.close()
        }
    }

    @Test
    func aStoredFrameIDLeadsToItsMemoryID() async throws {
        try await TempFiles.withTempFile { url in
            let memory = try await Memory(at: url) { $0.enableVectorSearch = false }
            let ana = memory.user("ana")
            let long = String(repeating: "The walnut pipeline has many separate steps. ", count: 400)
            let frame = try await memory.save(long)
            let anasFrame = try await ana.save("Ana's walnut")

            let id = try #require(try await memory.memoryID(forFrameID: frame))
            // A result of a long text is a part of it, with a frame ID of its own.
            let hit = try #require(try await memory.recall("walnut").items.first)
            #expect(hit.memoryID == id)
            #expect(try await memory.memoryID(forFrameID: hit.frameId) == id)

            #expect(try await memory.memoryID(forFrameID: anasFrame) == nil)
            #expect(try await ana.memoryID(forFrameID: anasFrame) != nil)
            #expect(try await memory.memoryID(forFrameID: 9_999) == nil)

            try await memory.forget(id)
            #expect(try await memory.recall("walnut").items.isEmpty)
            try await memory.close()
        }
    }
}
