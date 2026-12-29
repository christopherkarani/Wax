import CWax
import Foundation

/// A store of memories, in a folder on this device.
///
/// ```swift
/// let wax = try await WaxStore.open(at: folder)
/// try await wax.remember("The rent is due on the first.")
/// let answer = try await wax.recall("when do I have to pay for the flat?")
/// print(answer.hits.first?.text ?? "nothing")
/// ```
///
/// A store may be used from anywhere, by any number of tasks at once, and by several programs at
/// the same time. It closes when nothing refers to it any more.
public final class WaxStore: Sendable {
    /// The version of Wax itself.
    public static let version = String(cString: wax_version())

    public let folder: URL
    private let handle: Handle

    private struct Handle: @unchecked Sendable {
        let store: OpaquePointer
    }

    private init(folder: URL, handle: Handle) {
        self.folder = folder
        self.handle = handle
    }

    deinit {
        // Closing waits for the texts that are being read at this moment.
        let handle = handle
        Self.queue.async { wax_close(handle.store) }
    }

    /// Opens the store in a folder, or makes one if there is none.
    public static func open(at folder: URL) async throws -> WaxStore {
        try await away {
            var store: OpaquePointer?
            var path = folder.path(percentEncoded: false)
            let reply = path.withUTF8 { wax_open($0.baseAddress, $0.count, &store) }
            let _: Nothing = try result(of: reply)
            guard let store else { throw WaxError(kind: .internal, message: "the store did not open") }
            return WaxStore(folder: folder, handle: Handle(store: store))
        }
    }

    // MARK: Saving

    /// Saves a text. It is on disk when this returns.
    @discardableResult
    public func remember(
        _ text: String, from who: Speaker = .user, in space: String = "", thread: String = "",
        isRule: Bool = false
    ) async throws -> Memory.ID {
        try await remember([NewMemory(text, from: who, in: space, thread: thread, isRule: isRule)])[0]
    }

    /// Saves many texts at once, all or none. Much quicker than one by one.
    @discardableResult
    public func remember(_ memories: [NewMemory]) async throws -> [Memory.ID] {
        let reply: Saved = try await call(Remember(memories: memories))
        return reply.ids
    }

    /// Replaces the text of a memory. The old text stays in its history, but is no longer found.
    @discardableResult
    public func correct(_ id: Memory.ID, to text: String, from who: Speaker = .user) async throws -> Memory.ID {
        let reply: Corrected = try await call(Correct(id: id, text: text, who: who))
        return reply.id
    }

    /// Erases memories and every version of them, for good.
    @discardableResult
    public func forget(_ ids: Memory.ID...) async throws -> Forgotten {
        try await forget(ids)
    }

    /// Erases memories and every version of them, for good.
    @discardableResult
    public func forget(_ ids: [Memory.ID]) async throws -> Forgotten {
        try await call(Forget(ids: ids))
    }

    // MARK: Finding

    /// Finds the memories that fit a question.
    public func recall(_ question: String, limit: Int = 10) async throws -> Answer {
        try await recall(Question(question, limit: limit))
    }

    /// Finds the memories that fit a question.
    public func recall(_ question: Question) async throws -> Answer {
        try await call(question)
    }

    /// Packs what fits a question into about so many tokens, for a language model to read.
    public func brief(_ question: String, tokens: Int = 2000) async throws -> Brief {
        try await brief(Question(question), tokens: tokens)
    }

    /// Packs what fits a question into about so many tokens, for a language model to read. If
    /// nothing fits well, what fits best is in there anyway. The question's `limit` and `explain` do
    /// not count here. Without a question, it says how the latest conversations ended.
    ///
    /// It begins with what the user asked for from now on, in all spaces where the question looks,
    /// or only in some of them, such as the project that someone is working on. Dates are those of
    /// this device, or of a clock so many minutes ahead of UTC.
    public func brief(
        _ question: Question, tokens: Int = 2000, rulesIn spaces: [String]? = nil,
        minutesAheadOfUTC ahead: Int? = nil
    ) async throws -> Brief {
        try await call(ForBrief(question: question, tokens: max(0, tokens), rules: spaces, ahead: ahead))
    }

    // MARK: Looking around

    public func memory(_ id: Memory.ID) async throws -> Memory? {
        let reply: Found = try await call(One(do: "get", id: id))
        return reply.memory
    }

