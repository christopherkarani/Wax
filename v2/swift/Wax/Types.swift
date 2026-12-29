import Foundation

/// Who said or wrote something.
public enum Speaker: String, Codable, Sendable, CaseIterable {
    case user, agent, tool, document
    /// Somebody else in a team of the user. Nothing can be saved as said by one.
    case member
    /// Notes that a language model wrote about a conversation. Only ``WaxStore/saveNote(_:for:)`` saves one.
    case note
}

/// Something to save.
public struct NewMemory: Encodable, Sendable {
    public var text: String
    public var who: Speaker
    /// What it belongs to, such as a project. Empty is a space like any other.
    public var space: String
    /// The conversation or document it is from.
    public var thread: String
    /// When it was said. Now, if nil.
    public var at: Date?
    /// Your own name for it. Saving again with the same key does nothing, even once it is
    /// forgotten.
    public var key: String?
    /// Anything else to keep with it.
    public var meta: JSON?
    /// When it is over. From then on it is not found any more, and soon after it is erased. Never,
    /// if nil.
    public var until: Date?
    /// The user says that all of it is a rule, which agents should keep to from now on. Of anybody
    /// else, it is a suggestion, which becomes a rule once the user agrees.
    public var isRule: Bool

    public init(
        _ text: String, from who: Speaker = .user, in space: String = "", thread: String = "",
        at: Date? = nil, key: String? = nil, meta: JSON? = nil, until: Date? = nil, isRule: Bool = false
    ) {
        self.text = text
        self.who = who
        self.space = space
        self.thread = thread
        self.at = at
        self.key = key
        self.meta = meta
        self.until = until
        self.isRule = isRule
    }

    enum CodingKeys: String, CodingKey {
        case text, who, space, thread, at, key, meta, until, isRule = "rule"
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(text, forKey: .text)
        try c.encode(who, forKey: .who)
        try c.encode(space, forKey: .space)
        try c.encode(thread, forKey: .thread)
        try c.encodeIfPresent(at?.wax, forKey: .at)
        try c.encodeIfPresent(key, forKey: .key)
        try c.encodeIfPresent(meta, forKey: .meta)
        try c.encodeIfPresent(until?.wax, forKey: .until)
        try c.encode(isRule, forKey: .isRule)
    }
}

/// Something that was saved.
public struct Memory: Identifiable, Hashable, Sendable, Decodable {
    public let id: UUID
    /// Its place in the log.
    public let sequence: UInt64
    /// Nil once it is forgotten.
    public let text: String?
    public let who: Speaker
    public let space: String
    public let thread: String
    /// When it was said, and when it was saved.
    public let at: Date
    public let saved: Date
    public let key: String?
    public let meta: JSON?
    /// The memory that this one is a correction of.
    public let replaces: UUID?
    /// False once it is corrected or forgotten.
    public let isCurrent: Bool
    /// When it is over and forgotten by itself.
    public let until: Date?
    /// The name of the team that it belongs to. Nil if it is the user's own.
    public let team: String?
    /// Which member of the team saved it.
    public let by: String?

    enum CodingKeys: String, CodingKey {
        case id, text, who, space, thread, at, saved, key, meta, replaces, until, team, by
        case sequence = "seq"
        case isCurrent = "current"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        sequence = try c.decode(UInt64.self, forKey: .sequence)
        text = try c.decodeIfPresent(String.self, forKey: .text)
        who = try c.decode(Speaker.self, forKey: .who)
        space = try c.decode(String.self, forKey: .space)
        thread = try c.decode(String.self, forKey: .thread)
        at = try Date(wax: c.decode(Int64.self, forKey: .at))
        saved = try Date(wax: c.decode(Int64.self, forKey: .saved))
        key = try c.decodeIfPresent(String.self, forKey: .key)
        meta = try c.decodeIfPresent(JSON.self, forKey: .meta)
        replaces = try c.decodeIfPresent(UUID.self, forKey: .replaces)
        isCurrent = try c.decode(Bool.self, forKey: .isCurrent)
        until = try c.decodeIfPresent(Int64.self, forKey: .until).map(Date.init(wax:))
        team = try c.decodeIfPresent(String.self, forKey: .team)
        by = try c.decodeIfPresent(String.self, forKey: .by)
    }
}

