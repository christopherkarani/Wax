import Foundation
import Testing
@testable import wax_cli

/// Older `wire-hooks` wrote a 2 second SessionStart prime into Claude Code
/// settings. Claude Code cancelled it whenever the broker was cold, and the Wax
/// plugin skipped its own prime while that entry existed, so doctor flags it.
struct ClaudeHookTimeoutAuditTests {
    private static let wired = "/Users/me/.local/share/waxmcp/runtime/darwin-arm64/wax-cli mcp run-hook --host claude"

    private static func settings(_ hooks: String) -> Data {
        Data(#"{"permissions":{},"hooks":\#(hooks)}"#.utf8)
    }

    @Test func aTwoSecondSessionStartPrimeIsFlagged() throws {
        let data = Self.settings("""
        {"SessionStart":[{"matcher":"startup|resume","hooks":[
          {"type":"command","command":"\(Self.wired) --role prime --wax-hook 1","timeout":2}
        ]}]}
        """)
        let findings = ClaudeHookTimeoutAudit.findings(settingsData: data, settingsPath: "/s.json")
        #expect(findings == [.init(
            settingsPath: "/s.json",
            event: "SessionStart",
            role: "prime",
            timeoutSeconds: 2,
            minimumSeconds: HostHookInstallPolicy.primeTimeoutSeconds
        )])
        let message = ClaudeHookTimeoutAudit.message(for: try #require(findings.first))
        #expect(message.contains("timeout 2s"))
        #expect(message.contains("wire-hooks --host claude --config /s.json"))
    }

    @Test func entriesWithEnoughTimeOrNoTimeoutPass() {
        let data = Self.settings("""
        {"SessionStart":[{"hooks":[
          {"type":"command","command":"\(Self.wired) --role prime --wax-hook 1","timeout":12}
        ]}],
         "UserPromptSubmit":[{"hooks":[
          {"type":"command","command":"\(Self.wired) --role prime --wax-hook 1","timeout":4}
        ]}],
         "PreToolUse":[{"matcher":"Read","hooks":[
          {"type":"command","command":"\(Self.wired) --role file-context --wax-hook 1"}
        ]}]}
        """)
        #expect(ClaudeHookTimeoutAudit.findings(settingsData: data, settingsPath: "/s.json").isEmpty)
    }

    /// The prompt prefetch needs less than the session prime, so its own floor applies.
    @Test func thePromptPrefetchUsesItsOwnFloor() {
        let data = Self.settings("""
        {"UserPromptSubmit":[{"hooks":[
          {"type":"command","command":"\(Self.wired) --role prime --wax-hook 1","timeout":2}
        ]}]}
        """)
        let findings = ClaudeHookTimeoutAudit.findings(settingsData: data, settingsPath: "/s.json")
        #expect(findings.map(\.minimumSeconds) == [HostHookInstallPolicy.promptPrefetchTimeoutSeconds])
    }

    @Test func otherHooksAndMalformedSettingsAreIgnored() {
        let other = Self.settings("""
        {"SessionStart":[{"hooks":[{"type":"command","command":"rv-guard.py","timeout":1}]}],
         "Stop":[{"hooks":[{"type":"command","command":"\(Self.wired) --role capture --wax-hook 1","timeout":1}]}]}
        """)
        #expect(ClaudeHookTimeoutAudit.findings(settingsData: other, settingsPath: "/s.json").isEmpty)
        #expect(ClaudeHookTimeoutAudit.findings(settingsData: Data("not json".utf8), settingsPath: "/s.json").isEmpty)
    }

    @Test func settingsComeFromTheClaudeConfigDirectory() {
        let urls = ClaudeHookTimeoutAudit.settingsURLs(environment: ["CLAUDE_CONFIG_DIR": "/tmp/claude-config"])
        #expect(urls.map(\.path) == ["/tmp/claude-config/settings.json", "/tmp/claude-config/settings.local.json"])
        let home = ClaudeHookTimeoutAudit.settingsURLs(environment: ["HOME": "/Users/me"])
        #expect(home.first?.path == "/Users/me/.claude/settings.json")
    }
}