    /// Every version of a memory, the oldest first.
    public func history(of id: Memory.ID) async throws -> [Memory] {
        let reply: Memories = try await call(One(do: "history", id: id))
        return reply.memories
    }

    /// The memories, the newest first. For the next page, pass the last one as `before`.
    public func memories(
        in space: String? = nil, before: Memory? = nil, includingEnded: Bool = false, limit: Int = 50
    ) async throws -> [Memory] {
        let list = List(space: space, before: before?.sequence, ended: includingEnded, limit: max(0, limit))
        let reply: Memories = try await call(list)
        return reply.memories
    }

    public func spaces() async throws -> [Space] {
        let reply: Spaces = try await call(Plain(do: "spaces"))
        return reply.spaces
    }

    public func stats() async throws -> Stats {
        try await call(Plain(do: "stats"))
    }

    // MARK: Rules

    /// What the user asked for from now on, such as "always run the tests first", the newest first.
    /// Wax finds it in the user's own words by itself, but only if they are English. A brief begins
    /// with those that may matter.
    ///
    /// Look only in these spaces, or in all of them if there are none.
    public func rules(in spaces: String...) async throws -> [Rule] {
        let reply: Rules = try await call(ForRules(spaces: spaces))
        return reply.rules
    }

    /// What agents and others say that the user wants from now on, the newest first. None of it is a
    /// rule until the user agrees, which `setRule` is for.
    public func suggestions(in spaces: String...) async throws -> [Memory] {
        let reply: Memories = try await call(ForSuggestions(spaces: spaces))
        return reply.memories
    }

    /// The user says that something is a rule, all of it, or that nothing in it is one. If it was a
    /// suggestion of somebody else, a rule takes its place, which the user says. Returns the id of
    /// that, or the same one if there is no new one.
    @discardableResult
    public func setRule(_ isRule: Bool, for id: Memory.ID) async throws -> Memory.ID {
        let reply: Marked = try await call(SetRule(id: id, rule: isRule))
        return reply.id
    }

    // MARK: Notes about conversations

    /// What to ask a language model next, if anything needs a note: something long that was said in one conversation,
    /// of which nobody has said anything for half an hour, or that is already much longer. A question about months of
    /// work finds far more with such notes than without.
    ///
    /// What the user said goes to that model, so do this only if the user wants it. The same is not asked again for
    /// ten minutes, and not for a week if nothing came of it twice.
    public func nextNote() async throws -> WantedNote? {
        let reply: Next = try await call(Plain(do: "next_note"))
        return reply.note
    }

    /// How many are wanted now.
    public func notesWanted() async throws -> Int {
        let reply: Wanted = try await call(Plain(do: "notes_wanted"))
        return reply.wanted
    }

    /// Saves what the model answered, and returns the id of the note. Nil if there was nothing to note, or if something
    /// that it was about was forgotten or corrected in the meantime. A note is erased as soon as anything goes that the
    /// model was shown for it.
    ///
    /// Without an answer, the same can be asked again at once. This is for when the model was not there.
    @discardableResult
    public func saveNote(_ answer: String?, for wanted: WantedNote) async throws -> Memory.ID? {
        let reply: Noted = try await call(SaveNote(ticket: wanted.ticket, answer: answer))
        return reply.id
    }

    // MARK: Bringing in what is already there

    /// Saves what was said in every conversation with Claude Code in a folder, which is usually
    /// `~/.claude/projects`. Each project becomes a space and each conversation a thread. Doing it
    /// again adds only what is new.
    @discardableResult
    public func importClaudeCode(from folder: URL) async throws -> Imported {
        try await call(Import(do: "import_claude_code", folder: folder.path(percentEncoded: false)))
    }

    /// The same for Codex, which usually keeps its conversations in `~/.codex`. Those that a program
    /// had with it are left out, and of all that it says for one question, this takes the last.
    @discardableResult
    public func importCodex(from folder: URL) async throws -> Imported {
        try await call(Import(do: "import_codex", folder: folder.path(percentEncoded: false)))
    }

