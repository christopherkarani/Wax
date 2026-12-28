import AppKit
import Checks
import Observation
import Wax

/// The open store, and what the windows show of it.
@MainActor @Observable
final class Model {
    /// Another folder can be chosen with `defaults write` or as an argument: `-store <folder>`.
    let folder = UserDefaults.standard.string(forKey: "store").map { URL(filePath: $0, directoryHint: .isDirectory) }
        ?? URL.applicationSupportDirectory.appending(path: "Wax/memory.wax", directoryHint: .isDirectory)

    private(set) var wax: WaxStore?
    private(set) var stats: Stats?
    private(set) var spaces: [Space] = []
    /// Goes up whenever something in the store changed, by whichever program.
    private(set) var changes = 0
    /// What is being brought in, or what came of it.
    private(set) var news: String?
    private(set) var isImporting = false
    var problem: String?
    let checks = CheckRunner()

    /// Opens the store and follows what happens to it.
    func run() async {
        do {
            wax = try await WaxStore.open(at: folder)
        } catch {
            problem = "The store in \(folder.path(percentEncoded: false)) cannot be opened: \(error.localizedDescription)"
            return
        }
        while !Task.isCancelled {
            await look()
            try? await Task.sleep(for: .milliseconds(stats?.unread == 0 ? 1000 : 300))
        }
    }

    private func look() async {
        guard let wax, let now = try? await wax.stats(), now != stats else { return }
        stats = now
        spaces = (try? await wax.spaces()) ?? spaces
        changes += 1
    }

    /// Does something with the store, and shows what went wrong if it did.
    @discardableResult
    func attempt<T: Sendable>(_ work: (WaxStore) async throws -> T) async -> T? {
        guard let wax else { return nil }
        do {
            let done = try await work(wax)
            await look()
            return done
        } catch {
            problem = error.localizedDescription
            return nil
        }
    }

    func importClaudeCode() {
        let folder = URL.homeDirectory.appending(path: ".claude/projects", directoryHint: .isDirectory)
        guard FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)) else {
            problem = "There are no conversations in ~/.claude/projects on this Mac."
            return
        }
        guard !isImporting else { return }
        isImporting = true
        news = "Looking through your conversations"
        Task {
            let done = await attempt { try await $0.importClaudeCode(from: folder) }
            isImporting = false
            news = done.map { "Added \($0.new.formatted()) messages. \($0.conversations.formatted()) conversations were looked at." }
        }
    }

    func addExamples() {
        Task {
            await attempt { try await $0.remember(Examples.all) }
        }
    }

    func showInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([folder])
    }
}

extension Speaker {
    var name: String {
        switch self {
        case .user: "You"
        case .agent: "Agent"
        case .tool: "Tool"
        case .document: "Document"
        }
    }
}

extension Space {
    var title: String { name.isEmpty ? "No space" : name }
}

func milliseconds(_ ms: Double) -> String {
    ms.formatted(.number.precision(.fractionLength(ms < 10 ? 1 : 0))) + " ms"
}
