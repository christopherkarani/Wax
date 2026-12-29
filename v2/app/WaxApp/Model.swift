import AppKit
import Checks
import Observation
import Wax

/// The open store, and what the windows show of it.
@MainActor @Observable
final class Model {
    /// The store that the wax command uses, too, if nobody says otherwise.
    static let usualFolder = URL.applicationSupportDirectory.appending(path: "Wax/memory.wax", directoryHint: .isDirectory)
    /// Another folder can be chosen with `defaults write` or as an argument: `-store <folder>`.
    let folder = UserDefaults.standard.string(forKey: "store").map { URL(filePath: $0, directoryHint: .isDirectory) }
        ?? usualFolder

    private(set) var wax: WaxStore?
    private(set) var cannotOpen = false
    private(set) var stats: Stats?
    private(set) var spaces: [Space] = []
    private(set) var teams: [Team] = []
    private var statsOfTeams: [Stats] = []
    /// What the page of the memories shows.
    var shown = Place.everywhere
    /// Goes up whenever something in the store changed, by whichever program.
    private(set) var changes = 0
    /// What is being brought in, or what came of it.
    private(set) var news: String?
    private(set) var isImporting = false
    var problem: String?
    var sheet: Sheet? { didSet { problem = nil } }
    var toForget: Memory?
    /// What was corrected or forgotten here, so that lists can leave it out at once.
    private(set) var ended: Set<Memory.ID> = []

    enum Sheet: Identifiable {
        case correct(Memory), history(Memory), share(Memory, Team)

        var id: String {
            switch self {
            case .correct(let memory): "correct \(memory.id)"
            case .history(let memory): "history \(memory.id)"
            case .share(let memory, let team): "share \(memory.id) \(team.id)"
            }
        }
    }

    let checks = CheckRunner()

    /// What is asked on each page. It stays while the app runs, and can be given as an argument.
    var toRecall = argument("question")
    var toAsk = argument("asked")
    var toTry = argument("tried")

