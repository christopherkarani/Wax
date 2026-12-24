import Foundation
import Testing
@testable import Wax
import WaxCore
import WaxTestSupport

/// Stores written through `Memory` by released versions of Wax: every memory is there, the new
/// calls work on them, and what those calls don't touch stays as it was.
///
/// Each fixture holds 100 short notes saved over two launches, a 120-sentence diary and a note
/// with emoji. The note with code K1007 was deleted.
private enum OldStore {
    static let topics = [
        "ferry to Texel", "sourdough starter", "bicycle repair", "piano lessons", "tax return",
        "tulip bulbs", "marathon training", "Zeeland mussels", "night train", "pottery class",
    ]
    static let diary = (0..<120)
        .map { "Paragraph \($0) of the travel diary mentions harbour number \($0) and the weather." }
        .joined(separator: " ")
    static let emoji = "Emoji 👩‍🔬 and accents: Zoë naïve façade, 東京."

    static func note(_ index: Int) -> String {
        "Note \(index) about the \(topics[index % 10]), code K\(1000 + index)."
    }

    /// Oldest first.
    static let texts = (0..<60).filter { $0 != 7 }.map(note) + [diary] + (60..<100).map(note) + [emoji]

    static func open(_ url: URL, vectors: Bool = false) async throws -> Memory {
        try await Memory(at: url, config: vectors
            ? Memory.Config(embedding: .custom(SeededHashEmbedder(dimensions: 16)))
            : Memory.Config(enableVectorSearch: false))
    }

    /// Everything stored about each frame, by frame ID.
    static func frames(at url: URL) async throws -> [(meta: FrameMeta, content: Data?)] {
        let wax = try await Wax.open(at: url)
        try await wax.verify(deep: true)
        var frames: [(meta: FrameMeta, content: Data?)] = []
        for meta in await wax.frameMetas() {
            frames.append((meta, meta.status == .active ? try await wax.frameContent(frameId: meta.id) : nil))
        }
        try await wax.close()
        return frames
    }
}

@Test(arguments: ["0.1.47", "0.1.54"])
func aStoreFromAnEarlierReleaseKeepsEveryMemory(release: String) async throws {
    let url = try await expandedStoreFixture(named: "migration-app-\(release)")
    defer { try? FileManager.default.removeItem(at: url) }
    let before = try await OldStore.frames(at: url)

    var memory = try await OldStore.open(url)
    let entries = Array(try await memory.entries(limit: 1_000).reversed())
    #expect(entries.map(\.text) == OldStore.texts)
    #expect(Set(entries.map(\.id)).count == entries.count)
    #expect(entries[0].metadata["topic"] == "ferry to Texel")
    #expect(entries[0].metadata["wax.host"] == "app")
    for index in 0..<100 where index != 7 {
        let hits = try await memory.recall("K\(1000 + index)").items
        #expect(hits.first?.text == OldStore.note(index))
        #expect(hits.first?.memoryID == entries.first { $0.text == OldStore.note(index) }?.id)
    }
    #expect(try await memory.recall("K1007").items.allSatisfy { !$0.text.contains("K1007") })
    try await memory.close()

    // Opening and reading changed nothing that was stored.
    let afterReading = try await OldStore.frames(at: url)
    #expect(afterReading.map(\.meta) == before.map(\.meta))
    #expect(afterReading.map(\.content) == before.map(\.content))

    // The new calls on old memories.
    memory = try await OldStore.open(url)
    let bread = entries[1], bikes = entries[2], piano = entries[3]
    let fact = try await memory.learn("Bakes bread", key: "hobby", from: [.init(bread.id, quote: "sourdough starter")])
    try await memory.correct(bikes.id, to: "Note 2 about the tandem repair.")
    try await memory.forget(piano.id)
    try await memory.user("ana").remember("I'm allergic to nuts.")
    #expect(try await memory.remember(OldStore.note(4)) == entries[4].id)
    try await memory.close()

    var expected = OldStore.texts
    expected[2] = "Note 2 about the tandem repair."
    expected.remove(at: 3)
    let changed: Set<MemoryID> = [bikes.id, piano.id]
    let kept = entries.filter { !changed.contains($0.id) }

    memory = try await OldStore.open(url)
    let after = Array(try await memory.entries(limit: 1_000).reversed())
    // Notes saved in the same millisecond may swap when one is corrected.
    #expect(after.map(\.text).sorted() == expected.sorted())
    #expect(after.filter { entry in kept.contains { $0.id == entry.id } } == kept)
    #expect(try await memory.facts().map(\.id) == [fact])
    #expect(try await memory.user("ana").entries().map(\.text) == ["I'm allergic to nuts."])
    try await memory.close()

    let afterWriting = try await OldStore.frames(at: url)
    let touched = zip(before, afterWriting).filter { $0.meta != $1.meta }
    #expect(touched.allSatisfy { changed.contains(MemoryID(document: $0.0.meta)) || $0.0.meta.role != .document })
    for (old, new) in zip(before, afterWriting) where old.meta == new.meta {
        #expect(old.content == new.content)
    }

    // Compacting into a new file keeps the memories and their IDs.
    let compacted = url.deletingLastPathComponent().appendingPathComponent("\(UUID().uuidString).wax")
    defer { try? FileManager.default.removeItem(at: compacted) }
    var config = OrchestratorConfig.default
    config.enableVectorSearch = false
    let store = try await MemoryOrchestrator(at: url, config: config)
    _ = try await store.rewriteLiveSet(to: compacted)
    try await store.close()
    memory = try await OldStore.open(compacted)
    #expect(Array(try await memory.entries(limit: 1_000).reversed()) == after)
    #expect(try await memory.facts().map(\.id) == [fact])
    try await memory.close()
}

@Test(arguments: ["0.1.47", "0.1.54"])
func aTextOnlyStoreFromAnEarlierReleaseGainsVectors(release: String) async throws {
    let url = try await expandedStoreFixture(named: "migration-app-\(release)")
    defer { try? FileManager.default.removeItem(at: url) }
    let memory = try await OldStore.open(url, vectors: true)
    _ = try await memory.backfillUnembedded()
    #expect(await memory.stats().framesWithoutVectors == 0)
    #expect(Array(try await memory.entries(limit: 1_000).reversed()).map(\.text) == OldStore.texts)
    let hit = try await memory.recall(OldStore.note(42), options: .init(limit: 1, mode: .vectorOnly)).items.first
    #expect(hit?.text == OldStore.note(42))
    try await memory.close()
}
