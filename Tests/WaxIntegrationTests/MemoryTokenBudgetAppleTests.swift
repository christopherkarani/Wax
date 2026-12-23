#if canImport(FoundationModels)
import Foundation
import FoundationModels
import Testing
@testable import Wax

/// Checks budgets and estimates against the tokenizer of Apple's own model.
@Suite struct MemoryTokenBudgetAppleTests {
    @Test func blockStaysWithinTheBudgetAsAppleCountsIt() async throws {
        guard #available(macOS 26.4, iOS 26.4, visionOS 26.4, *) else { return }
        let model = SystemLanguageModel.default
        guard model.isAvailable else { return }
        let tokenizer = ModelTokenizer(model)
        let texts = [
            "I live in Utrecht with my two cats. They are called Miso and Tofu!",
            "My order number is 8841-2290-17 and the refund was $1,249.50 on 03/14.",
            "私はユトレヒトに住んでいます。猫が二匹います。名前は味噌と豆腐です。",
            "Моя сестра переехала в Гаагу. Ich hätte gern Straßenbahnkarten für übermorgen.",
            "2024-11-03 07:15 4111 1111 1111 1111, 52.0907, 5.1214; 10,000,000; +31 20 555 0199",
            "let x = try await store.search(\"tiles\", options: .init(topK: 30))",
            String(repeating: "The kitchen needs new tiles before winter. 🎉 ", count: 20),
        ]
        for text in texts {
            let real = try await model.tokenCount(for: Prompt(text))
            let estimate = try await MemoryTokenEstimate.count(text)
            // The estimate stands in for this count on other models, so it must not run low.
            #expect(estimate >= real, "\(text.prefix(40))")
            print("tokens: apple \(real) estimate \(estimate) text \(text.prefix(40))")
        }
        let items = (0..<30).map { (index: Int) -> RAGContext.Item in
            RAGContext.Item(
                kind: .snippet, frameId: UInt64(index), score: 1, sources: [.text],
                text: "Note \(index). \(texts[index % texts.count])"
            )
        }
        for limit in [60, 120, 250, 750, 1_024, 2_000] {
            let block = try await MemoryBlockWriter(limit: limit, style: .xmlTags).write(
                items, timestamps: [:], countTokens: tokenizer.count
            )
            let text = try #require(block?.text)
            let real = try await model.tokenCount(for: Prompt(text))
            #expect(real <= limit)
            let estimated = try await MemoryBlockWriter(limit: limit, style: .xmlTags).write(
                items, timestamps: [:], countTokens: MemoryTokenEstimate.count
            )
            if let estimated {
                let realEstimated = try await model.tokenCount(for: Prompt(estimated.text))
                print("limit \(limit): counted \(real), estimated block \(estimated.tokens) is \(realEstimated)")
                #expect(realEstimated <= limit)
            }
        }
    }
}
#endif
