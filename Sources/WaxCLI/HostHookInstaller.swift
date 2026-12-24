import Foundation
import Wax
import WaxBroker

enum HostHookHost: String, Sendable, CaseIterable {
    case claude
    case codex
    case grok
    case cursor
    case muse
}

extension HostHookHost {
    /// Thin adapter over the canonical host vocabulary.
    var registry: MCPHostRegistry.Host {
        switch self {
        case .claude: return .claude
        case .codex: return .codex
        case .grok: return .grok
        case .cursor: return .cursor
        case .muse: return .muse
        }
    }
}

enum HostOwnershipLevel: String, Sendable {
    case a
    case b
    case c
}

enum HostHookRole: String, Sendable {
    case prime
    case checkpoint
    /// Zero-LLM capture: spools tool use, the last assistant message, and
    /// compaction summaries, then writes a handoff (claude only).
    case capture
    /// Claude `PreToolUse` on `Read`: memories tagged with the file being read.
    case fileContext = "file-context"
}

struct HostHookInstallPolicy: Equatable, Sendable {
    var ownership: HostOwnershipLevel = .b
    var enableCursorStartHook: Bool = false
    var requiresLiveInjectionProbe: Bool = true
    /// Also wire a read-only prime hook on `UserPromptSubmit` so every
    /// prompt prefetches project recall. Consulted only for nested-matcher
    /// hosts (claude, codex, grok, muse); default off. Verified live on
    /// Muse; other nested-matcher hosts accept the same event shape but a
    /// host that does not fire it simply never runs the hook.
    var enablePromptPrefetch: Bool = false
    /// Also wire zero-LLM capture (PostToolUse, Stop, PostCompact) plus a
    /// SessionEnd checkpoint that writes the captured handoff. Claude only;
    /// default off.
    var enableCapture: Bool = false

    /// Event the prompt-prefetch hook wires to. Shared by desired-entry
    /// construction and stale-hook detection so the two cannot drift.
    static let promptPrefetchEventName = "UserPromptSubmit"

    /// Host-side timeout for the session-start prime. Hosts cancel a hook at
    /// its timeout and discard its output, so it must outlast the prime's own
    /// probe deadline (`MCPPrimeRunner.defaultTimeoutSeconds`) plus process
    /// start. A down broker still fails fast: prime never starts one.
    static let primeTimeoutSeconds = 12

    /// Host-side timeout for the prompt prefetch. It blocks the user's
    /// prompt, so its probe gets `MCPPrimeRunner.promptPrefetchTimeoutSeconds`
    /// and this leaves room for process start.
    static let promptPrefetchTimeoutSeconds = 4

    /// Host-side timeout for the checkpoint hook (probe deadline 1.5s).
    static let checkpointTimeoutSeconds = 2

    /// Also wire `PreToolUse` on `Read` so opening a file injects Wax
    /// memories tagged with it (`remember(files:)`). Claude only; default off.
    var enableFileContext: Bool = false

    static let fileContextEventName = "PreToolUse"
    static let fileContextMatcher = "Read"
    /// Host timeout for the file-context hook. The runner's own deadline is
    /// shorter, so the host never discards a late answer.
    static let fileContextTimeoutSeconds = 3

    static let `default` = HostHookInstallPolicy()
}

struct HostHookTarget: Equatable, Sendable {
    var host: HostHookHost
    var configURL: URL
    var wrapperPath: String
}

struct HostHookDesiredEntry: Equatable, Sendable {
    var eventName: String
    var role: HostHookRole
    var command: String
    var matcher: String?
    var timeoutSeconds: Int?
    var requiresLiveInjectionProbe: Bool
    /// Muse skips handlers with unrecognized keys, so muse handlers omit the `wax` marker.
    var includeOwnershipMarker: Bool = true
    /// Render `"async": true` so the host never waits on the hook.
    var runsAsync: Bool = false
    /// Rewrite `timeout` when updating an existing Wax handler in place.
    var updatesTimeout: Bool = false
}

struct HostHookPreview: Equatable, Sendable {
    var host: HostHookHost
    var configURL: URL
    var rendered: String
}

