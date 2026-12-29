import Foundation

/// Some people who share memories. This finds and changes only what the team has, while ``WaxStore`` finds that along
/// with what is the user's own.
///
/// What the members save is from a ``Speaker/member`` to each other, and ``Memory/by`` says which one. To correct or
/// forget one of these memories, use the ``WaxStore``. That is then so for everybody in the team. What is saved here as
/// a rule is only a suggestion to the others. An id is good on this device only, for as long as the user is in the team.
public struct Team: Identifiable, Hashable, Sendable {
    public let number: UInt64
    public let name: String
    /// What the others call the user.
    public let me: String
    private let store: WaxStore

    public var id: UInt64 { number }

    init(_ team: Teams.One, in store: WaxStore) {
        (number, name, me) = (team.number, team.name, team.me)
        self.store = store
    }

    public static func == (one: Team, other: Team) -> Bool {
        (one.number, one.name, one.me) == (other.number, other.name, other.me) && one.store === other.store
    }
    public func hash(into hasher: inout Hasher) {
        hasher.combine(number)
    }

    private func call<T: Decodable & Sendable>(_ request: some Encodable & Sendable) async throws -> T {
        try await store.call(OfTeam(team: number, request: request))
    }

    /// Saves a text that everybody in the team can find.
    @discardableResult
    public func remember(
        _ text: String, from who: Speaker = .user, in space: String = "", thread: String = "",
        isRule: Bool = false
    ) async throws -> Memory.ID {
        try await remember([NewMemory(text, from: who, in: space, thread: thread, isRule: isRule)])[0]
    }

    @discardableResult
    public func remember(_ memories: [NewMemory]) async throws -> [Memory.ID] {
        let reply: Saved = try await call(Remember(memories: memories))
        return reply.ids
    }

    /// Finds the memories of the team that fit a question.
    public func recall(_ question: Question) async throws -> Answer {
        try await call(question)
    }

    /// Packs what the team has for a question into about so many tokens, for a language model to read.
    public func brief(_ question: Question, tokens: Int = 2000) async throws -> Brief {
        try await call(ForBrief(question: question, tokens: max(0, tokens), rules: nil, ahead: nil))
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

    /// Where the memories are shared, and the devices of all members.
    public func sharing() async throws -> Sharing? {
        let reply: Shared = try await call(Plain(do: "sharing"))
        return reply.sharing
    }

    /// Shares what is new now. Nil if that takes longer than `patience`. Then the next time goes on from there.
    @discardableResult
    public func sync(patience: Duration = .seconds(60)) async throws -> Synced? {
        let reply: Done = try await call(Sync(patience: patience.milliseconds))
        return reply.synced
    }

    /// Takes a device off the list. It keeps what it has, and could still join again: to keep somebody out, use
    /// ``renew(through:)``.
    public func remove(_ device: Device) async throws {
        let _: Nothing = try await call(RemoveDevice(id: device.id))
    }

    /// What someone needs to join. Whoever has it can read all that is in the team.
    public func invitation() async throws -> String {
        let reply: Invited = try await call(Plain(do: "invitation"))
        return reply.invitation
    }

    /// Has the team go on without some of its members: in another folder, or on a server, which can be the same one.
    /// Everybody who is to stay needs the new invitation that this returns. The others keep what they have, but get
    /// nothing new.
    public func renew(through place: URL) async throws -> String {
        let reply: Invited = try await call(RenewTeam(place: place))
        return reply.invitation
    }

    /// Waits until everything that was saved can be found. False if that takes longer than `patience`.
    @discardableResult
    public func settle(patience: Duration = .seconds(60)) async throws -> Bool {
        let reply: Settled = try await call(Settle(patience: patience.milliseconds))
        return reply.settled
    }
}
