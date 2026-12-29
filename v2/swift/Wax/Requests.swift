import Foundation

// What the store is asked, and what it replies.

struct Reply<T: Decodable>: Decodable {
    let result: Result<T, WaxError>

    enum CodingKeys: CodingKey {
        case ok, error
    }
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let error = try c.decodeIfPresent(WaxError.self, forKey: .error) {
            result = .failure(error)
        } else {
            result = try .success(c.decode(T.self, forKey: .ok))
        }
    }
}

struct Nothing: Decodable {}
struct Saved: Decodable {
    let ids: [Memory.ID]
}
struct Corrected: Decodable {
    let id: Memory.ID
}
struct Marked: Decodable {
    let id: Memory.ID
}
struct Found: Decodable {
    let memory: Memory?
}
struct Next: Decodable {
    let note: WantedNote?
}
struct Noted: Decodable {
    let id: Memory.ID?
}
struct Wanted: Decodable {
    let wanted: Int
}
struct Memories: Decodable {
    let memories: [Memory]
}
struct Spaces: Decodable {
    let spaces: [Space]
}
struct Rules: Decodable {
    let rules: [Rule]
}
struct Told: Decodable {
    let told: Bool
}
struct Secrets: Decodable {
    let secrets: Bool
}
struct Teams: Decodable {
    struct One: Decodable {
        let number: UInt64
        let name: String
        let me: String
    }
    let teams: [One]
}
struct InATeam: Decodable {
    let team: Teams.One
}
struct Invited: Decodable {
    let invitation: String
}
struct Settled: Decodable {
    let settled: Bool
}
struct Checked: Decodable {
    let damaged: Int
}

struct Shared: Decodable {
    let sharing: Sharing?
}
struct Done: Decodable {
    let synced: Synced?

    enum CodingKeys: CodingKey {
        case done
    }
    init(from decoder: any Decoder) throws {
        let isDone = try decoder.container(keyedBy: CodingKeys.self).decode(Bool.self, forKey: .done)
        synced = isDone ? try Synced(from: decoder) : nil
    }
}

struct Plain: Encodable {
    let `do`: String
}

struct One: Encodable {
    let `do`: String
    let id: Memory.ID
}

struct SaveNote: Encodable {
    let `do` = "save_note"
    let ticket: UUID
    let answer: String?
}

struct Remember: Encodable {
    let `do` = "remember"
    let memories: [NewMemory]
}

struct Correct: Encodable {
    let `do` = "correct"
    let id: Memory.ID
    let text: String
    let who: Speaker
}

struct Forget: Encodable {
    let `do` = "forget"
    let ids: [Memory.ID]
}

struct List: Encodable {
    let `do` = "list"
    let space: String?
    let before: UInt64?
    let ended: Bool
    let limit: Int
}

struct ForBrief: Encodable {
    let question: Question
    let tokens: Int
    let rules: [String]?
    let ahead: Int?

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: Question.CodingKeys.self)
        try c.encode("brief", forKey: .do)
        try question.encodeSearch(in: &c)
        try c.encode(tokens, forKey: .tokens)
        try c.encodeIfPresent(rules, forKey: .rules)
        try c.encodeIfPresent(ahead, forKey: .ahead)
        try c.encodeIfPresent(question.wide, forKey: .wide)
    }
}

struct ForRules: Encodable {
    let `do` = "rules"
    let spaces: [String]
}

struct Pause: Encodable {
    let `do` = "pause"
    let wait = false
}

struct ForSuggestions: Encodable {
    let `do` = "suggestions"
    let spaces: [String]
}

struct SetRule: Encodable {
    let `do` = "set_rule"
    let id: Memory.ID
    let rule: Bool
}

struct Share: Encodable {
    let `do`: String
    let folder: String?
    let server: String?
    let code: String?
    let name: String

    init(do what: String, place: URL, code: String?, name: String) {
        (`do`, self.code, self.name) = (what, code, name)
        (folder, server) = parts(of: place)
    }
}

struct BeginTeam: Encodable {
    let `do` = "begin_team"
    let name: String
    let me: String
    let folder: String?
    let server: String?

    init(name: String, me: String, place: URL) {
        (self.name, self.me) = (name, me)
        (folder, server) = parts(of: place)
    }
}

struct JoinTeam: Encodable {
    let `do` = "join_team"
    let invitation: String
    let me: String
    let folder: String?
    let anyway: Bool
}

struct LeaveTeam: Encodable {
    let `do` = "leave_team"
    let team: UInt64
    let anyway: Bool
}

struct HasSecrets: Encodable {
    let `do` = "has_secrets"
    let text: String
}

struct RenewTeam: Encodable {
    let `do` = "renew_team"
    let folder: String?
    let server: String?

    init(place: URL) {
        (folder, server) = parts(of: place)
    }
}

struct ShareWith: Encodable {
    let `do` = "share_with"
    let team: UInt64
    let ids: [Memory.ID]
    let space: String?
}

/// Any request that a store of a team can answer too.
struct OfTeam<Request: Encodable & Sendable>: Encodable, Sendable {
    let team: UInt64
    let request: Request

    enum CodingKeys: CodingKey {
        case team
    }
    func encode(to encoder: any Encoder) throws {
        try request.encode(to: encoder)
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(team, forKey: .team)
    }
}

/// A folder or the address of a server.
func parts(of place: URL) -> (folder: String?, server: String?) {
    place.isFileURL ? (place.path(percentEncoded: false), nil) : (nil, place.absoluteString)
}

struct Sync: Encodable {
    let `do` = "sync"
    let patience: Int64
}

struct RemoveDevice: Encodable {
    let `do` = "remove_device"
    let id: String
}

struct Import: Encodable {
    let `do`: String
    let folder: String
}

struct ImportWax1: Encodable {
    let `do` = "import_wax_1"
    let stores: [String]?
}

struct Settle: Encodable {
    let `do` = "settle"
    let patience: Int64
}

extension Duration {
    var milliseconds: Int64 {
        let (seconds, attoseconds) = components
        // A hundred years is as good as forever.
        return min(max(0, seconds), 3_200_000_000) * 1000 + max(0, attoseconds) / 1_000_000_000_000_000
    }
}