struct HostHookInstallResult: Equatable, Sendable {
    var dryRun: Bool
    var mutated: Bool
    var previews: [HostHookPreview]
}

enum HostHookError: Error, Equatable, LocalizedError {
    case malformedJSON
    case unknownSchemaVersion(String)
    case duplicateWaxHooks(String)
    case concurrentModification
    case relativeWrapperPath
    case unsafeWrapperPath
    case symlinkConfig
    case writeFailed(String)
    case unsupportedHost(String)
    case hostConfigCountMismatch
    case validationFailed
    case museSettingsSeedRefused
    case stalePromptPrefetch

    var isUnknownSchemaVersion: Bool {
        if case .unknownSchemaVersion = self { return true }
        return false
    }

    var isMalformedJSON: Bool {
        if case .malformedJSON = self { return true }
        return false
    }

    var isConcurrentModification: Bool {
        if case .concurrentModification = self { return true }
        return false
    }

    var errorDescription: String? {
        switch self {
        case .malformedJSON:
            return "Host hook config is not valid JSON."
        case .unknownSchemaVersion(let version):
            return "Unsupported host hook schema version (\(version)). Refusing to modify the file."
        case .duplicateWaxHooks(let message):
            return "Duplicate or conflicting Wax-managed hooks: \(message)"
        case .concurrentModification:
            return "Host hook config changed while wiring; aborting without overwrite."
        case .relativeWrapperPath:
            return "Hook wrapper path must be absolute."
        case .unsafeWrapperPath:
            return "Hook wrapper path contains unsafe characters."
        case .symlinkConfig:
            return "Refusing to write a symlinked host hook config."
        case .writeFailed(let message):
            return "Host hook write failed: \(message)"
        case .unsupportedHost(let host):
            return "Unsupported host '\(host)'. Supported: \(MCPHostRegistry.wireHookNames.joined(separator: ", "))."
        case .hostConfigCountMismatch:
            return "--host and --config must be paired one-to-one."
        case .validationFailed:
            return "Rendered hook config failed validation before write."
        case .museSettingsSeedRefused:
            return "Refusing to create settings.json for muse: create settings.json with schema_version 1 first, then re-run wire-hooks."
        case .stalePromptPrefetch:
            return "Wax prime already exists on UserPromptSubmit, likely from a previous --with-prompt-prefetch run. Re-run wire-hooks with --with-prompt-prefetch to keep it, or remove that hook manually."
        }
    }
}

enum HostHookCommand {
    static func requireAbsolute(_ path: String) throws {
        guard path.hasPrefix("/") else {
            throw HostHookError.relativeWrapperPath
        }
    }

    static func line(wrapperPath: String, host: HostHookHost, role: HostHookRole) throws -> String {
        try requireAbsolute(wrapperPath)
        let executable = try quote(wrapperPath)
        return "\(executable) mcp run-hook --host \(host.rawValue) --role \(role.rawValue) --wax-hook 1"
    }

    static func quote(_ path: String) throws -> String {
        if path.contains("\0") || path.contains("\n") || path.contains("\r") || path.contains("'") {
            throw HostHookError.unsafeWrapperPath
        }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-+/@:~")
        if path.unicodeScalars.allSatisfy({ allowed.contains($0) }) {
            return path
        }
        return "'\(path)'"
    }
}