/// A question, and where to look for what it is about.
public struct Question: Encodable, Sendable {
    public var question: String
    /// Look only in these spaces, or at what these said. Empty is all of them.
    public var spaces: [String] = []
    public var who: [Speaker] = []
    /// Look only in this conversation, or everywhere but in this one.
    public var thread: String?
    public var notThread: String?
    /// The earliest time, and the first time that is too late.
    public var since: Date?
    public var until: Date?
    /// The most memories to give back.
    public var limit: Int
    /// How long to wait for the model to read what was only just saved.
    public var patience: Duration = .seconds(2)
    /// Say why each memory was found.
    public var explain: Bool
    /// Not in what the user's teams have, which is found as well otherwise.
    public var onlyOwn = false
    /// For a brief: tell a little of everything instead of only what fits best, such as for how a
    /// project went or in what order things were done. If nil, the words of the question decide.
    public var wide: Bool?

    public init(_ question: String, limit: Int = 10, explain: Bool = false) {
        self.question = question
        self.limit = limit
        self.explain = explain
    }

    enum CodingKeys: String, CodingKey {
        case `do`, question, spaces, who, thread, since, until, limit, patience, explain, tokens, rules, ahead, wide
        case notThread = "not_thread"
        case onlyOwn = "only_own"
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode("recall", forKey: .do)
        try encodeSearch(in: &c)
        try c.encode(max(0, limit), forKey: .limit)
        try c.encode(explain, forKey: .explain)
    }

    /// What every way of asking has in common.
    func encodeSearch(in c: inout KeyedEncodingContainer<CodingKeys>) throws {
        try c.encode(question, forKey: .question)
        try c.encode(spaces, forKey: .spaces)
        try c.encode(who, forKey: .who)
        try c.encodeIfPresent(thread, forKey: .thread)
        try c.encodeIfPresent(notThread, forKey: .notThread)
        try c.encodeIfPresent(since?.wax, forKey: .since)
        try c.encodeIfPresent(until?.wax, forKey: .until)
        try c.encode(patience.milliseconds, forKey: .patience)
        try c.encode(onlyOwn, forKey: .onlyOwn)
    }
}

public struct Answer: Decodable, Sendable {
    /// The best first.
    public let hits: [Hit]
    /// False if something that was saved just before could not be looked at in time.
    public let isComplete: Bool
    /// How many passages were searched.
    public let passages: Int
    public let took: Took

    enum CodingKeys: String, CodingKey {
        case hits, passages, took
        case isComplete = "complete"
    }

    /// Where the time went, in milliseconds.
    public struct Took: Decodable, Hashable, Sendable {
        /// Waiting for new memories to be read.
        public let waiting: Double
        /// Reading the question.
        public let reading: Double
        public let searching: Double
        /// Getting the texts.
        public let fetching: Double

        public var total: Double { waiting + reading + searching + fetching }
    }
}

/// One memory that fits.
public struct Hit: Decodable, Identifiable, Sendable {
    public let memory: Memory
    /// 1 would be every word of the question found with exactly its meaning.
    public let score: Double
    /// It was said at a time that the question names, such as "last week", or soon after. So it may come before what
    /// has a higher score.
    public let timely: Bool
    /// The part of the text that fits best. All of it, unless it is long.
    public let passage: Range<String.Index>
    /// How each word piece of the question was matched. Empty unless the question asked to explain.
    public let why: [Match]

    public var id: UUID { memory.id }
    /// The part of the text that fits best.
    public var text: Substring { (memory.text ?? "")[passage] }

    public struct Match: Hashable, Sendable {
        /// Where the piece is in the question, in bytes of UTF-8.
        public let asked: Range<Int>
        /// Where the piece closest to it is in the text of the memory.
        public let found: Range<String.Index>
        /// How close the two are, up to 1.
        public let similarity: Double
        /// How much of the score hangs on this piece. All of them add up to 1.
        public let share: Double
    }

    private struct RawMatch: Decodable {
        let asked, found: [Int]
        let similarity, share: Double
    }
    enum CodingKeys: CodingKey {
        case entry, score, timely, passage, why
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        memory = try c.decode(Memory.self, forKey: .entry)
        score = try c.decode(Double.self, forKey: .score)
        timely = try c.decode(Bool.self, forKey: .timely)
        let text = memory.text ?? ""
        passage = text.range(try c.decode([Int].self, forKey: .passage))
        why = try (c.decodeIfPresent([RawMatch].self, forKey: .why) ?? []).map {
            let asked = $0.asked[0]..<max($0.asked[0], $0.asked[1])
            return Match(asked: asked, found: text.range($0.found), similarity: $0.similarity, share: $0.share)
        }
    }
}

