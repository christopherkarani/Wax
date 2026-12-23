import Foundation
import Testing
@testable import Wax

@Suite struct SentenceSelectorTests {
    /// Reranker probabilities, as the training script stores them.
    private static func logit(_ probability: Double) -> Double { log(probability / (1 - probability)) }

    private static let question = "What did Maria do with her friends from the gym on Tuesday?"
    private static let memories: [SentenceSelector.Memory] = [
        .init(
            sentences: ["I'm off to have dinner with some friends from the gym.", "Talk soon!"],
            isByPersonAskedAbout: true, score: logit(0.68)
        ),
        .init(
            sentences: ["Wow, that's great!", "Did you see Dr. Alvarez on Tuesday?"],
            isByPersonAskedAbout: false, score: logit(0.46)
        ),
        .init(
            sentences: [
                "We’ve moved to 14 Elm Street last week, and Tofu wandered off.", "My sister's flight was cancelled…",
            ],
            isByPersonAskedAbout: true, score: logit(0.28)
        ),
        .init(
            sentences: ["You should've asked Priya for 2 tickets."],
            isByPersonAskedAbout: false, score: logit(0.69)
        ),
    ]

    /// What `features` in Benchmarks/scripts/sentence_selector.py gives for the same input.
    @Test func featuresMatchTheTrainingScript() {
        let expected: [[Double]] = [
            [0.367702, 0.22285, 2.397895, 0, 0, 1, 0, 0, 0, 0, 0, 0.5, 1, 1, 0, 0.753772],
            [0, 0, 0.693147, 0, 0, 0, 1, 0, 0, 0, 0, 0, 1, 0, 0, 0.753772],
            [0, 0, 1.098612, 0, 0, 0, 0.666667, 0, 0, 0, 0, 0, 0, 1, 0.693147, -0.160343],
            [0.241416, 0.22992, 1.94591, 1, 1, 0, 0, 3, 0, 1, 0, 0.25, 0, 0, 0.693147, -0.160343],
            [0.609118, 0.338399, 2.484907, 0, 0, 1, 0, 3, 1, 1, 1, 0, 1, 1, 1.098612, -0.944462],
            [0.241416, 0.321888, 1.609438, 0, 0, 1, 0, 0, 0, 0, 1, 0, 1, 0, 1.098612, -0.944462],
            [0.321888, 0.30656, 1.94591, 0, 1, 0, 0, 1, 1, 0, 1, 0, 0, 1, 1.386294, 0.800119],
        ]
        let actual = SentenceSelector.features(question: Self.question, memories: Self.memories).flatMap { $0 }
        #expect(actual.count == expected.count)
        for (row, (lhs, rhs)) in zip(actual, expected).enumerated() {
            #expect(lhs.count == SentenceSelector.featureCount)
            for (column, (a, b)) in zip(lhs, rhs).enumerated() {
                #expect(abs(a - b) < 1e-5, "sentence \(row), feature \(column): \(a), not \(b)")
            }
        }
    }

    @Test func scoresAreProbabilitiesForEverySentence() {
        var weights = Array(repeating: 0.0, count: SentenceSelector.featureCount)
        weights[0] = 1_000
        let scores = SentenceSelector(bias: -50, weights: weights).scores(question: Self.question, memories: Self.memories)
        #expect(scores.map(\.count) == [2, 2, 2, 1])
        #expect(scores.flatMap { $0 }.allSatisfy { (0...1).contains($0) })
        #expect(scores[0][0] > 0.99)
        #expect(scores[0][1] < 0.01)
    }

    @Test func prefersFactsToReactions() {
        let scores = SentenceSelector.miniLM.scores(question: Self.question, memories: Self.memories)
        #expect(scores[0][0] > scores[0][1])
        #expect(scores[0][0] > scores[1][0])
        #expect(SentenceSelector.asks("Where do I live?", aboutRole: "user"))
        #expect(!SentenceSelector.asks("Where do I live?", aboutRole: "assistant"))
        #expect(!SentenceSelector.asks("Where do I live?", aboutRole: nil))
    }

    @Test func knowsEnglishFromOtherLanguages() {
        #expect(SentenceSelector.readsEnglish(["I moved to Utrecht with my cats.", "They like the new house."]))
        #expect(SentenceSelector.readsEnglish([]))
        #expect(!SentenceSelector.readsEnglish(["私はユトレヒトに住んでいます。", "猫が二匹います。"]))
        #expect(!SentenceSelector.readsEnglish(["Ich bin mit meinen zwei Katzen nach Utrecht gezogen."]))
        #expect(!SentenceSelector.readsEnglish(["Me mudé a Utrecht con mis dos gatos el año pasado."]))
    }
}
