import Foundation
import WaxCore

/// How entries, closes, redactions and forgets are written as frames.
///
/// All of it uses frame kinds and metadata that stores already have, so there is no migration:
/// an older store reads as entries whose IDs are derived, and an older Wax opens a store with
/// these frames and ignores what it does not know.
package enum SyncFormat {
    package static let idKey = MemoryID.metadataKey
    package static let deviceOnlyKey = EntryMetadata.deviceOnly
    /// The entry a close, redaction or forget is about.
    package static let targetKey = EntryMetadata.target
    package static let validToKey = EntryMetadata.validTo
    /// A redaction's bytes, as `start-end`.
    package static let redactRangeKey = EntryMetadata.redactedRange
    /// The cuts already applied to an entry's frame, as `start-end,start-end`.
    static let appliedCutsKey = EntryMetadata.redactionsApplied
    static let contentHashKey = "wax.content.hash"

    package static let factKind = EntryMetadata.factKind
    package static let closeKind = EntryMetadata.closeKind
    package static let redactKind = EntryMetadata.redactKind
    package static let forgetKind = EntryMetadata.forgetKind

    /// Metadata that belongs to a frame and not to its entry: each device writes its own.
    private static let frameOnlyKeys: Set<String> = [idKey, contentHashKey, appliedCutsKey]

    /// Whether a frame holds an entry: a document `Memory` saved, not a chunk, a frame derived
    /// from one, or another store type's document.
    static func isEntry(_ frame: FrameMeta) -> Bool {
        guard frame.role == .document, frame.parentId == nil else { return false }
        if frame.kind == factKind { return true }
        let metadata = frame.metadata?.entries ?? [:]
        // Compaction drops the hash of a deleted memory and leaves its ID.
        return metadata[contentHashKey] != nil
            || (frame.status == .deleted && frame.kind == nil && metadata[idKey] != nil)
    }

    static func id(of frame: FrameMeta) -> UUID {
        MemoryID(document: frame).uuid
    }

    static func entryMetadata(of frame: FrameMeta) -> [String: String] {
        (frame.metadata?.entries ?? [:]).filter { !frameOnlyKeys.contains($0.key) }
    }

    /// SHA-256 of the text the frame was saved with. Compaction drops a deleted frame's text and
    /// leaves the checksum of empty data, so the hash recorded at save time comes first.
    static func textChecksum(of frame: FrameMeta) -> Data {
        frame.metadata?.entries[contentHashKey].flatMap(Data.init(hexString:)) ?? frame.checksum
    }

    static func text(_ id: UUID) -> String { MemoryID(uuid: id).description }

    static func text(_ range: Range<Int>) -> String { "\(range.lowerBound)-\(range.upperBound)" }

    static func range(_ text: some StringProtocol) -> Range<Int>? {
        let bounds = text.split(separator: "-", omittingEmptySubsequences: false).map { Int($0) }
        guard bounds.count == 2, let lower = bounds[0], let upper = bounds[1], lower >= 0, lower < upper else { return nil }
        return lower..<upper
    }

    /// The close an older store records only as a supersede link.
    static func impliedCloseID(target: UUID, replacement: UUID) -> UUID {
        UUID(hashing: Data("wax.close.id.v1".utf8) + target.bytes + replacement.bytes)
    }

    static func isDeviceOnly(_ frame: FrameMeta) -> Bool {
        frame.metadata?.entries[deviceOnlyKey] == "true"
    }

    /// Reads a close, redaction or forget back from its frame.
    static func record(of frame: FrameMeta) -> SyncRecord? {
        guard frame.role == .system, frame.status == .active,
              let metadata = frame.metadata?.entries,
              let target = metadata[targetKey].flatMap(UUID.init(uuidString:)) else { return nil }
        switch frame.kind {
        case closeKind:
            guard let id = metadata[idKey].flatMap(UUID.init(uuidString:)) else { return nil }
            return .close(SyncClose(
                id: id,
                target: target,
                closedAtMs: frame.timestamp,
                validToMs: metadata[validToKey].flatMap { Int64($0) }
            ))
        case redactKind:
            guard let range = metadata[redactRangeKey].flatMap({ range($0) }) else { return nil }
            return .redact(SyncRedaction(target: target, range: range))
        case forgetKind:
            return .forget(target)
        default:
            return nil
        }
    }

    static func document(for close: SyncClose, isDeviceOnly: Bool = false) -> MemoryOrchestrator.ImportDocument {
        var metadata = [idKey: text(close.id), targetKey: text(close.target)]
        metadata[validToKey] = close.validToMs.map { String($0) }
        if isDeviceOnly { metadata[deviceOnlyKey] = "true" }
        return systemDocument(kind: closeKind, metadata: metadata, atMs: close.closedAtMs)
    }

    static func document(for redaction: SyncRedaction) -> MemoryOrchestrator.ImportDocument {
        systemDocument(
            kind: redactKind,
            metadata: [targetKey: text(redaction.target), redactRangeKey: text(redaction.range)],
            atMs: 0
        )
    }

    static func document(forForgotten id: UUID) -> MemoryOrchestrator.ImportDocument {
        systemDocument(kind: forgetKind, metadata: [targetKey: text(id)], atMs: 0)
    }

    /// `cuts` are those already made in the entry's text.
    static func document(for entry: SyncEntry, cuts: [Range<Int>]) -> MemoryOrchestrator.ImportDocument {
        var metadata = entry.metadata
        metadata[idKey] = text(entry.id)
        if !cuts.isEmpty { metadata[appliedCutsKey] = cuts.map { text($0) }.joined(separator: ",") }
        return .init(text: entry.text, metadata: metadata, origin: .init(savedAtMs: entry.savedAtMs, kind: entry.kind))
    }

    private static func systemDocument(
        kind: String,
        metadata: [String: String],
        atMs: Int64
    ) -> MemoryOrchestrator.ImportDocument {
        .init(text: "", metadata: metadata, origin: .init(savedAtMs: atMs, kind: kind, role: .system))
    }
}
