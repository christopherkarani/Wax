import Foundation

/// The merged view of every record a device has seen.
///
/// Merging is a union of grow-only sets (entries, closes, redactions, forgets), so records can arrive
/// in any order and any number of times and every device that has seen the same records holds
/// the same state. Three rules read from those sets:
///
/// - A forgotten entry is gone, whether the forget arrives before or after it.
/// - A derived entry whose sources are all forgotten is forgotten. A source that has not
///   arrived is not a forgotten one, so a half-finished sync hides nothing.
/// - Redacted bytes are cut from an entry whichever arrives first. The state holds no text, so
///   after a ``Effect/redact(_:)`` the caller cuts a stored entry and loads it again.
///
/// Holds no text: entries stay in the store, and this keeps what merging needs.
package struct SyncState: Equatable, Sendable {
    /// What merging needs to know about an entry.
    package struct Entry: Equatable, Sendable {
        package var sources: [UUID]
        /// ``SyncEntry/digest(id:savedAtMs:kind:textChecksum:metadata:)``.
        package var digest: Data

        package init(sources: [UUID], digest: Data) {
            self.sources = sources
            self.digest = digest
        }
    }

    /// What the store must do so that it matches the state after a merge.
    package enum Effect: Equatable, Sendable {
        /// Write this entry.
        case insert(SyncEntry)
        /// Two devices hold different content under one ID; every device keeps this one.
        case replace(SyncEntry)
        /// Record this close. The target may not have arrived yet.
        case close(SyncClose)
        /// Record this cut, and cut the target's text if the store has it.
        case redact(SyncRedaction)
        /// Remember that this ID is forgotten, and remove its entry if the store has it.
        case forget(UUID)
    }

    package private(set) var entries: [UUID: Entry] = [:]
    package private(set) var closes: [UUID: SyncClose] = [:]
    package private(set) var redactions: [UUID: Set<SyncRedaction>] = [:]
    package private(set) var forgotten: Set<UUID> = []
    /// Derived entries by source, including sources that have not arrived.
    private var derived: [UUID: Set<UUID>] = [:]
    private var closesByTarget: [UUID: Set<UUID>] = [:]

    package init() {}

    /// Merges one record and returns what changed, in the order to apply it. Empty when the
    /// record added nothing.
    package mutating func merge(_ record: SyncRecord) throws -> [Effect] {
        switch record {
        case .entry(let entry):
            var entry = entry
            entry.text = SyncRedaction.applying(cuts(in: entry.id), to: entry.text)
            return mergeEntry(entry, digest: try entry.digest())
        case .close(let close):
            return mergeClose(close)
        case .redact(let redaction):
            let isNew = redactions[redaction.target, default: []].insert(redaction).inserted
            return isNew ? [.redact(redaction)] : []
        case .forget(let target):
            return forget(target)
        }
    }

    /// Adds an entry the store already holds, without its text.
    package mutating func load(id: UUID, sources: [UUID], digest: Data) {
        guard !forgotten.contains(id) else { return }
        if let existing = entries[id] {
            guard digest.lexicographicallyPrecedes(existing.digest) else { return }
            unlinkSources(of: id)
        }
        link(id, sources: sources, digest: digest)
    }

    /// The bytes to cut from an entry: sorted, with overlapping and adjoining ranges joined.
    package func cuts(in id: UUID) -> [Range<Int>] {
        var joined: [Range<Int>] = []
        for range in (redactions[id] ?? []).map(\.range).sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = joined.last, range.lowerBound <= last.upperBound {
                joined[joined.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                joined.append(range)
            }
        }
        return joined
    }

    /// When the entry was closed, or `nil` if it is current. The earliest close counts.
    package func closedAtMs(_ id: UUID) -> Int64? {
        closesByTarget[id]?.compactMap { closes[$0]?.closedAtMs }.min()
    }

    /// Entries that are neither forgotten nor closed.
    package var currentIDs: Set<UUID> {
        Set(entries.keys.filter { closesByTarget[$0] == nil })
    }

    private mutating func mergeEntry(_ entry: SyncEntry, digest: Data) -> [Effect] {
        guard !forgotten.contains(entry.id) else { return [] }
        if let existing = entries[entry.id] {
            // An entry never changes, so this takes a bug or a tampered record. Any rule works
            // as long as every device picks the same one whatever arrived first.
            guard digest.lexicographicallyPrecedes(existing.digest) else { return [] }
            unlinkSources(of: entry.id)
            link(entry.id, sources: entry.sources, digest: digest)
            return [.replace(entry)] + forgetIfSourceless(entry.id)
        }
        link(entry.id, sources: entry.sources, digest: digest)
        if isSourceless(entry.id) {
            // Never written, so there is nothing to insert first.
            return forget(entry.id)
        }
        return [.insert(entry)]
    }

    private mutating func mergeClose(_ close: SyncClose) -> [Effect] {
        if let existing = closes[close.id] {
            guard existing != close, Self.precedes(close, existing) else { return [] }
            closesByTarget[existing.target]?.remove(close.id)
            if closesByTarget[existing.target]?.isEmpty == true {
                closesByTarget[existing.target] = nil
            }
        }
        closes[close.id] = close
        closesByTarget[close.target, default: []].insert(close.id)
        return [.close(close)]
    }

    private static func precedes(_ lhs: SyncClose, _ rhs: SyncClose) -> Bool {
        if lhs.closedAtMs != rhs.closedAtMs { return lhs.closedAtMs < rhs.closedAtMs }
        if lhs.target != rhs.target { return lhs.target.bytes.lexicographicallyPrecedes(rhs.target.bytes) }
        return (lhs.validToMs ?? .max) < (rhs.validToMs ?? .max)
    }

    /// Forgets `target` and every derived entry that loses its last source by it.
    private mutating func forget(_ target: UUID) -> [Effect] {
        var effects: [Effect] = []
        var queue = [target]
        while let id = queue.popLast() {
            guard forgotten.insert(id).inserted else { continue }
            effects.append(.forget(id))
            unlinkSources(of: id)
            entries[id] = nil
            for dependent in (derived[id] ?? []).sorted(by: { $0.bytes.lexicographicallyPrecedes($1.bytes) })
            where isSourceless(dependent) {
                queue.append(dependent)
            }
        }
        return effects
    }

    private mutating func forgetIfSourceless(_ id: UUID) -> [Effect] {
        isSourceless(id) ? forget(id) : []
    }

    private func isSourceless(_ id: UUID) -> Bool {
        guard let sources = entries[id]?.sources, !sources.isEmpty else { return false }
        return sources.allSatisfy(forgotten.contains)
    }

    private mutating func link(_ id: UUID, sources: [UUID], digest: Data) {
        entries[id] = Entry(sources: sources, digest: digest)
        for source in sources {
            derived[source, default: []].insert(id)
        }
    }

    private mutating func unlinkSources(of id: UUID) {
        for source in entries[id]?.sources ?? [] {
            derived[source]?.remove(id)
            if derived[source]?.isEmpty == true {
                derived[source] = nil
            }
        }
    }
}
