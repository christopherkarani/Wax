import Foundation
import Testing
@testable import Wax
@testable import WaxCore
import WaxTestSupport

/// Closing a store compacts it. What was replaced is history and keeps its text; what was
/// forgotten leaves the file.
private func textOnlyConfig() -> OrchestratorConfig {
    var config = OrchestratorConfig.default
    config.enableVectorSearch = false
    config.chunking = .tokenCount(targetTokens: 24, overlapTokens: 4)
    return config
}

private func open(_ url: URL) async throws -> MemoryOrchestrator {
    try await MemoryOrchestrator(at: url, config: textOnlyConfig())
}

private let longText = (1...20)
    .map { "Paragraph \($0): the ferry to Texel leaves at quarter past the hour." }
    .joined(separator: " ")

@Test func replacedAndCorrectedFactsKeepTheirTextAfterClosing() async throws {
    try await TempFiles.withTempFile { url in
        var memory = Memory(orchestrator: try await open(url))
        try await memory.learn("Lives in Lisbon", key: "home")
        try await memory.learn("Lives in Utrecht", key: "home")
        let pet = try await memory.learn("Has a dog called Bram")
        try await memory.correct(pet, to: "Has a dog called Bas")
        let expected = [
            "Has a dog called Bas", "Has a dog called Bram", "Lives in Lisbon", "Lives in Utrecht",
        ]
        for _ in 0..<3 {
            #expect(try await memory.facts(includeOutdated: true).map(\.text).sorted() == expected)
            try await memory.close()
            memory = Memory(orchestrator: try await open(url))
        }
        #expect(try await memory.facts(includeOutdated: true).map(\.text).sorted() == expected)
        try await memory.close()
    }
}

@Test(arguments: ["The ferry leaves at nine.", longText])
func aCorrectedMemoryKeepsItsOldTextAfterClosing(text: String) async throws {
    try await TempFiles.withTempFile { url in
        let store = try await open(url)
        let memory = Memory(orchestrator: store)
        let old = try await memory.remember(text)
        try await memory.correct(old, to: "The ferry leaves at ten.")
        try await memory.close()

        let reopened = try await open(url)
        let frame = try #require(await reopened.entryFrame(old))
        #expect(frame.supersededBy != nil)
        #expect(try await reopened.storedText(of: frame) == text)
        #expect(try await Memory(orchestrator: reopened).entries().map(\.text) == ["The ferry leaves at ten."])
        try await reopened.close()
    }
}

@Test(arguments: ["The code word is Zeppelin.", longText + " The code word is Zeppelin."])
func forgottenWordsLeaveTheFileWhenItIsCompacted(text: String) async throws {
    try await TempFiles.withTempFile { url in
        let store = try await open(url)
        let memory = Memory(orchestrator: store)
        try await memory.remember("Something that stays.")
        let first = try await memory.remember(text)
        let corrected = try await memory.correct(first, to: "The code word was Zeppelin, once.")
        try await memory.forget(corrected)
        let told = try await memory.remember("I moved. My street is Vlinderlaan. Come by!")
        let fact = try await memory.learn(
            "Lives on Vlinderlaan",
            from: [.init(told, quote: "My street is Vlinderlaan.")]
        )
        try await memory.forget(fact)
        try await memory.close()

        let bytes = try Data(contentsOf: url)
        for word in ["Zeppelin", "zeppelin", "Vlinderlaan", "vlinderlaan"] {
            #expect(bytes.range(of: Data(word.utf8)) == nil, "\(word) is still in the file")
        }
        let reopened = Memory(orchestrator: try await open(url))
        #expect(try await reopened.entries().count == 2)
        try await reopened.close()
    }
}

@Test func whatAnAppAttachedToAForgottenMemoryLeavesTheFileToo() async throws {
    try await TempFiles.withTempFile { url in
        let store = try await open(url)
        let memory = Memory(orchestrator: store)
        try await memory.remember("Something that stays.", metadata: ["topic": "Tulpen"])
        let forgotten = try await memory.remember("Short.", metadata: ["Zeppelinkey": "Vlinderlaan"])
        let fact = try await memory.learn("Has a boat", key: "Kanaalboot")
        try await memory.forget(forgotten)
        try await memory.forget(fact)
        try await memory.close()

        let bytes = try Data(contentsOf: url)
        for word in ["Zeppelinkey", "Vlinderlaan", "Kanaalboot"] {
            #expect(bytes.range(of: Data(word.utf8)) == nil, "\(word) is still in the file")
        }
        #expect(bytes.range(of: Data("Tulpen".utf8)) != nil)

        let reopened = Memory(orchestrator: try await open(url))
        #expect(try await reopened.entries().map(\.text) == ["Something that stays."])
        // Forgetting twice is harmless, also once nothing else about the memory is left.
        try await reopened.forget(forgotten)
        try await reopened.forget(fact)
        try await reopened.close()
    }
}

