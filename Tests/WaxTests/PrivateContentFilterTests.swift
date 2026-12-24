import Foundation
import Testing
@testable import Wax
@testable import WaxBroker

@Suite("PrivateContentFilter")
struct PrivateContentFilterTests {
    @Test func stripsPrivateSpansCaseInsensitively() {
        #expect(PrivateContentFilter.stripPrivate("a <private>secret</private> b") == "a  b")
        #expect(PrivateContentFilter.stripPrivate("a <PRIVATE>x\ny</Private>b<private>z</private>c") == "a bc")
        #expect(PrivateContentFilter.stripPrivate("no tags here") == "no tags here")
    }

    @Test func unclosedPrivateDropsTheTail() {
        #expect(PrivateContentFilter.stripPrivate("keep <private>leak everything after") == "keep ")
    }

    @Test func redactsObviousSecrets() {
        let scrubbed = PrivateContentFilter.redactSecrets(
            "export OPENAI_API_KEY=sk-abcdefghijklmnopqrstuvwx && curl -H 'Authorization: Bearer abc.def.ghi' && password=hunter2 ghp_abcdefghijklmnopqrstuvwxyz0123"
        )
        #expect(!scrubbed.contains("sk-abcdefghijklmnopqrstuvwx"))
        #expect(!scrubbed.contains("abc.def.ghi"))
        #expect(!scrubbed.contains("hunter2"))
        #expect(!scrubbed.contains("ghp_abcdefghijklmnopqrstuvwxyz0123"))
        #expect(scrubbed.contains("OPENAI_API_KEY=[redacted]"))
        #expect(scrubbed.contains("password=[redacted]"))
    }

    @Test func leavesOrdinaryTextAlone() {
        let text = "Run swift test --filter HostHookCaptureTests, then max_tokens stays 4096."
        #expect(PrivateContentFilter.scrub(text) == text)
    }

    /// The regex engine stops at a memory limit without saying so, and leaves the rest as it is.
    @Test(arguments: ["x", #"\n"#, "it's "])
    func redactsLongQuotedValuesAndWhatFollows(_ unit: String) {
        let long = String(repeating: unit, count: 400_000)
        let scrubbed = PrivateContentFilter.scrub("secret=\"\(long)\" password=hunter2")
        #expect(!scrubbed.contains("hunter2"))
        #expect(scrubbed.count < 100)
    }

    /// The Hermes plugin has the same filter in Python and runs the same cases.
    struct Case: Decodable, Sendable, CustomTestStringConvertible {
        var name: String
        var input: String
        var expected: String
        var testDescription: String { name }

        static let all: [Case] = {
            let url = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Resources/hermes/wax-memory-plugin/tests/privacy_filter_cases.json")
            guard let data = try? Data(contentsOf: url),
                  let cases = try? JSONDecoder().decode([Case].self, from: data) else { return [] }
            return cases
        }()
    }

    @Test func theSharedCasesAreFound() {
        #expect(Case.all.count > 20)
    }

    @Test(arguments: Case.all)
    func scrubsLikeTheHermesPlugin(_ example: Case) {
        let scrubbed = PrivateContentFilter.scrub(example.input)
        #expect(scrubbed == example.expected)
        #expect(PrivateContentFilter.scrub(scrubbed) == scrubbed)
    }
}