    /// Saves what Wax 1 remembers: in these files, or else in `~/.wax/memory.wax`. What was
    /// forgotten or replaced there is left out. Its projects become spaces and its sessions threads.
    /// If several people share a store, each gets spaces of their own, as in `user:alice` and
    /// `user:alice/garden`.
    ///
    /// Those files are not changed, and Wax 1 can be using them. Doing it again adds only what is
    /// new, and forgets what was brought in earlier but was forgotten or replaced there since.
    @discardableResult
    public func importWax1(from stores: [URL]? = nil) async throws -> Moved {
        try await call(ImportWax1(stores: stores?.map { $0.path(percentEncoded: false) }))
    }

    // MARK: Sharing with other devices

    /// Shares the store with the user's other devices. What goes there is encrypted. `name` is what the user calls
    /// this device.
    ///
    /// The place is a folder that is empty or not there yet, and that a service such as iCloud Drive brings to the
    /// other devices. Or it is the address of a Wax server, such as `https://wax.example.com`. If that wants a
    /// key, it goes in front: `https://key@wax.example.com`.
    ///
    /// Every other device needs the same place and the `code` of what this returns to join. From then on, what
    /// is new is shared by itself for as long as the store is open.
    @discardableResult
    public func share(through place: URL, as name: String) async throws -> Sharing {
        try await call(Share(do: "share", place: place, code: nil, name: name))
    }

    /// Makes this store and one that another device shares the same. Both keep all they have.
    @discardableResult
    public func join(_ place: URL, code: String, as name: String) async throws -> Sharing {
        try await call(Share(do: "join_sharing", place: place, code: code, name: name))
    }

    /// How the store is shared, or nil if it is not.
    public func sharing() async throws -> Sharing? {
        let reply: Shared = try await call(Plain(do: "sharing"))
        return reply.sharing
    }

    /// Shares what is new now. Nil if that takes longer than `patience`. Then the next time goes on from
    /// there.
    @discardableResult
    public func sync(patience: Duration = .seconds(60)) async throws -> Synced? {
        let reply: Done = try await call(Sync(patience: patience.milliseconds))
        return reply.synced
    }

    /// Stops sharing on this device. The memories stay here, in the folder and on the other devices. A server
    /// deletes what it has if there is no other device. Returns false if it is out of reach now, and hears of this
    /// later while the store is open.
    @discardableResult
    public func stopSharing() async throws -> Bool {
        let reply: Told = try await call(Plain(do: "stop_sharing"))
        return reply.told
    }

    /// Takes a device off the list, such as one that is lost. It keeps its memories and the code.
    public func remove(_ device: Device) async throws {
        let _: Nothing = try await call(RemoveDevice(id: device.id))
    }

    // MARK: Teams

    /// The teams that the user is in.
    public func teams() async throws -> [Team] {
        let reply: Teams = try await call(Plain(do: "teams"))
        return reply.teams.map { Team($0, in: self) }
    }

    /// Begins a team, whose members share memories. `me` is what the others call the user, and `place` is a folder
    /// of the team's own or a Wax server, as for ``share(through:as:)``.
    ///
    /// Nothing of the user's is in it until ``share(_:with:in:)`` puts it there. Whoever is to join needs the
    /// ``Team/invitation()``.
    public func beginTeam(_ name: String, as me: String, through place: URL) async throws -> Team {
        let reply: InATeam = try await call(BeginTeam(name: name, me: me, place: place))
        return Team(reply.team, in: self)
    }

    /// Only a team that shares through a folder needs one here: where that folder is on this device.
    ///
    /// If the user is in this team already and the invitation takes it to another place, this fails with an error of
    /// the kind ``WaxError/Kind/moves``, unless the user wants that `anyway`: somebody who was kept out of the team can
    /// make such an invitation too.
    public func joinTeam(
        _ invitation: String, as me: String, folder: URL? = nil, anyway: Bool = false
    ) async throws -> Team {
        let folder = folder?.path(percentEncoded: false)
        let reply: InATeam = try await call(JoinTeam(invitation: invitation, me: me, folder: folder, anyway: anyway))
        return Team(reply.team, in: self)
    }

    /// Erases what the team has on this device. The others keep it. If something that the user did in it has not reached
    /// them, this fails with an error of the kind ``WaxError/Kind/unsent``, and the user stays in it, unless it is to
    /// be left `anyway`. Returns false if its server is out of reach now, and still has this device on its list.
    @discardableResult
    public func leave(_ team: Team, anyway: Bool = false) async throws -> Bool {
        let reply: Told = try await call(LeaveTeam(team: team.number, anyway: anyway))
        return reply.told
    }

