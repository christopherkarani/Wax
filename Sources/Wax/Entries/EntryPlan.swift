import Foundation
import WaxCore

/// Everything one ``EntryOperation`` will commit, worked out before any of it is written.
struct EntryPlan {
    let nowMs: Int64
    let embedderIsAttached: Bool
    let firstFrameId: UInt64
    var additions = MemoryOrchestrator.ImportAdditions()
    private(set) var frames: [MemoryOrchestrator.ImportFrame] = []
    private(set) var supersedes: [(supersededId: UInt64, supersedingId: UInt64)] = []
    private(set) var deletedFrameIds: [UInt64] = []
    private(set) var forgottenIDs: Set<MemoryID> = []
    /// Memories stored again under their ID, without some of their words.
    private(set) var redactedIDs: Set<MemoryID> = []
    /// The store's facts and the planned ones; `nil` until they are needed.
    var facts: [StoredFact]?
    private var deleted: Set<UInt64> = []

    init(nowMs: Int64, embedderIsAttached: Bool, firstFrameId: UInt64) {
        self.nowMs = nowMs
        self.embedderIsAttached = embedderIsAttached
        self.firstFrameId = firstFrameId
    }

    var nextFrameId: UInt64 { firstFrameId + UInt64(frames.count) }
    var isEmpty: Bool { frames.isEmpty && supersedes.isEmpty && deletedFrameIds.isEmpty }

    func isDeleted(_ frameId: UInt64) -> Bool { deleted.contains(frameId) }

    /// Adds frames numbered from ``nextFrameId`` and returns their numbers.
    @discardableResult
    mutating func append(_ new: [MemoryOrchestrator.ImportFrame]) -> [UInt64] {
        let first = nextFrameId
        frames += new
        return (0..<new.count).map { first + UInt64($0) }
    }

    /// Adds a system frame about `target`.
    @discardableResult
    mutating func appendRecord(
        kind: String,
        target: MemoryID,
        deviceOnly: Bool,
        entries: [String: String] = [:]
    ) -> UInt64 {
        var entries = entries
        entries[EntryMetadata.target] = target.description
        if deviceOnly { entries[EntryMetadata.deviceOnly] = "true" }
        return appendSystemFrame(kind: kind, content: Data(), entries: entries)
    }

    @discardableResult
    mutating func appendSystemFrame(kind: String, content: Data, entries: [String: String]) -> UInt64 {
        append([MemoryOrchestrator.ImportFrame(
            content: content,
            options: FrameMetaSubset(kind: kind, role: .system, metadata: Metadata(entries)),
            searchText: nil,
            embedsWithIdentity: false,
            timestampMs: nowMs
        )])[0]
    }

    /// Ends `target` at `endMs` (for facts) and hides its frames behind `replacement`, or
    /// behind the closing record when nothing replaces it.
    mutating func close(
        _ target: MemoryID,
        frameIds: [UInt64],
        deviceOnly: Bool,
        endMs: Int64?,
        replacement: UInt64?
    ) {
        var entries = [MemoryID.metadataKey: MemoryID().description]
        entries[EntryMetadata.validTo] = endMs.map(String.init)
        let record = appendRecord(
            kind: EntryMetadata.closeKind,
            target: target,
            deviceOnly: deviceOnly,
            entries: entries
        )
        supersedes += frameIds.map { ($0, replacement ?? record) }
        if let index = facts?.firstIndex(where: { $0.id == target }) {
            facts?[index].isLive = false
            facts?[index].validToMs = endMs
        }
    }

    mutating func forget(_ target: MemoryID, frameIds: [UInt64], deviceOnly: Bool) {
        guard forgottenIDs.insert(target).inserted else { return }
        appendRecord(kind: EntryMetadata.forgetKind, target: target, deviceOnly: deviceOnly)
        delete(frameIds)
        facts?.removeAll { $0.id == target }
    }

    /// Replaces the frames of `target` with `rewritten`, which holds its text with `ranges`
    /// blanked. A version that was already hidden stays hidden. One that was hidden without a
    /// closing record gets one, or a device that receives the new frame would show it.
    mutating func redact(
        _ target: MemoryID,
        ranges: [Range<Int>],
        frameIds: [UInt64],
        rewritten: [UInt64],
        deviceOnly: Bool,
        isLive: Bool,
        hasClosing: Bool
    ) {
        redactedIDs.insert(target)
        delete(frameIds)
        for range in ranges {
            let record = appendRecord(
                kind: EntryMetadata.redactKind,
                target: target,
                deviceOnly: deviceOnly,
                entries: [EntryMetadata.redactedRange: ByteRange.encode(range)]
            )
            if !isLive, hasClosing, range == ranges.first {
                supersedes += rewritten.map { ($0, record) }
            }
        }
        if !isLive, !hasClosing {
            close(target, frameIds: rewritten, deviceOnly: deviceOnly, endMs: nil, replacement: nil)
        }
    }

    mutating func delete(_ frameIds: [UInt64]) {
        deletedFrameIds += frameIds.filter { deleted.insert($0).inserted }
    }
}

/// A fact as the store holds it.
package struct StoredFact: Sendable, Equatable {
    package var id: MemoryID
    package var frameId: UInt64
    package var statement: String
    package var key: String?
    package var user: String?
    package var validFromMs: Int64
    package var validToMs: Int64?
    package var learnedAtMs: Int64
    package var author: FactAuthor
    package var writer: String
    package var sources: [FactSourceReference]
    package var deviceOnly: Bool
    /// Neither closed nor replaced.
    package var isLive: Bool

    var comparableKey: String? { key.map(EntryMetadata.comparableKey) }

    func isCurrent(atMs nowMs: Int64) -> Bool {
        isLive && validToMs.map { $0 > nowMs } ?? true
    }

    /// Whether this fact wins over `other` when both claim one key.
    func takesPrecedence(over other: StoredFact) -> Bool {
        (validFromMs, learnedAtMs, id) > (other.validFromMs, other.learnedAtMs, other.id)
    }

    func states(_ statement: String) -> Bool {
        self.statement.compare(
            statement.trimmingCharacters(in: .whitespacesAndNewlines),
            options: .caseInsensitive
        ) == .orderedSame
    }
}
