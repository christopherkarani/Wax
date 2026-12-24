import Foundation
import Testing
@testable import Wax

private func forget(_ query: String, topK: Int? = nil, in memory: Memory) async -> WaxMemoryToolResult {
    await WaxMemoryToolExecutor.execute(
        memory: memory,
        config: WaxMemoryToolConfig(embeddingPolicy: .never),
        action: .forget,
        query: query,
        topK: topK
    )
}

private func texts(_ memory: Memory) async throws -> Set<String> {
    Set(try await memory.entries().map(\.text))
}

@Test
func forgetLeavesMemoriesThatShareOnlyAWord() async throws {
    try await TempFiles.withTempFile { url in
        let memory = try await Memory(at: url) { $0.enableVectorSearch = false }
        try await memory.remember("Sam is allergic to peanuts.")
        try await memory.remember("Buy peanuts for the squirrels.")

        let result = await forget("Buy peanuts for the squirrels", in: memory)
        #expect(result.isSuccess)
        #expect(result.itemCount == 1)
        #expect(try await texts(memory) == ["Sam is allergic to peanuts."])
        try await memory.close()
    }
}

@Test
func forgetWithoutAMatchDeletesNothingAndShowsTheClosest() async throws {
    try await TempFiles.withTempFile { url in
        let memory = try await Memory(at: url) { $0.enableVectorSearch = false }
        try await memory.remember("Sam is allergic to peanuts.")

        let result = await forget("the peanuts for the birds", in: memory)
        #expect(result.isSuccess)
        #expect(result.itemCount == 0)
        #expect(result.message.contains("Nothing deleted"))
        #expect(result.message.contains("Sam is allergic to peanuts."))
        #expect(try await texts(memory).count == 1)
        try await memory.close()
    }
}

@Test
func forgetHonorsTopKAndIgnoresDateWords() async throws {
    try await TempFiles.withTempFile { url in
        let memory = try await Memory(at: url) { $0.enableVectorSearch = false }
        for label in ["one", "two", "three"] {
            try await memory.remember("Feldspar card \(label) from last week")
        }
        let result = await forget("feldspar card from last week", topK: 2, in: memory)
        #expect(result.itemCount == 2)
        #expect(try await texts(memory).count == 1)
        try await memory.close()
    }
}

@Test
func forgetRemovesEveryPartOfALongMemoryAndCountsItOnce() async throws {
    try await TempFiles.withTempFile { url in
        let memory = try await Memory(at: url) { $0.enableVectorSearch = false }
        let filler = String(repeating: "The survey crew logged stake heights and meltwater flow at camp. ", count: 80)
        try await memory.remember(filler + "The vault code is heliotrope.")
        try await memory.remember("Meltwater is cold.")

        let result = await forget("meltwater stake heights", in: memory)
        #expect(result.itemCount == 1)
        #expect(try await texts(memory) == ["Meltwater is cold."])
        try await memory.close()
    }
}

@Test
func forgetMatcherPrefersTheExactMemory() {
    func candidate(_ id: UInt64, _ text: String) -> ForgetMatcher.Candidate {
        .init(rootFrameID: id, memoryText: text, passages: [text])
    }
    let candidates = [
        candidate(1, "Likes green tea and black coffee"),
        candidate(2, "Likes green tea."),
        candidate(3, "Does not like green tea"),
    ]
    #expect(ForgetMatcher(query: "likes GREEN tea").matches(in: candidates).map(\.rootFrameID) == [2])
    #expect(ForgetMatcher(query: "the user's green tea").matches(in: candidates).map(\.rootFrameID) == [1, 2, 3])
    #expect(ForgetMatcher(query: "not green tea").matches(in: candidates).map(\.rootFrameID) == [3])
    #expect(ForgetMatcher(query: "my memory").matches(in: candidates).isEmpty)
    #expect(ForgetMatcher(query: "?!").matches(in: candidates).isEmpty)
    let split = ForgetMatcher.Candidate(rootFrameID: 4, memoryText: "x", passages: ["green field", "tea room"])
    #expect(ForgetMatcher(query: "green tea").matches(in: [split]).isEmpty)
}
