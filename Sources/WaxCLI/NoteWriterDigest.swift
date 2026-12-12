import Foundation
import Wax

/// What a note writer reads: a compact, chronological, scrubbed account of one
/// host session.
///
/// Built from the richest source the host leaves on disk. For Claude Code that
/// is the session transcript (prompts, assistant text, tool calls and short
/// tool results, errors kept). Any other host falls back to the hook spool,
/// which every capture-enabled host writes the same way. Every string passes
/// through ``PrivateContentFilter`` before it is kept, and nothing here leaves
/// the machine unless the chosen backend sends it.
struct NoteWriterDigest: Equatable, Sendable {
    var sessionID: String
    var host: String
    var cwd: String
    var gitBranch: String
    var title: String
    /// Chronological lines such as `USER: …`, `TOOL Edit src/a.swift`, `ERROR: …`.
    var lines: [String]
    /// Repo-relative paths the session changed, for `wax.files` on the notes.
    var changedFiles: [String]

    /// The digest as one prompt body, trimmed from the front to `maxCharacters`.
    ///
    /// The header and the first request always stay; the oldest activity goes
    /// first, since the end of a session is where its conclusions are.
    func render(maxCharacters: Int) -> String {
        var header: [String] = []
        if !title.isEmpty { header.append("Session title: \(title)") }
        if !cwd.isEmpty { header.append("Working directory: \(cwd)") }
        if !gitBranch.isEmpty, gitBranch != "HEAD" { header.append("Branch: \(gitBranch)") }
        let headerText = header.joined(separator: "\n")
        let budget = max(0, maxCharacters - headerText.count - 40)

        let firstUser = lines.firstIndex { $0.hasPrefix("USER: ") }
        // The first request frames the whole session: reserve room for it.
        let reserved = firstUser.map { min(lines[$0].count + 1, max(80, budget / 4)) } ?? 0
        var kept: [String] = []
        var used = reserved
        var droppedAny = false
        for (index, line) in lines.enumerated().reversed() {
            if index == firstUser { continue }
            let cost = line.count + 1
            if used + cost > budget {
                droppedAny = true
                break
            }
            kept.append(line)
            used += cost
        }
        kept.reverse()
        if droppedAny { kept.insert("…(earlier activity omitted)", at: 0) }
        if let firstUser {
            kept.insert(HostHookHandoffBuilder.truncate(lines[firstUser], to: max(1, reserved - 1)), at: 0)
        }
        return ([headerText, "Transcript:", kept.joined(separator: "\n")]
            .filter { !$0.isEmpty }).joined(separator: "\n")
    }
}

enum NoteWriterDigestBuilder {
    static let maxUserCharacters = 800
    static let maxAssistantCharacters = 700
    static let maxCommandCharacters = 240
    static let maxResultCharacters = 240
    static let maxErrorCharacters = 500
    static let maxCompactCharacters = 2_000
    static let maxTranscriptBytes = 64 * 1024 * 1024

    /// Read-only tools are summarised by their target only; their output is noise.
    static let quietTools: Set<String> = ["Read", "Glob", "Grep", "LS", "TodoWrite", "TaskCreate", "TaskUpdate"]

    static func fromClaudeTranscript(url: URL) -> NoteWriterDigest? {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber,
              size.intValue <= maxTranscriptBytes,
              let data = try? Data(contentsOf: url)
        else { return nil }
        return fromClaudeTranscript(data: data, fallbackSessionID: url.deletingPathExtension().lastPathComponent)
    }

