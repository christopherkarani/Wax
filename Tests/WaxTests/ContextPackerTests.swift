import Foundation
import Testing
@testable import Wax

@Suite struct SentenceSplitterTests {
    @Test func splitsSentencesAndListLines() {
        let text = "We finally moved. I live in Utrecht now!  \"Is it nice?\" It is…\n1. Buy a desk\n2. Find a gym"
        #expect(SentenceSplitter.sentences(in: text) == [
            "We finally moved.", "I live in Utrecht now!", "\"Is it nice?\"", "It is… 1. Buy a desk", "2. Find a gym",
        ])
    }

    @Test func keepsDecimalsAndShortTextsWhole() {
        #expect(SentenceSplitter.sentences(in: "It costs 3.50 euros at example.com today") == [
            "It costs 3.50 euros at example.com today",
        ])
        #expect(SentenceSplitter.sentences(in: "Yes.") == ["Yes."])
        #expect(SentenceSplitter.sentences(in: " \n ") == [])
    }

    @Test func losesNothingButWhitespace() {
        let text = "Hi! Ok. 私はユトレヒトに住んでいます。猫が二匹います。Then, e.g. this one; and (so on.) Bye"
        let joined = SentenceSplitter.sentences(in: text).joined()
        #expect(joined.filter { !$0.isWhitespace } == text.filter { !$0.isWhitespace })
    }
}

@Suite struct ContextPackerTests {
    typealias Candidate = ContextPacker.Candidate

    @Test func writesMemoriesInTimeOrderUnderTheirDay() async {
        let packed = await ContextPacker(budget: 500).pack([
            Candidate(id: 2, sentences: ["I live in Utrecht now."], timestampMs: 20, day: "8 May 2026", speaker: "User"),
            Candidate(id: 1, sentences: ["We might move."], timestampMs: 10, day: "8 May 2026", speaker: "User"),
            Candidate(id: 3, sentences: ["The desk arrived."], timestampMs: 30, day: "9 May 2026"),
        ]) { $0.count }
        #expect(packed?.text == """
            [8 May 2026]
            User: We might move.
            User: I live in Utrecht now.
            [9 May 2026]
            - The desk arrived.
            """)
        #expect(packed?.ids == [1, 2, 3])
        #expect(packed?.isTruncated == false)
    }

    @Test func dropsLowScoringSentencesWhenRoomIsShort() async {
        let filler = String(repeating: "Nothing to see here ", count: 6) + "."
        let packed = await ContextPacker(budget: 60).pack([
            Candidate(id: 1, sentences: ["I am allergic to nuts.", filler, "My doctor confirmed it."], scores: [0.9, 0.01, 0.6]),
        ]) { $0.count }
        #expect(packed?.text.contains("I am allergic to nuts. … My doctor confirmed it.") == true)
        #expect(packed?.isTruncated == true)
    }

    @Test func returnsNothingWhenNothingFits() async {
        let candidate = Candidate(id: 1, sentences: ["A sentence that is longer than the budget."])
        #expect(await ContextPacker(budget: 5).pack([candidate]) { $0.count } == nil)
        #expect(await ContextPacker(budget: 0).pack([candidate]) { $0.count } == nil)
        #expect(await ContextPacker(budget: 100).pack([]) { $0.count } == nil)
    }

    /// Whatever the texts, budget and tokenizer, the packed text stays within the budget.
    @Test func neverExceedsTheBudget() async {
        var random = SplitMix(seed: 7)
        let words = ["Utrecht", "a", "🚲🚲", "猫が二匹います", "well-being", "2,000", "I", "straße", "\n", "ok."]
        let tokenizers: [(String) -> Int] = [
            { $0.count }, { $0.utf8.count }, { ($0.count + 3) / 4 }, { $0.split(separator: " ").count * 3 },
        ]
        for round in 0..<600 {
            let candidates = (0..<Int.random(in: 1...30, using: &random)).map { id in
                let text = (0..<Int.random(in: 1...80, using: &random)).map { _ in words.randomElement(using: &random)! }
                let sentences = SentenceSplitter.sentences(in: text.joined(separator: " "))
                let isScored = round % 3 > 0 || Bool.random(using: &random)
                return Candidate(
                    id: UInt64(id),
                    sentences: sentences,
                    scores: isScored ? sentences.map { _ in Float.random(in: 0...1, using: &random) } : nil,
                    timestampMs: Int64.random(in: 0...50, using: &random),
                    day: Bool.random(using: &random) ? "\(Int.random(in: 1...28, using: &random)) May 2026" : nil,
                    speaker: Bool.random(using: &random) ? "User" : nil
                )
            }
            let budget = Int.random(in: 1...2_500, using: &random)
            let count = tokenizers.randomElement(using: &random)!
            let packed = await ContextPacker(budget: budget, density: Double.random(in: 0...1, using: &random))
                .pack(candidates) { count($0) }
            if let packed {
                #expect(count(packed.text) <= budget)
                #expect(packed.tokens == count(packed.text))
            }
        }
    }
}

private struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
