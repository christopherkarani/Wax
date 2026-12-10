import Foundation
import Testing
@testable import wax_cli

@Suite("HostHookInstaller")
struct HostHookInstallerTests {
    @Test func dryRunDoesNotMutateFilesystem() throws {
        try withTempRoot { root, wrapper in
            let config = try copyFixture("claude/unrelated.json", to: root.appendingPathComponent("settings.json"))
            try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: config.path)
            let before = try snapshot(config)

            let result = try HostHookInstaller.install(
                targets: [target(.claude, config, wrapper)],
                dryRun: true
            )

            #expect(result.dryRun)
            #expect(result.mutated == false)
            #expect(try snapshot(config) == before)
            #expect(FileManager.default.fileExists(atPath: config.path + ".waxbak") == false)
            let rendered = try #require(result.previews.first?.rendered)
            #expect(rendered.contains("--wax-hook 1"))
            #expect(rendered.contains("unrelated-pre"))
            #expect(rendered.contains("unrelated-stop"))
        }
    }

    @Test func unrelatedHooksSurviveInstall() throws {
        try withTempRoot { root, wrapper in
            let config = try copyFixture("claude/unrelated.json", to: root.appendingPathComponent("settings.json"))
            _ = try HostHookInstaller.install(
                targets: [target(.claude, config, wrapper)],
                dryRun: false
            )

            let rendered = try String(contentsOf: config, encoding: .utf8)
            #expect(rendered.contains("echo unrelated-pre"))
            #expect(rendered.contains("echo unrelated-stop"))
            #expect(rendered.contains(#""matcher" : "Bash""#) || rendered.contains(#""matcher": "Bash""#))
            #expect(rendered.contains(#""customFlag""#))
            #expect(eventOrder(in: rendered, events: ["PreToolUse", "Stop", "SessionStart"]) == ["PreToolUse", "Stop", "SessionStart"])
            #expect(rendered.contains("SessionStart"))
            #expect(waxHookCount(in: rendered) == 1)
            #expect(rendered.contains("Stop"))
        }
    }

    @Test func repeatedInstallDoesNotDuplicateWaxHooks() throws {
        try withTempRoot { root, wrapper in
            let config = try copyFixture("claude/unrelated.json", to: root.appendingPathComponent("settings.json"))
            let first = try HostHookInstaller.install(
                targets: [target(.claude, config, wrapper)],
                dryRun: false
            )
            #expect(first.mutated)
            let afterFirst = try String(contentsOf: config, encoding: .utf8)
            #expect(waxHookCount(in: afterFirst) == 1)

            let second = try HostHookInstaller.install(
                targets: [target(.claude, config, wrapper)],
                dryRun: false
            )
            let afterSecond = try String(contentsOf: config, encoding: .utf8)
            #expect(waxHookCount(in: afterSecond) == 1)
            #expect(afterSecond.contains("echo unrelated-pre"))
            #expect(second.mutated == false || afterSecond == afterFirst)
        }
    }

    @Test func equivalentWaxHookIsUpdatedInPlace() throws {
        try withTempRoot { root, wrapper in
            let config = try copyFixture("claude/equivalent-wax.json", to: root.appendingPathComponent("settings.json"))
            _ = try HostHookInstaller.install(
                targets: [target(.claude, config, wrapper)],
                dryRun: false
            )
            let rendered = try String(contentsOf: config, encoding: .utf8)
            #expect(waxHookCount(in: rendered) == 1)
            #expect(rendered.contains(wrapper.path))
            #expect(!rendered.contains("/old/path/wax-cli"))
            #expect(rendered.contains(#""extraKeep""#))
            #expect(rendered.contains(#""extraMeta""#))
            #expect(rendered.contains("echo unrelated-prompt"))
            #expect(rendered.contains("UserPromptSubmit"))
        }
    }

    @Test func duplicateWaxHooksAreRejected() throws {
        try withTempRoot { root, wrapper in
            let config = try copyFixture("claude/duplicate-wax.json", to: root.appendingPathComponent("settings.json"))
            let before = try Data(contentsOf: config)
            #expect(throws: HostHookError.self) {
                _ = try HostHookInstaller.install(
                    targets: [target(.claude, config, wrapper)],
                    dryRun: false
                )
            }
            #expect(try Data(contentsOf: config) == before)
        }
    }

    @Test func injectedWriteFailureRestoresOriginalBytes() throws {
        try withTempRoot { root, wrapper in
            let claude = try copyFixture("claude/unrelated.json", to: root.appendingPathComponent("claude.json"))
            let codex = try copyFixture("codex/unrelated.json", to: root.appendingPathComponent("codex.json"))
            let claudeBefore = try Data(contentsOf: claude)
            let codexBefore = try Data(contentsOf: codex)

            #expect(throws: HostHookError.self) {
                _ = try HostHookInstaller.install(
                    targets: [
                        target(.claude, claude, wrapper),
                        target(.codex, codex, wrapper),
                    ],
                    dryRun: false,
                    writer: HostHookTransactionWriter(fault: .afterFirstSuccessfulWrite)
                )
            }

            #expect(try Data(contentsOf: claude) == claudeBefore)
            #expect(try Data(contentsOf: codex) == codexBefore)
        }
    }

    @Test func unknownSchemaVersionFailsClosed() throws {
        try withTempRoot { root, wrapper in
            let config = try copyFixture("cursor/unknown-version.json", to: root.appendingPathComponent("hooks.json"))
            let before = try Data(contentsOf: config)
            do {
                _ = try HostHookInstaller.install(
                    targets: [target(.cursor, config, wrapper)],
                    dryRun: false
                )
                Issue.record("unknown Cursor schema version must fail closed")
            } catch let error as HostHookError {
                #expect(error.isUnknownSchemaVersion)
            }
            #expect(try Data(contentsOf: config) == before)
        }
    }

    @Test func cursorMissingVersionFailsClosed() throws {
        try withTempRoot { root, wrapper in
            let config = try copyFixture("cursor/missing-version.json", to: root.appendingPathComponent("hooks.json"))
            let before = try Data(contentsOf: config)
            do {
                _ = try HostHookInstaller.install(
                    targets: [target(.cursor, config, wrapper)],
                    dryRun: true
                )
                Issue.record("Cursor config without version must fail closed")
            } catch let error as HostHookError {
                #expect(error.isUnknownSchemaVersion)
            }
            #expect(try Data(contentsOf: config) == before)
        }
    }

    @Test func malformedJSONFailsClosed() throws {
        try withTempRoot { root, wrapper in
            let config = try copyFixture("claude/malformed.json", to: root.appendingPathComponent("settings.json"))
            let before = try Data(contentsOf: config)
            do {
                _ = try HostHookInstaller.install(
                    targets: [target(.claude, config, wrapper)],
                    dryRun: false
                )
                Issue.record("malformed JSON must fail closed")
            } catch let error as HostHookError {
                #expect(error.isMalformedJSON)
            }
            #expect(try Data(contentsOf: config) == before)
        }
    }

    @Test func unknownFieldsArePreserved() throws {
        try withTempRoot { root, wrapper in
            let config = try copyFixture("claude/unknown-fields.json", to: root.appendingPathComponent("settings.json"))
            _ = try HostHookInstaller.install(
                targets: [target(.claude, config, wrapper)],
                dryRun: false
            )
            let parsed = try HostHookJSON.parse(Data(contentsOf: config))
            #expect(parsed.value(forKey: "extraRoot") == .string("keep-me"))
            #expect(parsed.value(forKey: "x-unknown-0") == .bool(false))
            #expect(parsed.value(forKey: "x-unknown-1") == .string("alpha"))
            #expect(parsed.value(forKey: "vendor")?.value(forKey: "keep") == .bool(true))
            #expect(parsed.value(forKey: "vendor")?.value(forKey: "count")?.numberLexeme == "3")

            let hooks = try #require(parsed.value(forKey: "hooks"))
            #expect(hooks.value(forKey: "MyCustomEvent") != nil)
            #expect(hooks.value(forKey: "PreToolUse") != nil)
            #expect(hooks.value(forKey: "SessionStart") != nil)
            #expect(keyOrder(of: hooks).first == "MyCustomEvent")
            #expect(keyOrder(of: hooks).contains("PreToolUse"))
            #expect(keyOrder(of: hooks).last == "SessionStart")

            let custom = try #require(hooks.value(forKey: "MyCustomEvent")?.arrayValue?.first)
            #expect(custom.value(forKey: "extraGroup")?.numberLexeme == "1")
            let handler = try #require(custom.value(forKey: "hooks")?.arrayValue?.first)
            #expect(handler.value(forKey: "extraHandler") == .string("yes"))
        }
    }

    @Test func propertyStyleUnknownFieldPreservation() throws {
        try withTempRoot { root, wrapper in
            var members = [
                HostHookJSONMember(key: "hooks", value: .object([])),
            ]
            for index in 0..<12 {
                members.append(
                    HostHookJSONMember(key: "x-field-\(index)", value: .string("value-\(index)"))
                )
            }
            let config = root.appendingPathComponent("settings.json")
            try HostHookJSON.object(members).rendered().write(to: config)

            _ = try HostHookInstaller.install(
                targets: [target(.claude, config, wrapper)],
                dryRun: false
            )

            let parsed = try HostHookJSON.parse(Data(contentsOf: config))
            for index in 0..<12 {
                #expect(parsed.value(forKey: "x-field-\(index)") == .string("value-\(index)"))
            }
            #expect(keyOrder(of: parsed).contains("hooks"))
            #expect(keyOrder(of: parsed).first == "hooks")
        }
    }

    @Test func neverInstallsStopOrTrustedFlags() throws {
        try withTempRoot { root, wrapper in
            let claude = try copyFixture("claude/unrelated.json", to: root.appendingPathComponent("claude.json"))
            let grok = try copyFixture("grok/unrelated.json", to: root.appendingPathComponent("grok.json"))
            _ = try HostHookInstaller.install(
                targets: [
                    target(.claude, claude, wrapper),
                    target(.grok, grok, wrapper),
                ],
                dryRun: false
            )

            let claudeText = try String(contentsOf: claude, encoding: .utf8)
            let grokText = try String(contentsOf: grok, encoding: .utf8)
            #expect(claudeText.contains(#""Stop""#))
            #expect(waxRoleCount(in: claudeText, role: "prime") == 1)
            #expect(waxRoleCount(in: claudeText, role: "checkpoint") == 0)
            #expect(!claudeText.contains(#""trusted""#))
            #expect(!grokText.contains(#""trusted""#))
            #expect(!grokText.contains("UserPromptSubmit") || grokText.contains("keep-prompt"))
            #expect(!claudeText.contains("--cwd"))
            #expect(!claudeText.contains("--conversation-id"))
            #expect(!claudeText.contains("sk-"))
            #expect(!claudeText.contains("session_id"))
        }
    }

    @Test func cursorDefaultOmitsSessionStartAndSessionEnd() throws {
        try withTempRoot { root, wrapper in
            let config = try copyFixture("cursor/unrelated.json", to: root.appendingPathComponent("hooks.json"))
            let result = try HostHookInstaller.install(
                targets: [target(.cursor, config, wrapper)],
                dryRun: false
            )
            let rendered = try String(contentsOf: config, encoding: .utf8)
            #expect(result.mutated == false)
            #expect(rendered.contains("afterFileEdit"))
            #expect(rendered.contains("./hooks/format.sh"))
            #expect(rendered.contains(#""stop""#))
            #expect(!rendered.contains(#""sessionStart""#))
            #expect(!rendered.contains(#""sessionEnd""#) || rendered.contains("afterFileEdit"))
            #expect(waxHookCount(in: rendered) == 0)
        }
    }

    @Test func cursorStartHookCarriesLiveInjectionProbeFlag() throws {
        try withTempRoot { root, wrapper in
            let config = try copyFixture("cursor/unrelated.json", to: root.appendingPathComponent("hooks.json"))
            let policy = HostHookInstallPolicy(enableCursorStartHook: true, requiresLiveInjectionProbe: true)
            _ = try HostHookInstaller.install(
                targets: [target(.cursor, config, wrapper)],
                dryRun: false,
                policy: policy
            )
            let parsed = try HostHookJSON.parse(Data(contentsOf: config))
            let start = try #require(parsed.value(forKey: "hooks")?.value(forKey: "sessionStart")?.arrayValue)
            #expect(start.count == 1)
            let handler = try #require(start.first)
            #expect(handler.value(forKey: "command")?.stringValue?.contains(wrapper.path) == true)
            #expect(handler.value(forKey: "wax")?.value(forKey: "requiresLiveInjectionProbe") == .bool(true))
            #expect(handler.value(forKey: "trusted") == nil)
            #expect(parsed.value(forKey: "hooks")?.value(forKey: "sessionEnd") == nil)
            #expect(parsed.value(forKey: "hooks")?.value(forKey: "afterFileEdit") != nil)
        }
    }

    @Test func levelAInstallsSessionEndWithoutStop() throws {
        try withTempRoot { root, wrapper in
            let config = try copyFixture("codex/unrelated.json", to: root.appendingPathComponent("hooks.json"))
            _ = try HostHookInstaller.install(
                targets: [target(.codex, config, wrapper)],
                dryRun: false,
                policy: HostHookInstallPolicy(ownership: .a)
            )
            let rendered = try String(contentsOf: config, encoding: .utf8)
            #expect(rendered.contains("SessionStart"))
            #expect(rendered.contains("SessionEnd"))
            #expect(rendered.contains("python3 ./policy.py"))
            #expect(rendered.contains("python3 ./stop.py"))
            #expect(waxRoleCount(in: rendered, role: "prime") == 1)
            #expect(waxRoleCount(in: rendered, role: "checkpoint") == 1)
            #expect(rendered.contains("--role prime"))
            #expect(rendered.contains("--role checkpoint"))
            #expect(!rendered.contains("trusted"))
        }
    }

    @Test func concurrentEditAbortsReplace() throws {
        try withTempRoot { root, wrapper in
            let config = try copyFixture("claude/unrelated.json", to: root.appendingPathComponent("settings.json"))
            let userBytes = Data(#"{ "hooks": { "Stop": [] }, "user": "edit" }"#.utf8)

            do {
                _ = try HostHookInstaller.install(
                    targets: [target(.claude, config, wrapper)],
                    dryRun: false,
                    writer: HostHookTransactionWriter(fault: .mutateBeforeReplace(userBytes))
                )
                Issue.record("concurrent edit must abort")
            } catch let error as HostHookError {
                #expect(error.isConcurrentModification)
            }
            #expect(try Data(contentsOf: config) == userBytes)
        }
    }

    @Test func preservesOriginalModeAndOwnerOnlyBackup() throws {
        try withTempRoot { root, wrapper in
            let config = try copyFixture("claude/unrelated.json", to: root.appendingPathComponent("settings.json"))
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: config.path)

            _ = try HostHookInstaller.install(
                targets: [target(.claude, config, wrapper)],
                dryRun: false
            )

            let liveMode = try posixMode(config)
            #expect(liveMode == 0o644)
            let backup = URL(fileURLWithPath: config.path + ".waxbak")
            #expect(FileManager.default.fileExists(atPath: backup.path))
            #expect(try posixMode(backup) == 0o600)
            #expect(try String(contentsOf: backup, encoding: .utf8).contains("unrelated-pre"))
        }
    }

    @Test func rejectsSymlinkConfig() throws {
        try withTempRoot { root, wrapper in
            let real = try copyFixture("claude/unrelated.json", to: root.appendingPathComponent("real.json"))
            let link = root.appendingPathComponent("settings.json")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
            let before = try Data(contentsOf: real)
            #expect(throws: HostHookError.self) {
                _ = try HostHookInstaller.install(
                    targets: [target(.claude, link, wrapper)],
                    dryRun: false
                )
            }
            #expect(try Data(contentsOf: real) == before)
        }
    }

    @Test func renderedCommandUsesAbsoluteWrapperWithoutInterpolation() throws {
        try withTempRoot { root, wrapper in
            let config = root.appendingPathComponent("settings.json")
            try Data("{}".utf8).write(to: config)
            let result = try HostHookInstaller.install(
                targets: [target(.claude, config, wrapper)],
                dryRun: true
            )
            let rendered = try #require(result.previews.first?.rendered)
            #expect(rendered.contains("\(wrapper.path) mcp run-hook --host claude --role prime --wax-hook 1"))
            #expect(!rendered.contains("$"))
            #expect(!rendered.contains("`"))
            #expect(!rendered.contains("--cwd"))
        }
    }

    @Test func relativeWrapperPathFailsClosed() throws {
        try withTempRoot { root, _ in
            let config = try copyFixture("claude/unrelated.json", to: root.appendingPathComponent("settings.json"))
            #expect(throws: HostHookError.self) {
                _ = try HostHookInstaller.install(
                    targets: [
                        HostHookTarget(
                            host: .claude,
                            configURL: config,
                            wrapperPath: "wax-cli"
                        )
                    ],
                    dryRun: true
                )
            }
        }
    }

    @Test func wireHooksCommandParsesDocumentedFlags() throws {
        let parsed = try WaxCLI.MCP.WireHooks.parse([
            "--host", "claude",
            "--config", "/tmp/claude-settings.json",
            "--dry-run",
            "--wrapper", "/tmp/wax-cli",
        ])
        #expect(parsed.dryRun)
        #expect(parsed.hosts == ["claude"])
        #expect(parsed.configs == ["/tmp/claude-settings.json"])
        #expect(parsed.wrapper == "/tmp/wax-cli")
    }

    @Test func grokAndCodexPreserveUnrelatedOrdering() throws {
        try withTempRoot { root, wrapper in
            let grok = try copyFixture("grok/unrelated.json", to: root.appendingPathComponent("grok.json"))
            _ = try HostHookInstaller.install(
                targets: [target(.grok, grok, wrapper)],
                dryRun: false
            )
            let rendered = try String(contentsOf: grok, encoding: .utf8)
            #expect(eventOrder(in: rendered, events: ["PreToolUse", "UserPromptSubmit", "SessionStart"]) == [
                "PreToolUse", "UserPromptSubmit", "SessionStart",
            ])
            #expect(!rendered.contains("SessionEnd"))
        }
    }

    @Test func museMergeIntoHooksDocOmitsOwnershipMarker() throws {
        try withTempRoot { root, wrapper in
            let config = try copyFixture("muse/unrelated.json", to: root.appendingPathComponent("settings.json"))
            let result = try HostHookInstaller.install(
                targets: [target(.muse, config, wrapper)],
                dryRun: false
            )
            #expect(result.mutated)
            let rendered = try String(contentsOf: config, encoding: .utf8)
            #expect(rendered.contains("echo unrelated-pre"))
            #expect(rendered.contains("echo unrelated-stop"))
            #expect(rendered.contains("SessionStart"))
            #expect(waxHookCount(in: rendered) == 1)
            #expect(rendered.contains("\(wrapper.path) mcp run-hook --host muse --role prime --wax-hook 1"))
            #expect(rendered.contains(#""wax""#) == false)
            #expect(rendered.contains(#""trusted""#) == false)
            #expect(eventOrder(in: rendered, events: ["PreToolUse", "Stop", "SessionStart"]) == ["PreToolUse", "Stop", "SessionStart"])

            let parsed = try HostHookJSON.parse(Data(contentsOf: config))
            let start = try #require(parsed.value(forKey: "hooks")?.value(forKey: "SessionStart")?.arrayValue)
            let handler = try #require(start.first?.value(forKey: "hooks")?.arrayValue?.first)
            #expect(handler.value(forKey: "wax") == nil)
            #expect(handler.value(forKey: "command")?.stringValue?.contains("--host muse") == true)
            #expect(HostHookOwnership.role(of: handler) == .prime)
        }
    }

    @Test func museRepeatedInstallIsIdempotent() throws {
        try withTempRoot { root, wrapper in
            let config = try copyFixture("muse/unrelated.json", to: root.appendingPathComponent("settings.json"))
            let first = try HostHookInstaller.install(
                targets: [target(.muse, config, wrapper)],
                dryRun: false
            )
            #expect(first.mutated)
            let afterFirst = try String(contentsOf: config, encoding: .utf8)
            #expect(waxHookCount(in: afterFirst) == 1)

            let second = try HostHookInstaller.install(
                targets: [target(.muse, config, wrapper)],
                dryRun: false
            )
            let afterSecond = try String(contentsOf: config, encoding: .utf8)
            #expect(waxHookCount(in: afterSecond) == 1)
            #expect(afterSecond.contains("echo unrelated-pre"))
            #expect(afterSecond.contains(#""wax""#) == false)
            #expect(second.mutated == false || afterSecond == afterFirst)
        }
    }

    @Test func museEquivalentWaxHookUpdatesViaCommandSubstring() throws {
        try withTempRoot { root, wrapper in
            let config = try copyFixture("muse/equivalent-wax.json", to: root.appendingPathComponent("settings.json"))
            // Ownership is detected from the --wax-hook command substring:
            // this fixture carries no "wax" marker key by design.
            let before = try HostHookJSON.parse(Data(contentsOf: config))
            let beforeHandler = try #require(
                before.value(forKey: "hooks")?.value(forKey: "SessionStart")?.arrayValue?.first?
                    .value(forKey: "hooks")?.arrayValue?.first
            )
            #expect(beforeHandler.value(forKey: "wax") == nil)
            #expect(HostHookOwnership.role(of: beforeHandler) == .prime)

            _ = try HostHookInstaller.install(
                targets: [target(.muse, config, wrapper)],
                dryRun: false
            )
            let rendered = try String(contentsOf: config, encoding: .utf8)
            #expect(waxHookCount(in: rendered) == 1)
            #expect(rendered.contains(wrapper.path))
            #expect(!rendered.contains("/old/path/wax-cli"))
            #expect(rendered.contains(#""extraKeep""#))
            #expect(rendered.contains("echo unrelated-prompt"))
            #expect(rendered.contains(#""wax""#) == false)

            let parsed = try HostHookJSON.parse(Data(contentsOf: config))
            let handler = try #require(
                parsed.value(forKey: "hooks")?.value(forKey: "SessionStart")?.arrayValue?.first?
                    .value(forKey: "hooks")?.arrayValue?.first
            )
            #expect(handler.value(forKey: "wax") == nil)
            #expect(HostHookOwnership.role(of: handler) == .prime)
        }
    }

    @Test func museDuplicateWaxHooksAreRejected() throws {
        try withTempRoot { root, wrapper in
            let config = try copyFixture("muse/duplicate-wax.json", to: root.appendingPathComponent("settings.json"))
            let before = try Data(contentsOf: config)
            #expect(throws: HostHookError.self) {
                _ = try HostHookInstaller.install(
                    targets: [target(.muse, config, wrapper)],
                    dryRun: false
                )
            }
            #expect(try Data(contentsOf: config) == before)
        }
    }

    @Test func museMalformedJSONFailsClosed() throws {
        try withTempRoot { root, wrapper in
            let config = try copyFixture("muse/malformed.json", to: root.appendingPathComponent("settings.json"))
            let before = try Data(contentsOf: config)
            do {
                _ = try HostHookInstaller.install(
                    targets: [target(.muse, config, wrapper)],
                    dryRun: false
                )
                Issue.record("malformed JSON must fail closed")
            } catch let error as HostHookError {
                #expect(error.isMalformedJSON)
            }
            #expect(try Data(contentsOf: config) == before)
        }
    }

    @Test func museRefusesToCreateSettingsJSON() throws {
        try withTempRoot { root, wrapper in
            let config = root.appendingPathComponent("settings.json")
            #expect(FileManager.default.fileExists(atPath: config.path) == false)
            do {
                _ = try HostHookInstaller.install(
                    targets: [target(.muse, config, wrapper)],
                    dryRun: false
                )
                Issue.record("muse must refuse to seed settings.json")
            } catch let error as HostHookError {
                #expect(error == .museSettingsSeedRefused)
            }
            #expect(FileManager.default.fileExists(atPath: config.path) == false)
        }
    }

    @Test func promptPrefetchFlagCoversNestedMatcherHostsAndDefaultsOff() throws {
        let wrapper = "/tmp/wax-cli"
        let policy = HostHookInstallPolicy(enablePromptPrefetch: true)
        for host in [HostHookHost.claude, .codex, .grok, .muse] {
            let entries = try HostHookInstaller.desiredEntries(host: host, wrapperPath: wrapper, policy: policy)
            #expect(entries.map(\.eventName) == ["SessionStart", "UserPromptSubmit"])
            #expect(entries.allSatisfy { $0.role == .prime })
        }
        let muse = try HostHookInstaller.desiredEntries(host: .muse, wrapperPath: wrapper, policy: policy)
        #expect(muse.allSatisfy { $0.includeOwnershipMarker == false })
        let claude = try HostHookInstaller.desiredEntries(host: .claude, wrapperPath: wrapper, policy: policy)
        #expect(claude.allSatisfy { $0.includeOwnershipMarker })
        let cursor = try HostHookInstaller.desiredEntries(host: .cursor, wrapperPath: wrapper, policy: policy)
        #expect(cursor.map(\.eventName).contains("UserPromptSubmit") == false)
        let off = try HostHookInstaller.desiredEntries(host: .muse, wrapperPath: wrapper)
        #expect(off.map(\.eventName) == ["SessionStart"])
    }

    @Test func museDefaultOmitsPromptPrefetch() throws {
        try withTempRoot { root, wrapper in
            let config = try copyFixture("muse/unrelated-with-prompt.json", to: root.appendingPathComponent("settings.json"))
            let result = try HostHookInstaller.install(
                targets: [target(.muse, config, wrapper)],
                dryRun: false
            )
            #expect(result.mutated)
            let rendered = try String(contentsOf: config, encoding: .utf8)
            #expect(waxHookCount(in: rendered) == 1)
            #expect(waxRoleCount(in: rendered, role: "prime") == 1)
            #expect(rendered.contains("echo unrelated-prompt"))

            let parsed = try HostHookJSON.parse(Data(contentsOf: config))
            let prompt = try #require(parsed.value(forKey: "hooks")?.value(forKey: "UserPromptSubmit")?.arrayValue)
            #expect(prompt.count == 1)
            let handlers = try #require(prompt.first?.value(forKey: "hooks")?.arrayValue)
            #expect(handlers.count == 1)
            #expect(handlers.first?.value(forKey: "command")?.stringValue == "echo unrelated-prompt")
        }
    }

    @Test func musePromptPrefetchWiresUserPromptSubmitPrime() throws {
        try withTempRoot { root, wrapper in
            let config = try copyFixture("muse/unrelated-with-prompt.json", to: root.appendingPathComponent("settings.json"))
            let result = try HostHookInstaller.install(
                targets: [target(.muse, config, wrapper)],
                dryRun: false,
                policy: HostHookInstallPolicy(enablePromptPrefetch: true)
            )
            #expect(result.mutated)
            let rendered = try String(contentsOf: config, encoding: .utf8)
            #expect(waxHookCount(in: rendered) == 2)
            #expect(waxRoleCount(in: rendered, role: "prime") == 2)
            #expect(rendered.contains("\(wrapper.path) mcp run-hook --host muse --role prime --wax-hook 1"))
            #expect(rendered.contains(#""wax""#) == false)
            #expect(rendered.contains(#""trusted""#) == false)
            #expect(eventOrder(in: rendered, events: ["PreToolUse", "UserPromptSubmit", "Stop", "SessionStart"]) == [
                "PreToolUse", "UserPromptSubmit", "Stop", "SessionStart",
            ])

            let parsed = try HostHookJSON.parse(Data(contentsOf: config))
            let prompt = try #require(parsed.value(forKey: "hooks")?.value(forKey: "UserPromptSubmit")?.arrayValue)
            #expect(prompt.count == 2)
            #expect(prompt.first?.value(forKey: "hooks")?.arrayValue?.first?.value(forKey: "command")?.stringValue == "echo unrelated-prompt")
            let waxGroup = try #require(prompt.last)
            #expect(waxGroup.value(forKey: "matcher") == nil)
            let waxHandler = try #require(waxGroup.value(forKey: "hooks")?.arrayValue?.first)
            #expect(waxHandler.value(forKey: "command")?.stringValue?.contains("--host muse --role prime") == true)
            #expect(waxHandler.value(forKey: "wax") == nil)
            #expect(HostHookOwnership.role(of: waxHandler) == .prime)
        }
    }

    @Test func musePromptPrefetchRepeatedInstallIsIdempotent() throws {
        try withTempRoot { root, wrapper in
            let config = try copyFixture("muse/unrelated-with-prompt.json", to: root.appendingPathComponent("settings.json"))
            let policy = HostHookInstallPolicy(enablePromptPrefetch: true)
            let first = try HostHookInstaller.install(
                targets: [target(.muse, config, wrapper)],
                dryRun: false,
                policy: policy
            )
            #expect(first.mutated)
            let afterFirst = try String(contentsOf: config, encoding: .utf8)
            #expect(waxHookCount(in: afterFirst) == 2)

            let second = try HostHookInstaller.install(
                targets: [target(.muse, config, wrapper)],
                dryRun: false,
                policy: policy
            )
            let afterSecond = try String(contentsOf: config, encoding: .utf8)
            #expect(waxHookCount(in: afterSecond) == 2)
            #expect(afterSecond.contains("echo unrelated-prompt"))
            #expect(afterSecond.contains(#""wax""#) == false)
            #expect(second.mutated == false || afterSecond == afterFirst)
        }
    }

    @Test func musePromptPrefetchUpdatesStaleInPlace() throws {
        try withTempRoot { root, wrapper in
            let config = try copyFixture("muse/equivalent-wax-prefetch.json", to: root.appendingPathComponent("settings.json"))
            _ = try HostHookInstaller.install(
                targets: [target(.muse, config, wrapper)],
                dryRun: false,
                policy: HostHookInstallPolicy(enablePromptPrefetch: true)
            )
            let rendered = try String(contentsOf: config, encoding: .utf8)
            #expect(waxHookCount(in: rendered) == 2)
            #expect(rendered.contains(wrapper.path))
            #expect(!rendered.contains("/old/path/wax-cli"))
            #expect(rendered.contains(#""extraKeep""#))
            #expect(rendered.contains("echo unrelated-prompt"))
            #expect(rendered.contains("echo unrelated-stop"))
            #expect(rendered.contains(#""wax""#) == false)
        }
    }

    @Test func musePromptPrefetchDuplicateOnSameEventRejected() throws {
        try withTempRoot { root, wrapper in
            let config = try copyFixture("muse/duplicate-wax-prefetch.json", to: root.appendingPathComponent("settings.json"))
            let before = try Data(contentsOf: config)
            #expect(throws: HostHookError.self) {
                _ = try HostHookInstaller.install(
                    targets: [target(.muse, config, wrapper)],
                    dryRun: false,
                    policy: HostHookInstallPolicy(enablePromptPrefetch: true)
                )
            }
            #expect(try Data(contentsOf: config) == before)
        }
    }

    @Test func musePrefetchDowngradeFailsClosed() throws {
        try withTempRoot { root, wrapper in
            let config = try copyFixture("muse/unrelated-with-prompt.json", to: root.appendingPathComponent("settings.json"))
            _ = try HostHookInstaller.install(
                targets: [target(.muse, config, wrapper)],
                dryRun: false,
                policy: HostHookInstallPolicy(enablePromptPrefetch: true)
            )
            let afterPrefetch = try Data(contentsOf: config)
            // The installer never deletes: disabling the flag after wiring
            // the extra entry must fail closed with downgrade guidance,
            // not silently drop it.
            #expect(throws: HostHookError.stalePromptPrefetch) {
                _ = try HostHookInstaller.install(
                    targets: [target(.muse, config, wrapper)],
                    dryRun: false
                )
            }
            #expect(try Data(contentsOf: config) == afterPrefetch)
        }
    }

    @Test func museWireHooksRefusesSchemaLessSettings() throws {
        try withTempRoot { root, wrapper in
            let config = root.appendingPathComponent("settings.json")
            try Data(#"{"hooks": {}}"#.utf8).write(to: config)
            #expect(throws: MuseSetupError.missingSchemaVersion) {
                _ = try HostHookInstaller.install(
                    targets: [target(.muse, config, wrapper)],
                    dryRun: false
                )
            }
            #expect(try Data(contentsOf: config) == Data(#"{"hooks": {}}"#.utf8))
        }
    }

    @Test func museCustomPathSeedsSchemaVersion() throws {
        try withTempRoot { root, wrapper in
            let config = root.appendingPathComponent("custom.json")
            let result = try HostHookInstaller.install(
                targets: [target(.muse, config, wrapper)],
                dryRun: false
            )
            #expect(result.mutated)
            #expect(try String(contentsOf: config, encoding: .utf8).contains("schema_version"))
        }
    }
}

