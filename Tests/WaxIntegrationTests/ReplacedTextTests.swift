import Foundation
import Testing
@testable import Wax
import WaxCore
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
