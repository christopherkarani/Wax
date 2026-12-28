import Foundation

/// Plays Claude Code, as far as its hooks go: it has settings, writes conversations down, and runs
/// the commands from its settings when something happens.
struct FakeClaudeCode {
    /// Stands in for the folder of the user.
    let home: URL
    var settings: URL { home.appending(path: ".claude/settings.json") }
    var environment: [String: String] {
        [
            "HOME": home.path(percentEncoded: false),
            "CLAUDE_CONFIG_DIR": home.appending(path: ".claude").path(percentEncoded: false),
            "CLAUDE_CODE_ENTRYPOINT": "cli",
            "PATH": home.appending(path: "bin").path(percentEncoded: false) + ":/usr/bin:/bin",
        ]
    }

    init(home: URL, settings: String) throws {
        self.home = home
        let files = FileManager.default
        for folder in [".claude/projects/x", "bin"] {
            try files.createDirectory(at: home.appending(path: folder), withIntermediateDirectories: true)
        }
        try settings.write(to: self.settings, atomically: true, encoding: .utf8)
        // Wax gives its tools to Claude Code with the command of Claude Code itself.
        let command = home.appending(path: "bin/claude")
        try "#!/bin/sh\necho \"$@\" >> \"$HOME/asked.txt\"\n".write(to: command, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: command.path(percentEncoded: false))
    }

    /// What Wax asked the command of Claude Code to do.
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
        let claude: FakeClaudeCode
        let id: String
        let folder: URL
        private var file: URL { claude.home.appending(path: ".claude/projects/x/\(id).jsonl") }

        /// Writes down what the user or the agent said.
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

        /// Something happens in the conversation. Returns what the agent is told because of it.
        func reach(_ moment: String, prompt: String = "") async throws -> String {
            let about = try JSONSerialization.data(withJSONObject: [
                "hook_event_name": moment, "session_id": id, "transcript_path": file.path(percentEncoded: false),
                "cwd": folder.path(percentEncoded: false), "prompt": prompt,
            ])
            var told = ""
            for hook in try claude.hooks(for: moment) {
                let environment = claude.environment.merging(["CLAUDE_PROJECT_DIR": folder.path(percentEncoded: false)]) { $1 }
                let output = try await Command.run(
                    URL(filePath: "/bin/sh"), ["-c", hook], input: String(decoding: about, as: UTF8.self), environment: environment)
                guard !output.isEmpty else { continue }
                let reply = try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any]
                told += (reply?["hookSpecificOutput"] as? [String: Any])?["additionalContext"] as? String ?? ""
            }
            return told
        }
    }
}
