import Foundation
import WaxCore

/// What a store's frames say about sync: the merged state, and which frame holds what.
///
/// Rebuilt from the frames each time instead of kept beside them, so it cannot disagree with
/// the store after a crash, a restore, or a write by an older Wax.
struct SyncLedger {
    private(set) var state = SyncState()
    /// Undeleted frames by entry ID. More than one only when copies of an entry differ, or an
    /// older store saved the same text twice in one millisecond.
    private(set) var liveFrames: [UUID: [Copy]] = [:]
    private var closeFrames: [UUID: UInt64] = [:]
    /// Entries that must not leave this device, forgotten ones included.
    private(set) var deviceOnly: Set<UUID> = []
    private var deviceOnlyCloses: Set<UUID> = []

    struct Copy {
        var frameId: UInt64
        var digest: Data
        var sources: [UUID]
        var isSuperseded: Bool
        /// Whether every known redaction is cut from its text.
        var isCut: Bool
    }

    init(frames: [FrameMeta]) throws {
        var sourcesOfDeleted: [UUID: [UUID]] = [:]
        var records: [SyncRecord] = []
        for frame in frames where frame.role == .system {
            guard let record = SyncFormat.record(of: frame) else { continue }
            switch record {
            case .close(let close):
                closeFrames[close.id] = frame.id
                if SyncFormat.isDeviceOnly(frame) { deviceOnlyCloses.insert(close.id) }
                records.append(record)
            case .forget(let target):
                if SyncFormat.isDeviceOnly(frame) { deviceOnly.insert(target) }
                records.append(record)
            case .redact(let redaction):
                if SyncFormat.isDeviceOnly(frame) { deviceOnly.insert(redaction.target) }
                // Before the entries: which copy of an entry counts depends on its cuts.
                _ = try state.merge(record)
            case .entry:
                break
            }
        }
        for frame in frames where SyncFormat.isEntry(frame) {
            let id = SyncFormat.id(of: frame)
            let metadata = SyncFormat.entryMetadata(of: frame)
            let sources = SyncEntry.sources(in: metadata)
            if SyncFormat.isDeviceOnly(frame) { deviceOnly.insert(id) }
            // Also from a deleted frame: other devices may have this close already.
            if let close = Self.impliedClose(of: frame, id: id, in: frames) {
                records.append(.close(close.record))
                if close.isDeviceOnly { deviceOnlyCloses.insert(close.record.id) }
            }
            guard frame.status == .active else {
                sourcesOfDeleted[id] = sources
                continue
            }
            let digest = try SyncEntry.digest(
                id: id,
                savedAtMs: frame.timestamp,
                kind: frame.kind,
                textChecksum: SyncFormat.textChecksum(of: frame),
                metadata: metadata
            )
            liveFrames[id, default: []].append(Copy(
                frameId: frame.id,
                digest: digest,
                sources: sources,
                isSuperseded: frame.supersededBy != nil,
                isCut: Self.isCut(frame, cuts: state.cuts(in: id))
            ))
        }
        for (id, copies) in liveFrames {
            let cut = copies.filter(\.isCut)
            for copy in cut.isEmpty ? copies : cut {
                state.load(id: id, sources: copy.sources, digest: copy.digest)
            }
        }
        for record in records {
            _ = try state.merge(record)
        }
        // An older Wax deletes a frame without writing a forget. A live copy means the frame
        // was a duplicate that lost, not a forgotten memory.
        for id in sourcesOfDeleted.keys where liveFrames[id] == nil {
            _ = try state.merge(.forget(id))
        }
        spreadDeviceOnly(sourcesOfDeleted: sourcesOfDeleted)
    }

    /// Everything other devices may have. The value tells versions of an entry apart, since a cut
    /// changes its text; other records never change, so theirs is empty.
    var outgoing: [SyncRecordName: Data] {
        var records: [SyncRecordName: Data] = [:]
        for (id, entry) in state.entries where !deviceOnly.contains(id) {
            records[SyncRecordName(kind: .entry, id: id)] = entry.digest
        }
        for close in state.closes.values where !isDeviceOnly(close) {
            records[SyncRecordName(kind: .close, id: close.id)] = Data()
        }
        for (target, redactions) in state.redactions where !deviceOnly.contains(target) {
            for redaction in redactions { records[SyncRecordName(kind: .redact, id: redaction.id)] = Data() }
        }
        for id in state.forgotten where !deviceOnly.contains(id) {
            records[SyncRecordName(kind: .forget, id: id)] = Data()
        }
        return records
    }

