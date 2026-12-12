import Foundation

/// Finds Wax hooks in Claude Code settings whose timeout is shorter than the role
/// needs. Claude Code cancels a hook at its timeout and drops its output, so such
/// an entry silently loses the memory it was meant to inject. Older `wire-hooks`
/// wrote a 2 second SessionStart prime; while that entry exists the Wax plugin
/// also skips its own prime, so re-running `wire-hooks` or removing the entry is
/// the only way out.
enum ClaudeHookTimeoutAudit {
    struct Finding: Equatable, Sendable {
        var settingsPath: String
        var event: String
        var role: String
        var timeoutSeconds: Double
        var minimumSeconds: Int
    }

    /// The shortest timeout each Wax role needs on each Claude Code event, from the
    /// same policy `wire-hooks` writes. Nil for a role or event Wax does not time.
    static func minimumSeconds(role: String, event: String) -> Int? {
        switch (role, event) {
        case ("prime", HostHookInstallPolicy.promptPrefetchEventName):
            return HostHookInstallPolicy.promptPrefetchTimeoutSeconds
        case ("prime", _):
            return HostHookInstallPolicy.primeTimeoutSeconds
        case (HostHookRole.fileContext.rawValue, _):
            return HostHookInstallPolicy.fileContextTimeoutSeconds
        case ("checkpoint", _):
            return HostHookInstallPolicy.checkpointTimeoutSeconds
        default:
            return nil
        }
    }

    /// Claude Code's default for a command hook with no timeout is 60 seconds,
    /// which covers every role.
    static func findings(settingsData: Data, settingsPath: String) -> [Finding] {
        guard let root = (try? JSONSerialization.jsonObject(with: settingsData)) as? [String: Any],
              let hooks = root["hooks"] as? [String: Any] else {
            return []
        }
        var result: [Finding] = []
        for event in hooks.keys.sorted() {
            guard let groups = hooks[event] as? [[String: Any]] else { continue }
            for group in groups {
                guard let handlers = group["hooks"] as? [[String: Any]] else { continue }
                for handler in handlers {
                    guard let command = handler["command"] as? String,
                          command.contains("run-hook"),
                          let role = role(in: command),
                          let minimum = minimumSeconds(role: role, event: event),
                          let timeout = (handler["timeout"] as? NSNumber)?.doubleValue,
                          timeout < Double(minimum) else {
                        continue
                    }
                    result.append(Finding(
                        settingsPath: settingsPath,
                        event: event,
                        role: role,
                        timeoutSeconds: timeout,
                        minimumSeconds: minimum
                    ))
                }
            }
        }
        return result
    }

    /// Settings files Claude Code reads for user hooks.
    static func settingsURLs(environment: [String: String] = ProcessInfo.processInfo.environment) -> [URL] {
        let configDirectory = environment["CLAUDE_CONFIG_DIR"].flatMap { $0.isEmpty ? nil : $0 }
            ?? URL(fileURLWithPath: environment["HOME"]
                ?? FileManager.default.homeDirectoryForCurrentUser.path)
                .appendingPathComponent(".claude").path
        let directory = URL(fileURLWithPath: configDirectory, isDirectory: true)
        return [
            directory.appendingPathComponent("settings.json"),
            directory.appendingPathComponent("settings.local.json"),
        ]
    }

    static func warnings(environment: [String: String] = ProcessInfo.processInfo.environment) -> [String] {
        settingsURLs(environment: environment).flatMap { url -> [String] in
            guard let data = try? Data(contentsOf: url) else { return [] }
            return findings(settingsData: data, settingsPath: url.path).map(message(for:))
        }
    }

    static func message(for finding: Finding) -> String {
        let timeout = finding.timeoutSeconds.rounded() == finding.timeoutSeconds
            ? String(Int(finding.timeoutSeconds))
            : String(finding.timeoutSeconds)
        return "\(finding.settingsPath) runs the Wax \(finding.role) hook on \(finding.event) with timeout \(timeout)s, "
            + "but it needs \(finding.minimumSeconds)s. Claude Code cancels it before a cold broker answers and drops the "
            + "recalled memory, and the Wax plugin skips its own \(finding.role) hook while this entry exists. "
            + "Run `wax-cli mcp wire-hooks --host claude --config \(finding.settingsPath)` to raise it, "
            + "or remove the entry if you use the Wax plugin."
    }

    private static func role(in command: String) -> String? {
        let parts = command.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        for (index, part) in parts.enumerated() {
            if part == "--role", index + 1 < parts.count {
                return parts[index + 1].trimmingCharacters(in: CharacterSet(charactersIn: "\"'")).lowercased()
            }
            if part.hasPrefix("--role=") {
                return String(part.dropFirst("--role=".count))
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                    .lowercased()
            }
        }
        return nil
    }
}