    static func fromClaudeTranscript(data: Data, fallbackSessionID: String) -> NoteWriterDigest? {
        var digest = NoteWriterDigest(
            sessionID: "", host: "claude", cwd: "", gitBranch: "", title: "", lines: [], changedFiles: []
        )
        var changed: [String] = []
        // tool_use id -> tool name, so a result can be labelled and quiet tools skipped.
        var toolNames: [String: String] = [:]
        var sawConversation = false

        for raw in data.split(separator: 0x0A) where !raw.isEmpty {
            guard let object = (try? JSONSerialization.jsonObject(with: Data(raw))) as? [String: Any] else {
                continue
            }
            let type = object["type"] as? String ?? ""
            if type == "summary" {
                if let title = object["summary"] as? String {
                    digest.title = ClaudeTranscriptReader.scrubbedLine(title, limit: 160)
                }
                continue
            }
            guard type == "user" || type == "assistant" else { continue }
            if object["isSidechain"] as? Bool == true { continue }
            sawConversation = true
            if digest.sessionID.isEmpty, let id = object["sessionId"] as? String { digest.sessionID = id }
            if digest.cwd.isEmpty, let cwd = object["cwd"] as? String { digest.cwd = cwd }
            if let branch = object["gitBranch"] as? String, !branch.isEmpty { digest.gitBranch = branch }
            let content = (object["message"] as? [String: Any])?["content"]

            if type == "user" {
                if object["isCompactSummary"] as? Bool == true {
                    let text = scrub(ClaudeTranscriptReader.userText(content), limit: maxCompactCharacters)
                    if !text.isEmpty { digest.lines.append("COMPACTED CONTEXT SUMMARY: \(text)") }
                    continue
                }
                if let blocks = content as? [[String: Any]] {
                    for block in blocks where block["type"] as? String == "tool_result" {
                        if let line = resultLine(block, toolNames: toolNames) { digest.lines.append(line) }
                    }
                }
                let text = ClaudeTranscriptReader.userText(content)
                if object["isMeta"] as? Bool != true, ClaudeTranscriptReader.isHumanPrompt(text) {
                    let scrubbed = scrub(text, limit: maxUserCharacters)
                    if !scrubbed.isEmpty { digest.lines.append("USER: \(scrubbed)") }
                }
                continue
            }

            if let text = content as? String {
                let scrubbed = scrub(text, limit: maxAssistantCharacters)
                if !scrubbed.isEmpty { digest.lines.append("ASSISTANT: \(scrubbed)") }
                continue
            }
            guard let blocks = content as? [[String: Any]] else { continue }
            for block in blocks {
                switch block["type"] as? String {
                case "text":
                    let scrubbed = scrub(block["text"] as? String ?? "", limit: maxAssistantCharacters)
                    if !scrubbed.isEmpty { digest.lines.append("ASSISTANT: \(scrubbed)") }
                case "tool_use":
                    let name = block["name"] as? String ?? "tool"
                    if let id = block["id"] as? String { toolNames[id] = name }
                    let input = block["input"] as? [String: Any] ?? [:]
                    if let line = toolLine(name: name, input: input, cwd: digest.cwd) {
                        digest.lines.append(line)
                    }
                    if HostHookCaptureRunner.capturedTools.contains(name), name != "Bash",
                       let path = filePath(input) {
                        changed.append(relative(path, to: digest.cwd))
                    }
                default:
                    continue
                }
            }
        }
        guard sawConversation, !digest.lines.isEmpty else { return nil }
        if digest.sessionID.isEmpty { digest.sessionID = fallbackSessionID }
        digest.changedFiles = uniqueKeepingLast(changed)
        return digest
    }