    /// Whether the store has taken in a record with this name.
    func contains(_ name: SyncRecordName) -> Bool {
        switch name.kind {
        case .entry: state.entries[name.id] != nil || state.forgotten.contains(name.id)
        case .close: state.closes[name.id] != nil
        case .redact: state.redactions.values.contains { $0.contains { $0.id == name.id } }
        case .forget: state.forgotten.contains(name.id)
        }
    }

    /// The frame to read an entry's text from.
    func frameId(of entry: UUID) -> UInt64? {
        liveFrames[entry]?.first { isKept($0, of: entry) }?.frameId
    }

    /// Undeleted frames whose entry is forgotten, or that hold content that lost to another copy.
    var framesToDelete: [UInt64] {
        liveFrames.flatMap { id, copies in
            copies.filter { !isKept($0, of: id) }.map(\.frameId)
        }.sorted()
    }

    /// Entries with a redaction that no stored copy has applied.
    var entriesToCut: [UUID] {
        state.redactions.keys.filter { id in
            state.entries[id] != nil && liveFrames[id]?.contains(where: \.isCut) == false
        }
    }

    /// Closes that exist only as a supersede link on a frame about to be deleted, while another
    /// copy of the entry stays. Without a record of its own that copy would become current.
    var closesToRecord: [(record: SyncClose, isDeviceOnly: Bool)] {
        state.closes.values.filter { close in
            closeFrames[close.id] == nil && state.entries[close.target] != nil
                && liveFrames[close.target]?.contains { !isKept($0, of: close.target) } == true
        }.map { ($0, isDeviceOnly($0)) }
    }

    /// Current frames whose entry has a close on record, with the frame of its first close.
    var framesToSupersede: [(target: UInt64, by: UInt64)] {
        var firstClose: [UUID: SyncClose] = [:]
        for close in state.closes.values where closeFrames[close.id] != nil {
            if let other = firstClose[close.target],
               (other.closedAtMs, other.id.uuidString) < (close.closedAtMs, close.id.uuidString) {
                continue
            }
            firstClose[close.target] = close
        }
        return firstClose.values.flatMap { close -> [(target: UInt64, by: UInt64)] in
            guard let by = closeFrames[close.id] else { return [] }
            return (liveFrames[close.target] ?? [])
                .filter { !$0.isSuperseded && isKept($0, of: close.target) }
                .map { ($0.frameId, by) }
        }.sorted { $0.target < $1.target }
    }

    private func isKept(_ copy: Copy, of entry: UUID) -> Bool {
        guard state.entries[entry]?.digest == copy.digest else { return false }
        return copy.isCut || liveFrames[entry]?.contains(where: \.isCut) == false
    }

    private func isDeviceOnly(_ close: SyncClose) -> Bool {
        deviceOnlyCloses.contains(close.id) || deviceOnly.contains(close.target)
    }

    /// A fact read from a memory that stays here stays here too, whoever wrote its metadata.
    private mutating func spreadDeviceOnly(sourcesOfDeleted: [UUID: [UUID]]) {
        guard !deviceOnly.isEmpty else { return }
        let derived = sourcesOfDeleted.merging(state.entries.mapValues(\.sources)) { _, live in live }
            .filter { !$0.value.isEmpty }
        var spreading = true
        while spreading {
            spreading = false
            for (id, sources) in derived where !deviceOnly.contains(id) && sources.contains(where: deviceOnly.contains) {
                deviceOnly.insert(id)
                spreading = true
            }
        }
    }

    private static func isCut(_ frame: FrameMeta, cuts: [Range<Int>]) -> Bool {
        guard !cuts.isEmpty else { return true }
        let applied = (frame.metadata?.entries[SyncFormat.appliedCutsKey] ?? "")
            .split(separator: ",").compactMap { SyncFormat.range($0) }
        return cuts.allSatisfy { cut in
            applied.contains { $0.lowerBound <= cut.lowerBound && cut.upperBound <= $0.upperBound }
        }
    }

    /// A supersede link that no close record explains, as an older Wax writes.
    private static func impliedClose(
        of frame: FrameMeta,
        id: UUID,
        in frames: [FrameMeta]
    ) -> (record: SyncClose, isDeviceOnly: Bool)? {
        // Frame IDs are dense, so a frame's ID is its index.
        guard let by = frame.supersededBy, by < UInt64(frames.count) else { return nil }
        let replacement = frames[Int(by)]
        guard replacement.kind != SyncFormat.closeKind else { return nil }
        return (
            SyncClose(
                id: SyncFormat.impliedCloseID(target: id, replacement: SyncFormat.id(of: replacement)),
                target: id,
                closedAtMs: replacement.timestamp
            ),
            SyncFormat.isDeviceOnly(replacement)
        )
    }
}