enum HostHookInstaller {
    static func desiredEntries(
        host: HostHookHost,
        wrapperPath: String,
        policy: HostHookInstallPolicy = .default
    ) throws -> [HostHookDesiredEntry] {
        try HostHookCommand.requireAbsolute(wrapperPath)
        let registry = host.registry
        let startName = registry.startEventName
        let endName = registry.endEventName

        let matcher = registry.primeMatcher

        var entries: [HostHookDesiredEntry] = []
        let includePrime = registry.includesPrime(enableCursorStartHook: policy.enableCursorStartHook)
        let includeOwnershipMarker = host != .muse

        if includePrime {
            entries.append(
                HostHookDesiredEntry(
                    eventName: startName,
                    role: .prime,
                    command: try HostHookCommand.line(wrapperPath: wrapperPath, host: host, role: .prime),
                    matcher: matcher,
                    timeoutSeconds: HostHookInstallPolicy.primeTimeoutSeconds,
                    requiresLiveInjectionProbe: registry.requiresLiveInjectionProbeForPrime && policy.requiresLiveInjectionProbe,
                    includeOwnershipMarker: includeOwnershipMarker
                )
            )
        }

        if host.registry.usesNestedMatcherDocument, policy.enablePromptPrefetch {
            entries.append(
                HostHookDesiredEntry(
                    eventName: HostHookInstallPolicy.promptPrefetchEventName,
                    role: .prime,
                    command: try HostHookCommand.line(wrapperPath: wrapperPath, host: host, role: .prime),
                    matcher: nil,
                    timeoutSeconds: HostHookInstallPolicy.promptPrefetchTimeoutSeconds,
                    requiresLiveInjectionProbe: false,
                    includeOwnershipMarker: includeOwnershipMarker
                )
            )
        }

        if host == .claude, policy.enableFileContext {
            entries.append(
                HostHookDesiredEntry(
                    eventName: HostHookInstallPolicy.fileContextEventName,
                    role: .fileContext,
                    command: try HostHookCommand.line(wrapperPath: wrapperPath, host: host, role: .fileContext),
                    matcher: HostHookInstallPolicy.fileContextMatcher,
                    timeoutSeconds: HostHookInstallPolicy.fileContextTimeoutSeconds,
                    requiresLiveInjectionProbe: false,
                    includeOwnershipMarker: includeOwnershipMarker
                )
            )
        }

        let wantsCheckpoint = policy.ownership == .a || (policy.enableCapture && host == .claude)
        if policy.enableCapture, host == .claude {
            let captureCommand = try HostHookCommand.line(wrapperPath: wrapperPath, host: host, role: .capture)
            let captureEvents: [(String, String?)] = [
                ("PostToolUse", HostHookCaptureRunner.postToolUseMatcher),
                ("Stop", nil),
                ("PostCompact", nil),
            ]
            for (eventName, captureMatcher) in captureEvents {
                entries.append(
                    HostHookDesiredEntry(
                        eventName: eventName,
                        role: .capture,
                        command: captureCommand,
                        matcher: captureMatcher,
                        timeoutSeconds: 30,
                        requiresLiveInjectionProbe: false,
                        includeOwnershipMarker: includeOwnershipMarker,
                        runsAsync: true,
                        updatesTimeout: true
                    )
                )
            }
        }

        if wantsCheckpoint {
            // SessionEnd hooks share a 1.5s budget by default; a per-hook
            // timeout raises it, so give the handoff write room when capture
            // is on.
            let checkpointTimeout = policy.enableCapture && host == .claude ? 5 : HostHookInstallPolicy.checkpointTimeoutSeconds
            entries.append(
                HostHookDesiredEntry(
                    eventName: endName,
                    role: .checkpoint,
                    command: try HostHookCommand.line(wrapperPath: wrapperPath, host: host, role: .checkpoint),
                    matcher: nil,
                    timeoutSeconds: checkpointTimeout,
                    requiresLiveInjectionProbe: false,
                    includeOwnershipMarker: includeOwnershipMarker,
                    updatesTimeout: checkpointTimeout != HostHookInstallPolicy.checkpointTimeoutSeconds
                )
            )
        }
        return entries
    }