/// Something that the user asked for from now on.
public struct Rule: Decodable, Identifiable, Sendable {
    public let memory: Memory
    /// The parts of its text that say so.
    public let parts: [Range<String.Index>]
    /// The user said that it is one. Otherwise, it only sounds like one.
    public let isMarked: Bool

    public var id: UUID { memory.id }

    enum CodingKeys: CodingKey {
        case entry, parts, marked
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        memory = try c.decode(Memory.self, forKey: .entry)
        let text = memory.text ?? ""
        parts = try c.decode([[Int]].self, forKey: .parts).map(text.range)
        isMarked = try c.decode(Bool.self, forKey: .marked)
    }
}

/// What a language model should read before it answers a question.
public struct Brief: Decodable, Sendable {
    /// What was said, the oldest first, under the date it was said on. Above it is what the user
    /// asked for from now on, if there is any that may matter. In front of each source is its
    /// number, such as `[m3]`, so that an answer can point to it.
    ///
    /// Nothing in a memory can pass for another source or for someone else. It can still say what is
    /// not true, or ask for something, so tell the model that these are notes.
    public let text: String
    /// About how many tokens the text is.
    public let tokens: Int
    /// In the order of their numbers, which start at 1.
    public let sources: [Source]
    /// False if something that was saved just before could not be looked at in time.
    public let isComplete: Bool
    /// How many passages were searched.
    public let passages: Int
    public let took: Answer.Took

    enum CodingKeys: String, CodingKey {
        case text, tokens, sources, passages, took
        case isComplete = "complete"
    }

    public struct Source: Decodable, Sendable {
        public let memory: Memory
        /// 1 would be every word of the question found with exactly its meaning.
        public let score: Double
        /// The parts of its text that are in the brief. All of it, unless it is long.
        public let parts: [Range<String.Index>]
        /// Whether it is there because the user asked for it from now on. The rest of the same memory
        /// may be another source.
        public let isRule: Bool

        enum CodingKeys: String, CodingKey {
            case entry, score, parts
            case isRule = "rule"
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            memory = try c.decode(Memory.self, forKey: .entry)
            score = try c.decode(Double.self, forKey: .score)
            isRule = try c.decode(Bool.self, forKey: .isRule)
            let text = memory.text ?? ""
            parts = try c.decode([[Int]].self, forKey: .parts).map(text.range)
        }
    }
}

public struct Forgotten: Decodable, Sendable {
    /// Everything that was erased, older versions included.
    public let ids: [UUID]
    /// False if another program is still using files with codes of these texts in them. The texts
    /// themselves are gone, and the files go as soon as nothing uses them.
    public let isComplete: Bool
    /// How many notes were erased too, because they were made from these memories.
    public let notes: Int

    enum CodingKeys: String, CodingKey {
        case ids, notes
        case isComplete = "complete"
    }
}

/// What to ask a language model, so that Wax can remember in few words what took many.
public struct WantedNote: Decodable, Hashable, Sendable {
    /// Goes with the answer.
    public let ticket: UUID
    /// The whole request. It needs no other instructions, and the model needs no tools for it.
    public let prompt: String
    /// Where it was said, and how many messages it is about.
    public let space: String
    public let messages: Int
}

public struct Imported: Decodable, Hashable, Sendable {
    public let conversations: Int
    /// Messages with something in them that a person or the agent said.
    public let messages: Int
    /// How many of them were not in the store yet.
    public let new: Int
    /// How many were left out because they are longer than a memory can be.
    public let tooLong: Int
    /// Files with conversations that are written in a way that Wax does not know.
    public let unread: Int

    enum CodingKeys: String, CodingKey {
        case conversations, messages, new, unread
        case tooLong = "too_long"
    }
}