    /// Host-agnostic fallback: the capture spool any wired host writes.
    static func fromSpool(entries: [HostHookSpoolEntry], host: String, sessionID: String) -> NoteWriterDigest? {
        let cwd = entries.last { $0.cwd != nil }?.cwd ?? ""
        var digest = NoteWriterDigest(
            sessionID: sessionID, host: host, cwd: cwd, gitBranch: "", title: "", lines: [], changedFiles: []
        )
        var changed: [String] = []
        for entry in entries {
            switch entry.kind {
            case .tool:
                if let command = entry.command, !command.isEmpty {
                    digest.lines.append("TOOL Bash: \(HostHookHandoffBuilder.truncate(command, to: maxCommandCharacters))")
                } else if let path = entry.path, !path.isEmpty {
                    let shown = relative(path, to: cwd)
                    digest.lines.append("TOOL \(entry.tool ?? "Edit") \(shown)")
                    changed.append(shown)
                }
            case .stop:
                if let text = entry.text, !text.isEmpty {
                    digest.lines.append("ASSISTANT: \(HostHookHandoffBuilder.truncate(text, to: maxAssistantCharacters))")
                }
            case .compact:
                if let text = entry.text, !text.isEmpty {
                    digest.lines.append("COMPACTED CONTEXT SUMMARY: \(HostHookHandoffBuilder.truncate(text, to: maxCompactCharacters))")
                }
            }
        }
        guard !digest.lines.isEmpty else { return nil }
        digest.changedFiles = uniqueKeepingLast(changed)
        return digest
    }

    static func toolLine(name: String, input: [String: Any], cwd: String) -> String? {
        switch name {
        case "Bash":
            guard let command = input["command"] as? String else { return nil }
            let text = HostHookHandoffBuilder.truncate(
                HostHookHandoffBuilder.oneLine(PrivateContentFilter.scrub(command)), to: maxCommandCharacters
            )
            return text.isEmpty ? nil : "TOOL Bash: \(text)"
        case "Grep", "Glob":
            let pattern = (input["pattern"] as? String) ?? ""
            let text = ClaudeTranscriptReader.scrubbedLine(pattern, limit: 120)
            return text.isEmpty ? nil : "TOOL \(name) \(text)"
        case "TodoWrite", "TaskCreate", "TaskUpdate":
            return nil
        default:
            if let path = filePath(input) {
                return "TOOL \(name) \(relative(PrivateContentFilter.scrub(path), to: cwd))"
            }
            return "TOOL \(name)"
        }
    }

    static func resultLine(_ block: [String: Any], toolNames: [String: String]) -> String? {
        let name = (block["tool_use_id"] as? String).flatMap { toolNames[$0] } ?? ""
        let isError = block["is_error"] as? Bool == true
        if !isError, quietTools.contains(name) { return nil }
        let text: String
        if let string = block["content"] as? String {
            text = string
        } else if let parts = block["content"] as? [[String: Any]] {
            text = parts.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
                .joined(separator: "\n")
        } else {
            text = ""
        }
        let limit = isError ? maxErrorCharacters : maxResultCharacters
        let scrubbed = HostHookHandoffBuilder.truncate(
            HostHookHandoffBuilder.oneLine(PrivateContentFilter.scrub(text)), to: limit
        )
        guard !scrubbed.isEmpty else { return nil }
        // Successful edits echo the file back; that is noise for a note writer.
        if !isError, ["Edit", "Write", "MultiEdit", "NotebookEdit"].contains(name) { return nil }
        return isError ? "ERROR (\(name.isEmpty ? "tool" : name)): \(scrubbed)" : "RESULT: \(scrubbed)"
    }

    static func filePath(_ input: [String: Any]) -> String? {
        for key in ["file_path", "notebook_path", "path"] {
            if let value = input[key] as? String, !value.isEmpty { return value }
        }
        return nil
    }

    private static func scrub(_ text: String, limit: Int) -> String {
        HostHookHandoffBuilder.truncate(
            PrivateContentFilter.scrub(text).trimmingCharacters(in: .whitespacesAndNewlines),
            to: limit
        )
    }

    static func relative(_ path: String, to cwd: String) -> String {
        guard !cwd.isEmpty else { return path }
        let base = cwd.hasSuffix("/") ? cwd : cwd + "/"
        return path.hasPrefix(base) ? String(path.dropFirst(base.count)) : path
    }

    static func uniqueKeepingLast(_ values: [String]) -> [String] {
        var seen = Set<String>()
        var reversed: [String] = []
        for value in values.reversed() where seen.insert(value).inserted {
            reversed.append(value)
        }
        return reversed.reversed()
    }
}
