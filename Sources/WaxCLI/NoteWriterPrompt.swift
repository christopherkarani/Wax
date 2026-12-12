import Foundation

/// One note an LLM wrote about a session.
struct WrittenNote: Codable, Equatable, Sendable {
    /// `lesson`, `decision` or `fact`.
    var type: String
    var text: String
    var files: [String]

    init(type: String, text: String, files: [String] = []) {
        self.type = type
        self.text = text
        self.files = files
    }
}

/// The prompt every backend gets, and a tolerant parser for what comes back.
enum NoteWriterPrompt {
    static let allowedTypes: Set<String> = ["lesson", "decision", "fact"]
    static let maxNotes = 5
    static let maxNoteCharacters = 400

    static let system = """
    You write long-term memory notes for a coding agent. You read the transcript \
    of one finished agent session and pull out what a FUTURE session in the same \
    project would need to know before starting work. Most sessions yield 0-3 notes.

    Write a note only for knowledge that stays true after this session ends:
    - lesson: a gotcha, root cause, or fix that took effort to find (a failing \
    command and what made it pass, an API that behaves unexpectedly, a flaky test \
    and its cause, an environment quirk).
    - decision: a choice the person made or approved, with its reason (a design, \
    a convention, a rule about how to work).
    - fact: a stable fact about the project that is not obvious from reading the \
    code (where something lives, how to build or test it, a limit, a dependency).

    Never write notes about: what was done this session (progress logs, "edited \
    X", "ran tests"), task status, plans, things anyone can see by reading the \
    code or git log, secrets, or guesses the transcript does not confirm.

    Each note must stand alone: name the specific files, commands, identifiers, \
    error messages and versions involved, so it can be found by search and acted \
    on without the transcript. One or two sentences, at most 400 characters.

    Reply with JSON only, no prose and no code fence:
    {"notes":[{"type":"lesson|decision|fact","text":"...","files":["repo/relative/path"]}]}
    Reply {"notes":[]} when nothing qualifies.
    """

    static func user(digest: NoteWriterDigest, maxCharacters: Int) -> String {
        "Session transcript follows. Write the notes JSON.\n\n" + digest.render(maxCharacters: maxCharacters)
    }

    /// Parses a backend reply. Accepts code fences and prose around the JSON,
    /// a bare array, and drops notes that are empty, untyped or too long.
    static func parse(_ reply: String) -> [WrittenNote]? {
        guard let json = extractJSON(reply), let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data)
        else { return nil }
        let rawNotes: [[String: Any]]
        if let dict = object as? [String: Any], let notes = dict["notes"] as? [[String: Any]] {
            rawNotes = notes
        } else if let array = object as? [[String: Any]] {
            rawNotes = array
        } else if let dict = object as? [String: Any], dict["notes"] != nil {
            rawNotes = []
        } else {
            return nil
        }
        var seen = Set<String>()
        var notes: [WrittenNote] = []
        for raw in rawNotes {
            let type = (raw["type"] as? String ?? "").lowercased().trimmingCharacters(in: .whitespaces)
            let text = HostHookHandoffBuilder.oneLine(raw["text"] as? String ?? "")
            guard allowedTypes.contains(type), text.count >= 12 else { continue }
            guard seen.insert(text.lowercased()).inserted else { continue }
            let files = (raw["files"] as? [String] ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && !$0.contains("\n") }
            notes.append(WrittenNote(
                type: type,
                text: HostHookHandoffBuilder.truncate(text, to: maxNoteCharacters),
                files: Array(files.prefix(8))
            ))
            if notes.count == maxNotes { break }
        }
        return notes
    }

    static func extractJSON(_ reply: String) -> String? {
        let trimmed = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        let openers: [Character] = ["{", "["]
        guard let start = trimmed.firstIndex(where: { openers.contains($0) }) else { return nil }
        let closer: Character = trimmed[start] == "{" ? "}" : "]"
        guard let end = trimmed.lastIndex(of: closer), end > start else { return nil }
        return String(trimmed[start...end])
    }
}