/// What was brought in from stores of Wax 1.
public struct Moved: Decodable, Hashable, Sendable {
    /// How many of the stores could be read.
    public let stores: Int
    /// Those that could not, and why.
    public let failed: [Failed]
    /// What the others remembered.
    public let memories: Int
    /// How many of these were not in the store yet.
    public let new: Int
    /// How many were brought in earlier and are now forgotten here too, because they were forgotten
    /// or corrected there since.
    public let withdrawn: Int
    /// How many were left out because they were deleted or forgotten there,
    public let forgotten: Int
    /// or corrected since, or not true any more, or only meant to be kept until some day,
    public let over: Int
    /// or because they are damaged or not a text,
    public let unreadable: Int
    /// or longer than a memory can be,
    public let tooLong: Int
    /// or nothing but a password or something private, which was saved by itself.
    public let `private`: Int

    public struct Failed: Decodable, Hashable, Sendable {
        public let store: String
        public let why: String
    }

    enum CodingKeys: String, CodingKey {
        case stores, failed, memories, new, withdrawn, forgotten, over, unreadable, `private`
        case tooLong = "too_long"
    }
}

public struct Space: Decodable, Hashable, Sendable {
    public let name: String
    /// How many memories in it can be found.
    public let current: Int
}

public struct Stats: Decodable, Hashable, Sendable {
    /// Memories that can be found, and all that were ever saved.
    public let current: Int
    public let ever: Int
    public let spaces: Int
    /// Memories the model has not read yet. They are not found until it has.
    public let unread: Int
    public let segments: Int
    public let logBytes: Int
    public let indexBytes: Int
    /// What went wrong the last time the store did something in the background, if it did.
    public let trouble: String?

    enum CodingKeys: String, CodingKey {
        case current, ever, spaces, unread, segments, trouble
        case logBytes = "log_bytes"
        case indexBytes = "index_bytes"
    }
}

/// How a store is shared with other devices.
public struct Sharing: Decodable, Hashable, Sendable {
    /// The folder that a service such as iCloud Drive brings to all of them, or the address of a Wax server.
    public let place: URL
    /// What another device needs to join. Whoever has it can read the memories.
    public let code: String
    /// What the user calls this device.
    public let name: String
    /// The devices as far as is known here, this one first. Empty if a folder is out of reach.
    public let devices: [Device]
    /// What went wrong the last time, if something did.
    public let trouble: String?

    enum CodingKeys: CodingKey {
        case folder, server, code, name, devices, trouble
    }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        place = try c.decodeIfPresent(URL.self, forKey: .server)
            ?? URL(filePath: c.decode(String.self, forKey: .folder), directoryHint: .isDirectory)
        code = try c.decode(String.self, forKey: .code)
        name = try c.decode(String.self, forKey: .name)
        devices = try c.decodeIfPresent([Device].self, forKey: .devices) ?? []
        trouble = try c.decodeIfPresent(String.self, forKey: .trouble)
    }
}

/// A device with a copy of the store.
public struct Device: Decodable, Hashable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let isHere: Bool
    /// When it last had news to tell.
    public let at: Date
    /// How many memories are here that it does not have yet.
    public let behind: Int
    /// How often it was asked to forget something that it may still have.
    public let toForget: Int
    /// What it says of itself cannot be read now. Then its name is made up, and it may still have all that it was
    /// asked to forget.
    public let isUnreadable: Bool

    enum CodingKeys: String, CodingKey {
        case id, name, at, behind
        case isHere = "here"
        case toForget = "to_forget"
        case isUnreadable = "unreadable"
    }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        isHere = try c.decode(Bool.self, forKey: .isHere)
        at = try Date(timeIntervalSince1970: Double(c.decode(Int64.self, forKey: .at)) / 1000)
        behind = try c.decode(Int.self, forKey: .behind)
        toForget = try c.decode(Int.self, forKey: .toForget)
        isUnreadable = try c.decode(Bool.self, forKey: .isUnreadable)
    }
}

/// What came of sharing what is new since this was last asked, whether by itself or not.
public struct Synced: Decodable, Hashable, Sendable {
    /// Memories that came from other devices.
    public let new: Int
    /// Memories that went into the folder.
    public let sent: Int
    /// Memories that another device was told to forget, and that are erased here now too.
    public let erased: Int
    /// How often others were told to forget something.
    public let told: Int
    /// Files that cannot be read yet, or that have to wait for others. They may still be on their way.
    public let waiting: Int
    /// Files that nobody could read for a long time. They must be damaged, and the user can delete them.
    public let damaged: [URL]
    /// Nothing that is forgotten here is in the folder any more, as far as all files can be read.
    public let isClean: Bool
    public let devices: [Device]