    private static func argument(_ name: String) -> String {
        UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)[name] as? String ?? ""
    }

    /// Opens the store and follows what happens to it.
    func run() async {
        do {
            wax = try await WaxStore.open(at: folder)
        } catch {
            cannotOpen = true
            problem = "The store in \(folder.path(percentEncoded: false)) cannot be opened: \(error.localizedDescription)"
            return
        }
        while !Task.isCancelled {
            await look()
            try? await Task.sleep(for: .milliseconds(stats?.unread == 0 ? 1000 : 300))
        }
    }

    /// The store, once it is open. Nil if that did not work, which the window already says.
    func opened() async throws -> WaxStore? {
        while wax == nil && !cannotOpen { try await Task.sleep(for: .milliseconds(20)) }
        return wax
    }

    private func look() async {
        guard let wax else { return }
        let now: Stats
        do {
            now = try await wax.stats()
        } catch let error as WaxError where error.kind == .changed {
            // Somebody deleted the store or put another one in its place, so show that one.
            self.wax = (try? await WaxStore.open(at: folder)) ?? wax
            (stats, teams, shown) = (nil, [], .everywhere)
            return
        } catch {
            return
        }
        let teams = (try? await wax.teams()) ?? teams
        var statsOfTeams: [Stats] = []
        for team in teams {
            if let its = try? await team.stats() { statsOfTeams.append(its) }
        }
        guard now != stats || teams != self.teams || statsOfTeams != self.statsOfTeams else { return }
        (stats, self.teams, self.statsOfTeams) = (now, teams, statsOfTeams)
        if case .team(let team) = shown, !teams.contains(team) { shown = .everywhere }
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
            // Not every change shows in the numbers.
            changes += 1
            return done
        } catch {
            problem = error.localizedDescription
            return nil
        }
    }

    /// Returns whether it was done.
    func correct(_ memory: Memory, to text: String) async -> Bool {
        guard await attempt({ try await $0.correct(memory.id, to: text) }) != nil else { return false }
        ended.insert(memory.id)
        return true
    }

    func setRule(_ isRule: Bool, for memory: Memory) async {
        guard let id = await attempt({ try await $0.setRule(isRule, for: memory.id) }) else { return }
        // Something that an agent said is now said by the user instead. What is in a team stays there.
        if id != memory.id, memory.team == nil { ended.insert(memory.id) }
    }

    /// Stops suggesting these as rules.
    func dismiss(_ suggestions: [Memory]) async {
        await attempt { wax in
            for memory in suggestions { try await wax.setRule(false, for: memory.id) }
        }
    }

    /// Joins a team. Says why not if that would take one that the user is in already to another place.
    func join(_ invitation: String, as me: String, folder: URL?, anyway: Bool) async -> (joined: Bool, moves: String?) {
        do {
            let team = try await wax?.joinTeam(invitation, as: me, folder: folder, anyway: anyway)
            await look()
            changes += 1
            let devices = (try? await team?.sharing())?.devices ?? []
            if let team, devices.contains(where: { !$0.isHere && $0.name == team.me }) {
                problem = """
                    You are in \(team.name) now. Somebody else in it is called \(team.me) too, unless that is another \
                    device of yours. Then Wax cannot tell what they say from what you say, so it is better to leave and \
                    to join again under another name.
                    """
            }
            return (true, nil)
        } catch let error as WaxError where error.kind == .moves {
            return (false, error.localizedDescription)
        } catch {
            problem = error.localizedDescription
            return (false, nil)
        }
    }

    /// Leaves a team. Says why not if the others do not have everything yet that the user did there, or if its store
    /// is damaged.
    func leave(_ team: Team, anyway: Bool) async -> String? {
        do {
            try await wax?.leave(team, anyway: anyway)
            await look()
        } catch {
            if !anyway { return error.localizedDescription }
            problem = error.localizedDescription
        }
        return nil
    }

    func forget(_ memory: Memory) async {
        guard let done = await attempt({ try await $0.forget(memory.id) }) else { return }
        ended.formUnion(done.ids)
        if !done.isComplete {
            problem = """
                It is erased from the store, but not every copy is gone yet: another program still has an old index file \
                open that was made with it, or the memories of a team cannot be used now. Wax erases the rest as soon \
                as it can.
                """
        }
    }

    func importConversations(of kind: Setup.Kind) {
        let place = kind == .codex ? ".codex" : ".claude/projects"
        let folder = URL.homeDirectory.appending(path: place, directoryHint: .isDirectory)
        guard FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)) else {
            problem = "There are no conversations with \(kind.name) in ~/\(place) on this Mac."
            return
        }
        guard !isImporting else { return }
        isImporting = true
        news = "Looking through your conversations with \(kind.name)"
        Task {
            let done = await attempt {
                switch kind {
                case .claudeCode: try await $0.importClaudeCode(from: folder)
                case .codex: try await $0.importCodex(from: folder)
                }
            }
            isImporting = false
            news = done.map { "Added \($0.new.formatted()) messages from \($0.conversations.formatted()) conversations." }
        }
    }

    func importWax1() {
        guard !isImporting else { return }
        isImporting = true
        news = "Reading what Wax 1 remembers"
        Task {
            let done = await attempt { try await $0.importWax1() }
            isImporting = false
            news = nil
            guard let done else { return }
            if done.stores > 0 {
                let left = done.forgotten + done.over
                news = "Added \(done.new.formatted()) of the \(done.memories.formatted()) memories in Wax 1."
                    + (left > 0 ? " \(left.formatted()) that were forgotten or replaced stayed there." : "")
                    + (done.withdrawn > 0 ? " Forgot \(done.withdrawn.formatted()) that Wax 1 has forgotten since." : "")
            }
            let lost = done.unreadable + done.tooLong
            if let failed = done.failed.first {
                problem = "\(failed.store): \(failed.why)"
            } else if done.stores == 0 {
                problem = "There is no store of Wax 1 in ~/.wax on this Mac."
            } else if lost > 0 {
                problem = "\(lost.formatted()) memories in Wax 1 are damaged or too long, so they stayed there."
            }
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
        case .member: "Somebody in a team"
        case .note: "Notes"
        }
    }
}

extension Memory {
    /// Who said it, as the user would say.
    var speaker: String {
        guard let by else { return who.name }
        return who == .member ? by : "\(who.name) of \(by)"
    }
}

/// Where to look, or to save something.
enum Place: Hashable {
    case everywhere
    case space(String)
    case team(Team)
}

extension Space {
    var title: String { Self.title(of: name) }

    static func title(of name: String) -> String {
        switch name {
        case "": "For every project"
        // What was said to an agent in the user's own folder.
        case "~": "No project"
        default: name
        }
    }
}

func milliseconds(_ ms: Double) -> String {
    ms.formatted(.number.precision(.fractionLength(ms < 10 ? 1 : 0))) + " ms"
}