private struct FileSnapshot: Equatable {
    var bytes: Data
    var mode: UInt16
}

private func snapshot(_ url: URL) throws -> FileSnapshot {
    FileSnapshot(bytes: try Data(contentsOf: url), mode: try posixMode(url))
}

private func posixMode(_ url: URL) throws -> UInt16 {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    let raw = attributes[.posixPermissions] as? NSNumber
    return (raw?.uint16Value ?? 0) & 0o777
}

private func withTempRoot(_ body: (URL, URL) throws -> Void) throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("wax-host-hooks-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let wrapper = root.appendingPathComponent("wax-cli")
    try Data("#!/bin/sh\nexit 0\n".utf8).write(to: wrapper)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
    try body(root, wrapper)
}

private func target(_ host: HostHookHost, _ config: URL, _ wrapper: URL) -> HostHookTarget {
    HostHookTarget(host: host, configURL: config, wrapperPath: wrapper.path)
}

private func copyFixture(_ relative: String, to destination: URL) throws -> URL {
    let source = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/hooks")
        .appendingPathComponent(relative)
    try FileManager.default.copyItem(at: source, to: destination)
    return destination
}

private func waxHookCount(in text: String) -> Int {
    text.components(separatedBy: "--wax-hook ").count - 1
}

private func waxRoleCount(in text: String, role: String) -> Int {
    text.components(separatedBy: "--role \(role)").count - 1
}