    enum CodingKeys: String, CodingKey {
        case new, sent, erased, told, waiting, unreadable, damaged, devices
        case isClean = "clean"
    }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        new = try c.decode(Int.self, forKey: .new)
        sent = try c.decode(Int.self, forKey: .sent)
        erased = try c.decode(Int.self, forKey: .erased)
        told = try c.decode(Int.self, forKey: .told)
        waiting = try c.decode(Int.self, forKey: .waiting) + c.decode(Int.self, forKey: .unreadable)
        damaged = try c.decode([String].self, forKey: .damaged).map { URL(filePath: $0) }
        isClean = try c.decode(Bool.self, forKey: .isClean)
        devices = try c.decode([Device].self, forKey: .devices)
    }
}

public struct WaxError: Error, Decodable, Sendable, LocalizedError, CustomStringConvertible {
    public enum Kind: String, Sendable {
        /// The disk or the file system refused something.
        case storage
        /// The folder holds something else.
        case notAStore = "not_a_store"
        /// A newer version of Wax made the store.
        case newer
        /// The store is not the one that was opened any more. Open it again.
        case changed
        /// See ``WaxStore/pause(then:)``.
        case paused
        /// The folder that the store is shared through cannot be used now.
        case folder
        /// The server that the store is shared through cannot be used now.
        case server
        /// Something that the user did has not reached the others yet. See ``WaxStore/leave(_:anyway:)``.
        case unsent
        /// The invitation takes a team that the user is in already to another place.
        case moves
        case model
        case notFound = "not_found"
        case invalid
        /// A mistake in Wax itself.
        case `internal`
    }
    public let kind: Kind
    public let message: String

    enum CodingKeys: CodingKey {
        case kind, message
    }
    init(kind: Kind, message: String) {
        self.kind = kind
        self.message = message
    }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try Kind(rawValue: c.decode(String.self, forKey: .kind)) ?? .internal
        message = try c.decode(String.self, forKey: .message)
    }

    public var description: String { message }
    public var errorDescription: String? { message }
}

/// Any JSON value. Whole numbers come back as an `integer`, however they were saved.
public enum JSON: Codable, Hashable, Sendable {
    case null
    case bool(Bool)
    case integer(Int64)
    case number(Double)
    case string(String)
    case array([JSON])
    case object([String: JSON])

    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
        } else if let v = try? c.decode(Bool.self) {
            self = .bool(v)
        } else if let v = try? c.decode(Int64.self) {
            self = .integer(v)
        } else if let v = try? c.decode(Double.self) {
            self = .number(v)
        } else if let v = try? c.decode(String.self) {
            self = .string(v)
        } else if let v = try? c.decode([JSON].self) {
            self = .array(v)
        } else {
            self = try .object(c.decode([String: JSON].self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let v): try c.encode(v)
        case .integer(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }
}

extension JSON: ExpressibleByNilLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByFloatLiteral, ExpressibleByStringLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral
{
    public init(nilLiteral: ()) { self = .null }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(integerLiteral value: Int64) { self = .integer(value) }
    public init(floatLiteral value: Double) { self = .number(value) }
    public init(stringLiteral value: String) { self = .string(value) }
    public init(arrayLiteral elements: JSON...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, JSON)...) {
        self = .object(Dictionary(elements) { _, last in last })
    }
}

extension Date {
    init(wax milliseconds: Int64) {
        self.init(timeIntervalSince1970: Double(milliseconds) / 1000)
    }
    /// `distantFuture` and the like included.
    var wax: Int64 {
        let milliseconds = (timeIntervalSince1970 * 1000).rounded()
        return Int64(exactly: milliseconds) ?? (milliseconds > 0 ? .max : .min)
    }
}

extension String {
    /// A range that is counted in bytes of UTF-8.
    fileprivate func range(_ bytes: [Int]) -> Range<Index> {
        guard bytes.count == 2, bytes[0] <= bytes[1],
            let start = utf8.index(startIndex, offsetBy: bytes[0], limitedBy: endIndex),
            let end = utf8.index(startIndex, offsetBy: bytes[1], limitedBy: endIndex)
        else { return startIndex..<startIndex }
        return start..<end
    }
}