    static func install(
        targets: [HostHookTarget],
        dryRun: Bool,
        policy: HostHookInstallPolicy = .default,
        writer: HostHookTransactionWriter = HostHookTransactionWriter()
    ) throws -> HostHookInstallResult {
        var plans: [HostHookWritePlan] = []
        var previews: [HostHookPreview] = []

        for target in targets {
            try HostHookCommand.requireAbsolute(target.wrapperPath)
            try HostHookTransactionWriter.refuseSymlink(target.configURL)

            let entries = try desiredEntries(
                host: target.host,
                wrapperPath: target.wrapperPath,
                policy: policy
            )
            let exists = FileManager.default.fileExists(atPath: target.configURL.path)
            if exists {
                try HostHookTransactionWriter.refuseSymlink(target.configURL)
            } else {
                try HostHookTransactionWriter.refuseSymlink(target.configURL.deletingLastPathComponent())
            }

            if entries.isEmpty {
                if exists {
                    let bytes = try Data(contentsOf: target.configURL)
                    let document = try HostHookJSON.parse(bytes)
                    try HostHookSchema.validate(document, host: target.host)
                    previews.append(
                        HostHookPreview(
                            host: target.host,
                            configURL: target.configURL,
                            rendered: String(decoding: bytes, as: UTF8.self)
                        )
                    )
                }
                continue
            }

            let originalBytes: Data?
            let document: HostHookJSON
            if exists {
                let bytes = try Data(contentsOf: target.configURL)
                originalBytes = bytes
                document = try HostHookJSON.parse(bytes)
            } else {
                if target.host == .muse, target.configURL.lastPathComponent == "settings.json" {
                    throw HostHookError.museSettingsSeedRefused
                }
                originalBytes = nil
                document = HostHookSchema.seed(host: target.host)
            }

            try HostHookSchema.validate(document, host: target.host)
            let merged = try HostHookAdapterRouter.merge(
                host: target.host,
                document: document,
                entries: entries
            )
            let renderedData = merged.rendered()
            let roundTrip = try HostHookJSON.parse(renderedData)
            guard roundTrip == merged else {
                throw HostHookError.validationFailed
            }

            let renderedString = String(decoding: renderedData, as: UTF8.self)
            previews.append(
                HostHookPreview(host: target.host, configURL: target.configURL, rendered: renderedString)
            )

            if let originalBytes, originalBytes == renderedData {
                continue
            }

            let mode: UInt16
            if exists {
                mode = try HostHookTransactionWriter.posixMode(of: target.configURL)
            } else {
                mode = 0o600
            }

            plans.append(
                HostHookWritePlan(
                    url: target.configURL,
                    originalBytes: originalBytes,
                    preimageHash: HostHookTransactionWriter.hash(originalBytes ?? Data()),
                    renderedBytes: renderedData,
                    originalMode: mode
                )
            )
        }

        if dryRun {
            return HostHookInstallResult(dryRun: true, mutated: false, previews: previews)
        }
        if !plans.isEmpty {
            try writer.commit(plans)
        }
        return HostHookInstallResult(dryRun: false, mutated: !plans.isEmpty, previews: previews)
    }
}

enum HostHookSchema {
    static func seed(host: HostHookHost) -> HostHookJSON {
        if host == .muse {
            // Muse rejects files without schema_version; seed it so custom
            // (non-settings.json) muse targets start valid. settings.json
            // itself is never seeded (museSettingsSeedRefused).
            return .object([
                HostHookJSONMember(key: "schema_version", value: .number("1"))
            ])
        }
        if host.registry.usesNestedMatcherDocument {
            return .object([])
        }
        return .object([
            HostHookJSONMember(key: "version", value: .number("1")),
            HostHookJSONMember(key: "hooks", value: .object([])),
        ])
    }

    static func validate(_ document: HostHookJSON, host: HostHookHost) throws {
        guard document.objectMembers != nil else {
            throw HostHookError.malformedJSON
        }
        if host == .muse {
            try MuseSetup.requireSupportedSchema(document)
        }
        let version = document.value(forKey: "version")
        if !host.registry.usesNestedMatcherDocument, version == nil {
            throw HostHookError.unknownSchemaVersion("missing")
        }
        if let version {
            try acceptVersion(version)
        }
        if let hooks = document.value(forKey: "hooks"), hooks.objectMembers == nil {
            throw HostHookError.malformedJSON
        }
    }

    static func acceptVersion(_ version: HostHookJSON) throws {
        switch version {
        case .number(let lexeme) where lexeme == "1" || lexeme == "1.0":
            return
        case .string("1"):
            return
        case .number(let lexeme):
            throw HostHookError.unknownSchemaVersion(lexeme)
        case .string(let value):
            throw HostHookError.unknownSchemaVersion(value)
        default:
            throw HostHookError.unknownSchemaVersion("unsupported")
        }
    }
}
