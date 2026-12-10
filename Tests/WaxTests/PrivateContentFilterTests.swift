import Foundation
import Testing
@testable import Wax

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
}