/// A list on screen can end with a memory that was forgotten since, and ask for what follows it.
@Test func aForgottenMemoryStillMarksItsPlaceInTheListAfterClosing() async throws {
    try await TempFiles.withTempFile { url in
        var ana = Memory(orchestrator: try await open(url)).user("ana")
        let oldest = try await ana.remember("The first thing.")
        let middle = try await ana.remember("The second thing.")
        try await ana.remember("The third thing.")
        try await ana.forget(middle)
        try await ana.close()

        let memory = Memory(orchestrator: try await open(url))
        ana = memory.user("ana")
        #expect(try await ana.entries(before: middle).map(\.id) == [oldest])
        try await ana.forget(middle)
        await #expect(throws: Memory.EntryError.notFound(middle)) {
            try await memory.entries(before: middle)
        }
        try await memory.close()
    }
}

/// A memory from before memories had IDs has one that is computed from its metadata.
@Test func compactionKeepsTheIDOfADeletedFrameThatNeverStoredOne() async throws {
    try await TempFiles.withTempFile { url in
        let ids: [MemoryID]
        do {
            let wax = try await Wax.create(at: url)
            let hashed = Metadata([RememberDedupIndex.contentHashKey: "abc", "app": "Zeppelin"])
            for metadata in [hashed, Metadata(["app": "Zeppelin"]), nil] {
                let frame = try await wax.put(Data("gone".utf8), options: FrameMetaSubset(metadata: metadata))
                try await wax.delete(frameId: frame)
            }
            try await wax.commit()
            ids = await wax.frameMetas().map(MemoryID.init(document:))
            try await wax.close()
        }
        let compacted = url.deletingPathExtension().appendingPathExtension("compacted.wax")
        defer { try? FileManager.default.removeItem(at: compacted) }
        let store = try await open(url)
        try await store.rewriteLiveSet(to: compacted)
        try await store.close()

        let rewritten = try await Wax.open(at: compacted)
        #expect(await rewritten.frameMetas().map(MemoryID.init(document:)) == ids)
        #expect(await rewritten.frameMetas().allSatisfy { $0.metadata?.entries["app"] == nil })
        try await rewritten.close()
    }
}

@Test func compactionKeepsOnlyWhatLinksADeletedFrameToOthers() async throws {
    try await TempFiles.withTempFile { url in
        let id = MemoryID(), older = MemoryID()
        do {
            let wax = try await Wax.create(at: url)
            let frame = try await wax.put(Data("gone".utf8), options: FrameMetaSubset(
                uri: "file:///Zeppelin", title: "Zeppelin", kind: "note", track: "Zeppelin",
                tags: [TagPair(key: "Zeppelin", value: "Zeppelin")], labels: ["Zeppelin"],
                contentDates: ["Zeppelin"], searchText: "Zeppelin",
                metadata: Metadata([
                    MemoryID.metadataKey: id.description,
                    EntryMetadata.replaces: older.description,
                    EntryMetadata.deviceOnly: "true",
                    EntryMetadata.user: "ana",
                    MemoryMetadataKeys.createdAtMs: "1700000000000",
                    MemoryMetadataKeys.files: "Zeppelin",
                    "app": "Zeppelin",
                ])
            ))
            try await wax.delete(frameId: frame)
            try await wax.commit()
            try await wax.close()
        }
        let compacted = url.deletingPathExtension().appendingPathExtension("compacted.wax")
        defer { try? FileManager.default.removeItem(at: compacted) }
        let store = try await open(url)
        try await store.rewriteLiveSet(to: compacted)
        try await store.close()

        #expect(try Data(contentsOf: compacted).range(of: Data("Zeppelin".utf8)) == nil)
        let rewritten = try await Wax.open(at: compacted)
        let frame = try #require(await rewritten.frameMetas().first)
        #expect(frame.status == .deleted)
        #expect(frame.kind == "note")
        #expect(frame.metadata?.entries == [
            MemoryID.metadataKey: id.description,
            EntryMetadata.replaces: older.description,
            EntryMetadata.deviceOnly: "true",
            EntryMetadata.user: "ana",
            MemoryMetadataKeys.createdAtMs: "1700000000000",
        ])
        try await rewritten.close()
    }
}