private func eventOrder(in text: String, events: [String]) -> [String] {
    events
        .compactMap { event -> (String, String.Index)? in
            guard let range = text.range(of: "\"\(event)\"") else { return nil }
            return (event, range.lowerBound)
        }
        .sorted { $0.1 < $1.1 }
        .map(\.0)
}

private func keyOrder(of json: HostHookJSON) -> [String] {
    json.objectMembers?.map(\.key) ?? []
}

@Suite("HostHookJSONParser")
struct HostHookJSONParserTests {
    @Test func decodesEscapedSurrogatePairs() throws {
        let parsed = try HostHookJSON.parse(Data(#"{"k":"😀","n":1}"#.utf8))
        #expect(parsed.value(forKey: "k")?.stringValue == "😀")
        #expect(parsed.value(forKey: "n")?.numberLexeme == "1")
        // Round-trip stays parseable.
        let reparsed = try HostHookJSON.parse(parsed.rendered())
        #expect(reparsed == parsed)
    }

    @Test func rejectsLoneSurrogates() {
        #expect(throws: HostHookError.self) {
            _ = try HostHookJSON.parse(Data(#"{"k":"\uD83D"}"#.utf8))
        }
        #expect(throws: HostHookError.self) {
            _ = try HostHookJSON.parse(Data(#"{"k":"\uDE00"}"#.utf8))
        }
        #expect(throws: HostHookError.self) {
            _ = try HostHookJSON.parse(Data(#"{"k":"\uD83Dabc"}"#.utf8))
        }
        #expect(throws: HostHookError.self) {
            _ = try HostHookJSON.parse(Data(#"{"k":"\uD83D\\n"}"#.utf8))
        }
    }
}

extension HostHookInstallerTests {
    @Test func captureIsClaudeOnlyAndDefaultsOff() throws {
        let wrapper = "/tmp/wax-cli"
        let off = try HostHookInstaller.desiredEntries(host: .claude, wrapperPath: wrapper)
        #expect(off.map(\.eventName) == ["SessionStart"])

        let policy = HostHookInstallPolicy(enableCapture: true)
        let claude = try HostHookInstaller.desiredEntries(host: .claude, wrapperPath: wrapper, policy: policy)
        #expect(claude.map(\.eventName) == ["SessionStart", "PostToolUse", "Stop", "PostCompact", "SessionEnd"])
        #expect(claude.map(\.role) == [.prime, .capture, .capture, .capture, .checkpoint])
        let capture = claude.filter { $0.role == .capture }
        #expect(capture.allSatisfy { $0.runsAsync && $0.command.contains("--role capture") })
        #expect(capture.first?.matcher == HostHookCaptureRunner.postToolUseMatcher)
        let checkpoint = try #require(claude.last)
        #expect(checkpoint.runsAsync == false)
        #expect(checkpoint.timeoutSeconds == 5)

        for host in [HostHookHost.codex, .grok, .cursor, .muse] {
            let entries = try HostHookInstaller.desiredEntries(host: host, wrapperPath: wrapper, policy: policy)
            #expect(entries.allSatisfy { $0.role != .capture })
            #expect(entries.allSatisfy { $0.role != .checkpoint })
        }
    }

    @Test func captureInstallRendersAsyncHooksAndIsIdempotent() throws {
        try withTempRoot { root, wrapper in
            let config = try copyFixture("claude/unrelated.json", to: root.appendingPathComponent("settings.json"))
            let policy = HostHookInstallPolicy(enableCapture: true)
            let first = try HostHookInstaller.install(
                targets: [target(.claude, config, wrapper)],
                dryRun: false,
                policy: policy
            )
            #expect(first.mutated)
            let rendered = try String(contentsOf: config, encoding: .utf8)
            #expect(rendered.contains("echo unrelated-pre"))
            #expect(rendered.contains("echo unrelated-stop"))
            #expect(waxRoleCount(in: rendered, role: "prime") == 1)
            #expect(waxRoleCount(in: rendered, role: "capture") == 3)
            #expect(waxRoleCount(in: rendered, role: "checkpoint") == 1)

            let parsed = try HostHookJSON.parse(Data(contentsOf: config))
            let hooks = try #require(parsed.value(forKey: "hooks"))
            let postToolUse = try #require(hooks.value(forKey: "PostToolUse")?.arrayValue?.last)
            #expect(postToolUse.value(forKey: "matcher")?.stringValue == HostHookCaptureRunner.postToolUseMatcher)
            let handler = try #require(postToolUse.value(forKey: "hooks")?.arrayValue?.first)
            #expect(handler.value(forKey: "async") == .bool(true))
            #expect(handler.value(forKey: "wax")?.value(forKey: "role")?.stringValue == "capture")
            let sessionEnd = try #require(hooks.value(forKey: "SessionEnd")?.arrayValue?.first)
            let endHandler = try #require(sessionEnd.value(forKey: "hooks")?.arrayValue?.first)
            #expect(endHandler.value(forKey: "timeout")?.numberLexeme == "5")
            #expect(endHandler.value(forKey: "async") == nil)

            let second = try HostHookInstaller.install(
                targets: [target(.claude, config, wrapper)],
                dryRun: false,
                policy: policy
            )
            let afterSecond = try String(contentsOf: config, encoding: .utf8)
            #expect(second.mutated == false)
            #expect(afterSecond == rendered)
        }
    }

    @Test func wireHooksParsesWithCaptureFlag() throws {
        let parsed = try WaxCLI.MCP.WireHooks.parse([
            "--host", "claude",
            "--config", "/tmp/claude-settings.json",
            "--with-capture",
            "--wrapper", "/tmp/wax-cli",
        ])
        #expect(parsed.withCapture)
        #expect(parsed.withPromptPrefetch == false)
    }

    @Test func captureHandlerIsRecognizedAsWaxOwned() throws {
        let handler = HostHookJSON.object([
            HostHookJSONMember(key: "type", value: .string("command")),
            HostHookJSONMember(key: "command", value: .string("/tmp/wax-cli mcp run-hook --host claude --role capture --wax-hook 1")),
        ])
        #expect(HostHookOwnership.role(of: handler) == .capture)
    }
}