    /// Gives a team a copy of some of the user's own memories. They have the name of their space there too, or
    /// another one if you give it. Once the user forgets one of them, it goes away for the whole team. Returns the
    /// ids that they have there.
    @discardableResult
    public func share(_ ids: [Memory.ID], with team: Team, in space: String? = nil) async throws -> [Memory.ID] {
        let reply: Saved = try await call(ShareWith(team: team.number, ids: ids, space: space))
        return reply.ids
    }

    /// Whether there seems to be a password or a key in a text, which others should not see.
    public func hasSecrets(_ text: String) async throws -> Bool {
        let reply: Secrets = try await call(HasSecrets(text: text))
        return reply.secrets
    }

    /// The copies that teams have of one of the user's own memories.
    public func copies(of id: Memory.ID) async throws -> [Memory] {
        let reply: Memories = try await call(One(do: "shared_with", id: id))
        return reply.memories
    }

    // MARK: Upkeep

    /// Waits until everything that was saved can be found. False if that takes longer than
    /// `patience`.
    @discardableResult
    public func settle(patience: Duration = .seconds(60)) async throws -> Bool {
        let reply: Settled = try await call(Settle(patience: patience.milliseconds))
        return reply.settled
    }

    /// Reads every file of the store and compares it with its checksum. The number of index files
    /// that were damaged: they are made again from the log, and nothing is lost.
    @discardableResult
    public func check() async throws -> Int {
        let reply: Checked = try await call(Plain(do: "check"))
        return reply.damaged
    }

    /// Stops all work and closes every file of the store, and then calls `done`. Until ``resume()``,
    /// whatever is asked of the store fails with an error of the kind ``WaxError/Kind/paused``.
    ///
    /// iOS ends an app that goes to sleep while it has locked a file in a folder that it shares, such as
    /// that of an app group. So pause a store there when the app goes to the background:
    ///
    /// ```swift
    /// .onChange(of: scenePhase) {
    ///     switch scenePhase {
    ///     case .background:
    ///         let id = UIApplication.shared.beginBackgroundTask()
    ///         wax.pause { Task { @MainActor in UIApplication.shared.endBackgroundTask(id) } }
    ///     case .active: wax.resume()
    ///     default: break
    ///     }
    /// }
    /// ```
    ///
    /// Neither of the two waits for anything, so the last one that was called counts. `done` is also
    /// called if ``resume()`` comes before everything is closed.
    public func pause(then done: @escaping @Sendable () -> Void = {}) {
        let _: Nothing? = try? now(Pause())
        Self.queue.async {
            let _: Nothing? = try? self.now(Plain(do: "wait_for_pause"))
            done()
        }
    }

    /// Goes on after ``pause(then:)``.
    public func resume() {
        let _: Nothing? = try? now(Plain(do: "resume"))
    }

    // MARK: Underneath

    /// Calls can wait for the disk, so they must not run on the threads that Swift's tasks share.
    private static let queue = DispatchQueue(label: "wax", qos: .userInitiated, attributes: .concurrent)

    /// What was begun is finished, also when the task is cancelled meanwhile.
    private static func away<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { done in
            queue.async { done.resume(with: Result(catching: work)) }
        }
    }

    func call<T: Decodable & Sendable>(_ request: some Encodable & Sendable) async throws -> T {
        try await Self.away { try self.now(request) }
    }

    /// For what does not wait.
    private func now<T: Decodable>(_ request: some Encodable) throws -> T {
        let request = try JSONEncoder().encode(request)
        let reply = request.withUnsafeBytes { bytes in
            wax_call(handle.store, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
        }
        return try Self.result(of: reply)
    }

    private static func result<T: Decodable>(of reply: UnsafeMutablePointer<CChar>?) throws -> T {
        guard let reply else { throw WaxError(kind: .internal, message: "there is no reply") }
        defer { wax_free(reply) }
        let bytes = Data(bytesNoCopy: reply, count: strlen(reply), deallocator: .none)
        return try JSONDecoder().decode(Reply<T>.self, from: bytes).result.get()
    }
}
