import Foundation

/// Plays Claude Code or Codex, as far as their hooks go: it has settings, writes conversations down,
/// and runs the commands from its settings when something happens.
struct FakeAgent {
    let kind: Setup.Kind
    /// Stands in for the folder of the user.
    let home: URL
    /// The file with its hooks.
    var settings: URL {
        home.appending(path: kind == .codex ? ".codex/hooks.json" : ".claude/settings.json")
    }
    var environment: [String: String] {
        [
            "HOME": home.path(percentEncoded: false),
            "CLAUDE_CONFIG_DIR": home.appending(path: ".claude").path(percentEncoded: false),
            "CODEX_HOME": home.appending(path: ".codex").path(percentEncoded: false),
            "CLAUDE_CODE_ENTRYPOINT": "cli",
            "PATH": home.appending(path: "bin").path(percentEncoded: false) + ":/usr/bin:/bin",
        ]
    }

    init(_ kind: Setup.Kind, home: URL, settings: String) throws {
        self.kind = kind
        self.home = home
        let files = FileManager.default
        for folder in [".claude/projects/x", ".codex", "bin"] {
            try files.createDirectory(at: home.appending(path: folder), withIntermediateDirectories: true)
        }
        try settings.write(to: self.settings, atomically: true, encoding: .utf8)
        // Wax gives an agent its tools with the command of that agent.
        let command = home.appending(path: kind == .codex ? "bin/codex" : "bin/claude")
        try "#!/bin/sh\necho \"$@\" >> \"$HOME/asked.txt\"\n".write(to: command, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: command.path(percentEncoded: false))
    }

    /// What Wax asked the command of the agent to do.
    var asked: String {
        (try? String(contentsOf: home.appending(path: "asked.txt"), encoding: .utf8)) ?? ""
    }

    /// The commands to run at some moment that came from Wax.
    func hooks(for moment: String) throws -> [String] {
        let all = try JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as? [String: Any]
        let groups = (all?["hooks"] as? [String: Any])?[moment] as? [[String: Any]] ?? []
        return groups.flatMap { $0["hooks"] as? [[String: Any]] ?? [] }.compactMap { $0["command"] as? String }
            .filter { $0.contains("wax") }
    }

    struct Talk {
        let agent: FakeAgent
        let id: String
        let folder: URL
        private var file: URL { agent.home.appending(path: ".claude/projects/x/\(id).jsonl") }

        /// Writes down what the user or Claude Code said.
        func say(_ who: String, _ text: String) throws {
            var all = (try? Data(contentsOf: file)) ?? Data()
            let line: [String: Any] = [
                "type": who, "uuid": UUID().uuidString, "sessionId": id, "cwd": folder.path(percentEncoded: false),
                "timestamp": Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(.now), "entrypoint": "cli",
                "message": ["role": who, "content": [["type": "text", "text": text]]],
            ]
            all += try JSONSerialization.data(withJSONObject: line) + Data("\n".utf8)
            try all.write(to: file)
        }

        /// Something happens in the conversation. Returns what the agent is told because of it. Codex
        /// also says to its hooks what it answered.
        func reach(_ moment: String, prompt: String = "", answer: String? = nil) async throws -> String {
            var about: [String: Any] = [
                "hook_event_name": moment, "session_id": id, "transcript_path": file.path(percentEncoded: false),
                "cwd": folder.path(percentEncoded: false), "prompt": prompt, "turn_id": "\(id)-1",
            ]
            about["last_assistant_message"] = answer
            let input = String(decoding: try JSONSerialization.data(withJSONObject: about), as: UTF8.self)
            var told = ""
            for hook in try agent.hooks(for: moment) {
                let environment = agent.environment.merging(["CLAUDE_PROJECT_DIR": folder.path(percentEncoded: false)]) { $1 }
                let output = try await Command.run(
                    URL(filePath: "/bin/sh"), ["-c", hook], input: input, environment: environment)
                guard !output.isEmpty else { continue }
                let reply = try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any]
                told += (reply?["hookSpecificOutput"] as? [String: Any])?["additionalContext"] as? String ?? ""
            }
            return told
        }
    }
}
