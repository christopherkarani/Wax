import Foundation
import WaxCore

/// Finds entries by ``MemoryID`` and knows how they relate, without rescanning the store on
/// every call.
///
/// A frame's metadata, role and parent never change, so each frame is read once and new
/// frames are added as they appear. Status does change: this holds frame numbers, and callers
/// read the current ``FrameMeta`` for them.
struct EntryIndex {
    /// Frames below this number have been read.
    private(set) var scannedCount: UInt64 = 0
    private(set) var factFrameIds: [UInt64] = []
    private(set) var closings: [MemoryID: Closing] = [:]
    /// Where words were cut from each memory's text.
    private(set) var redactedRanges: [MemoryID: [Range<Int>]] = [:]
    private(set) var forgottenIDs: Set<MemoryID> = []
    /// The progress frames of each writer, oldest first.
    private(set) var progressFrameIds: [String: [UInt64]] = [:]
    /// Frames of each named user, chunks included.
    private(set) var frameCountByUser: [String: Int] = [:]
    private var frameIdByStoredID: [MemoryID: UInt64] = [:]
    /// The first frame of each ID; ``frameIdByStoredID`` moves on when words are cut.
    private var firstFrameIdByStoredID: [MemoryID: UInt64] = [:]
    /// For memories whose words were cut, in the frame of ``frameIdByStoredID``.
    private var blankByteCountByStoredID: [MemoryID: Int] = [:]
    private var childFrameIds: [UInt64: [UInt64]] = [:]
    /// Versions of one entry, linked both ways between a version and the one it corrects.
    private var linkedVersions: [MemoryID: [MemoryID]] = [:]
    /// Entries saved without an ID. Their derived IDs are computed only when an ID is not
    /// among the stored ones: hashing a large old store takes a noticeable moment.
    private(set) var framesWithoutStoredID: [UInt64] = []
    private var frameIdByDerivedID: [MemoryID: UInt64] = [:]

    struct Closing: Equatable {
        var endMs: Int64?
    }

    var namedUserFrameCount: Int { frameCountByUser.values.reduce(0, +) }

    /// Adds the frames that are new. `frames` are in order and continue at or below
    /// ``scannedCount``.
    mutating func add(_ frames: some Sequence<FrameMeta>) {
        for frame in frames where frame.id >= scannedCount {
            add(frame)
            scannedCount = frame.id + 1
        }
    }

    private mutating func add(_ frame: FrameMeta) {
        if let parent = frame.parentId {
            childFrameIds[parent, default: []].append(frame.id)
        }
        let entries = frame.metadata?.entries ?? [:]
        if let user = frame.entryUser {
            frameCountByUser[user, default: 0] += 1
        }
        if frame.role == .system {
            addRecord(frame)
            return
        }
        guard frame.isEntryRoot else { return }
        guard let id = entries[MemoryID.metadataKey].flatMap(MemoryID.init) else {
            framesWithoutStoredID.append(frame.id)
            return
        }
        if firstFrameIdByStoredID[id] == nil { firstFrameIdByStoredID[id] = frame.id }
        // A memory whose words were cut is stored again under its ID. The frame with the most
        // cuts counts, then the newest: a copy from another device can arrive late and uncut.
        let blankByteCount = Set(ByteRange.decodeList(entries[EntryMetadata.redactionsApplied]).joined()).count
        if let known = blankByteCountByStoredID[id], known > blankByteCount { return }
        if blankByteCount > 0 { blankByteCountByStoredID[id] = blankByteCount }
        frameIdByStoredID[id] = frame.id
        if frame.kind == EntryMetadata.factKind {
            factFrameIds.append(frame.id)
        }
        if let older = entries[EntryMetadata.replaces].flatMap(MemoryID.init), older != id {
            linkedVersions[id, default: []].append(older)
            linkedVersions[older, default: []].append(id)
        }
    }

    private mutating func addRecord(_ frame: FrameMeta) {
        switch frame.kind {
        case EntryMetadata.closeKind:
            guard let target = frame.entry(EntryMetadata.target).flatMap(MemoryID.init) else { return }
            let end = frame.milliseconds(EntryMetadata.validTo)
            // Two devices can close one fact. The earlier end wins on both.
            let earlier = [closings[target]?.endMs, end].compactMap { $0 }.min()
            closings[target] = Closing(endMs: earlier)
        case EntryMetadata.forgetKind:
            guard let target = frame.entry(EntryMetadata.target).flatMap(MemoryID.init) else { return }
            forgottenIDs.insert(target)
        case EntryMetadata.redactKind:
            guard let target = frame.entry(EntryMetadata.target).flatMap(MemoryID.init),
                  let range = frame.entry(EntryMetadata.redactedRange).flatMap(ByteRange.decode) else { return }
            redactedRanges[target, default: []].append(range)
        case EntryMetadata.progressKind:
            guard let name = frame.entry(EntryMetadata.progressName) else { return }
            progressFrameIds[name, default: []].append(frame.id)
        default:
            break
        }
    }

    // MARK: Lookups

    func storedFrameId(of id: MemoryID) -> UInt64? {
        frameIdByStoredID[id] ?? frameIdByDerivedID[id]
    }

    /// Computes the IDs of `frames`, which cover ``framesWithoutStoredID`` so far.
    mutating func addDerivedIDs(of frames: some Sequence<FrameMeta>) {
        for frame in frames {
            frameIdByDerivedID[MemoryID(document: frame)] = frame.id
        }
        let known = Set(frameIdByDerivedID.values)
        framesWithoutStoredID.removeAll { known.contains($0) }
    }

    /// Every version of the entry `id` is a version of, itself included.
    func versions(of id: MemoryID) -> Set<MemoryID> {
        var found: Set<MemoryID> = [id]
        var queue = [id]
        while let next = queue.popLast() {
            for linked in linkedVersions[next] ?? [] where found.insert(linked).inserted {
                queue.append(linked)
            }
        }
        return found
    }

    /// The frame that first held this entry, before corrections and cuts stored it again.
    func firstFrameId(of frame: FrameMeta) -> UInt64 {
        guard let id = frame.entry(MemoryID.metadataKey).flatMap(MemoryID.init) else { return frame.id }
        guard linkedVersions[id] != nil else { return firstFrameIdByStoredID[id] ?? frame.id }
        return versions(of: id)
            .compactMap { firstFrameIdByStoredID[$0] ?? frameIdByDerivedID[$0] }
            .min() ?? frame.id
    }

    /// The frame and everything derived from it: chunks, and what was extracted from them.
    func frameWithDescendants(_ frameId: UInt64) -> [UInt64] {
        var found = [frameId]
        var next = 0
        while next < found.count {
            // A child is always newer than its parent, so this ends.
            found += (childFrameIds[found[next]] ?? []).filter { $0 > found[next] }
            next += 1
        }
        return found
    }

    /// The frames of other people a search for `user` can run into.
    func otherUsersFrameCount(for user: String?) -> Int {
        guard let user else { return namedUserFrameCount }
        return Int(scannedCount) - (frameCountByUser[user] ?? 0)
    }
}
