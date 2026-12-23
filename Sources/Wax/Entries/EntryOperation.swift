import Foundation
import WaxCore

/// A fact to write. See ``MemoryOrchestrator/perform(_:)``.
package struct FactDraft: Sendable, Equatable {
    package enum Location: Sendable, Equatable {
        /// The fact came from the memory as a whole.
        case whole
        /// These words of the memory.
        case quote(String)
        /// These UTF-8 bytes of the memory's stored text.
        case range(Range<Int>)
    }

    package struct Source: Sendable, Equatable {
        package var id: MemoryID
        package var location: Location

        package init(id: MemoryID, location: Location = .whole) {
            self.id = id
            self.location = location
        }
    }

    package var statement: String
    /// What the fact is about. A user has at most one current fact per key.
    package var key: String?
    package var sources: [Source]
    /// When the fact became true. Defaults to when its newest source was saved, or now.
    package var validFromMs: Int64?
    /// When it stopped being true, if that is known already.
    package var validToMs: Int64?
    package var user: String?
    package var deviceOnly: Bool
    package var author: FactAuthor
    package var writer: String

    package init(
        statement: String,
        key: String? = nil,
        sources: [Source] = [],
        validFromMs: Int64? = nil,
        validToMs: Int64? = nil,
        user: String? = nil,
        deviceOnly: Bool = false,
        author: FactAuthor = .model,
        writer: String
    ) {
        self.statement = statement
        self.key = key
        self.sources = sources
        self.validFromMs = validFromMs
        self.validToMs = validToMs
        self.user = user
        self.deviceOnly = deviceOnly
        self.author = author
        self.writer = writer
    }
}

/// Facts, closings and progress that a background writer saves together or not at all.
package struct EntryBatch: Sendable, Equatable {
    package struct Closing: Sendable, Equatable {
        package var id: MemoryID
        package var endMs: Int64
        /// The place in ``EntryBatch/facts`` of the fact that ended this one. If that fact is not
        /// written because its sources are gone, this one stays open.
        package var endedBy: Int?

        package init(id: MemoryID, endMs: Int64, endedBy: Int? = nil) {
            self.id = id
            self.endMs = endMs
            self.endedBy = endedBy
        }
    }

    /// Replaces what was saved under `name`. Read it with
    /// ``MemoryOrchestrator/entryProgress(named:)``.
    package struct Progress: Sendable, Equatable {
        package var name: String
        package var data: Data

        package init(name: String, data: Data) {
            self.name = name
            self.data = data
        }
    }

    package var facts: [FactDraft]
    /// Facts that stopped being true with nothing in their place.
    package var closings: [Closing]
    package var progress: Progress?

    package init(facts: [FactDraft] = [], closings: [Closing] = [], progress: Progress? = nil) {
        self.facts = facts
        self.closings = closings
        self.progress = progress
    }
}

package enum FactOutcome: Sendable, Equatable {
    case written(MemoryID)
    /// The store already says this.
    case existing(MemoryID)
    /// Not written: a person edited the current fact with this key, and a background writer
    /// must not overrule them.
    case keptPersonsFact(MemoryID)
    /// Not written: every memory it came from was forgotten or, for a background writer,
    /// corrected since it was read.
    case sourcesForgotten

    package var id: MemoryID? {
        switch self {
        case .written(let id), .existing(let id), .keptPersonsFact(let id): id
        case .sourcesForgotten: nil
        }
    }
}

/// A change to entries, applied in one commit.
package enum EntryOperation: Sendable {
    /// Writes one fact for the app, which may replace a person's.
    case learn(FactDraft)
    case write(EntryBatch)
    case correct(MemoryID, text: String, user: String?, resolvesRelativeDates: Bool)
    case forget(MemoryID, user: String?)
    case forgetEverything(user: String?)
}
