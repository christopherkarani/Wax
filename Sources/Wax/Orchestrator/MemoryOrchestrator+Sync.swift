import Foundation
import WaxCore

extension MemoryOrchestrator {
    /// Names of the records other devices may have. Device-only entries, what was derived from
    /// them, and their closes and forgets are left out.
    package func outgoingSyncRecords() async throws -> Set<SyncRecordName> {
        Set(try await syncLedger().outgoing.keys)
    }

    /// The records behind `names`. Leaves out names this store no longer sends, such as an entry
    /// forgotten since it was listed.
    package func syncRecords(named names: some Sequence<SyncRecordName>) async throws -> [SyncRecord] {
        let ledger = try await syncLedger()
        let outgoing = ledger.outgoing
        let redactions = Dictionary(
            uniqueKeysWithValues: ledger.state.redactions.values.joined().map { ($0.id, $0) }
        )
        var records: [SyncRecord] = []
        for name in names where outgoing[name] != nil {
            switch name.kind {
            case .entry:
                if let entry = try await syncEntry(name.id, in: ledger) { records.append(.entry(entry)) }
            case .close:
                if let close = ledger.state.closes[name.id] { records.append(.close(close)) }
            case .redact:
                if let redaction = redactions[name.id] { records.append(.redact(redaction)) }
            case .forget:
                records.append(.forget(name.id))
            }
        }
        return records
    }

    /// Merges records from another device, or a local close, cut or forget, into the store.
    ///
    /// The records land in one commit, then the frames they are about are cut, closed or
    /// deleted. If that is interrupted, the next call finishes it: it compares the whole store
    /// with its records, not only what arrived.
    package func mergeSyncRecords(_ records: [SyncRecord]) async throws {
        try beginWrite()
        defer { endWrite() }
        var ledger = try await syncLedger()
        let additions = try Self.additions(from: records, to: ledger)
        if !additions.isEmpty {
            _ = try await importDocumentsAdmitted(additions)
            ledger = try await syncLedger()
        }
        let recut = try await recutDocuments(in: ledger)
        if !recut.isEmpty {
            _ = try await importDocumentsAdmitted(recut)
            ledger = try await syncLedger()
        }
        let closes = ledger.closesToRecord
        if !closes.isEmpty {
            _ = try await importDocumentsAdmitted(closes.map {
                SyncFormat.document(for: $0.record, isDeviceOnly: $0.isDeviceOnly)
            })
            ledger = try await syncLedger()
        }
        let superseded = ledger.framesToSupersede
        for (target, close) in superseded {
            try await wax.supersede(supersededId: target, supersedingId: close)
        }
        let deleted = ledger.framesToDelete
        if !deleted.isEmpty {
            try await deleteAdmitted(frameIds: deleted)
        } else if !superseded.isEmpty {
            try await flush()
        }
    }

    /// Entries that are neither closed nor forgotten, for comparing stores.
    package func currentSyncEntries() async throws -> [SyncEntry] {
        let ledger = try await syncLedger()
        var entries: [SyncEntry] = []
        for id in ledger.state.currentIDs {
            if let entry = try await syncEntry(id, in: ledger) { entries.append(entry) }
        }
        return entries
    }

    /// Internal only because of the file split.
    func syncLedger() async throws -> SyncLedger {
        try SyncLedger(frames: await wax.frameMetasIncludingPending())
    }

    private func syncEntry(_ id: UUID, in ledger: SyncLedger) async throws -> SyncEntry? {
        guard let frameId = ledger.frameId(of: id),
              let frame = await wax.frameMetasIncludingPending(frameIds: [frameId])[frameId] else { return nil }
        let content = try await wax.frameContentIncludingPending(frameId: frameId)
        // An older Wax drops a replaced memory's text when it compacts. Another device may still
        // have it, so an empty copy must not be sent in its place.
        guard ContentHasher.hash(content) == SyncFormat.textChecksum(of: frame) else { return nil }
        guard let text = String(data: content, encoding: .utf8) else {
            throw WaxError.decodingError(reason: "memory frame \(frameId) is not UTF-8")
        }
        return SyncEntry(
            id: id,
            savedAtMs: frame.timestamp,
            kind: frame.kind,
            text: text,
            metadata: SyncFormat.entryMetadata(of: frame)
        )
    }

    /// New copies of the stored entries that have cuts to make. The old copies are deleted once
    /// these are committed.
    private func recutDocuments(in ledger: SyncLedger) async throws -> [ImportDocument] {
        var documents: [ImportDocument] = []
        for id in ledger.entriesToCut {
            guard var entry = try await syncEntry(id, in: ledger) else { continue }
            let cuts = ledger.state.cuts(in: id)
            entry.text = SyncRedaction.applying(cuts, to: entry.text)
            documents.append(SyncFormat.document(for: entry, cuts: cuts))
        }
        return documents
    }

    /// The frames `records` add to a store that holds `ledger`.
    private static func additions(from records: [SyncRecord], to ledger: SyncLedger) throws -> [ImportDocument] {
        var state = ledger.state
        var entries: [UUID: SyncEntry] = [:]
        var documents: [ImportDocument] = []
        func merge(_ record: SyncRecord) throws {
            for effect in try state.merge(record) {
                switch effect {
                case .insert(let entry), .replace(let entry):
                    entries[entry.id] = entry
                case .close(let close):
                    documents.append(SyncFormat.document(for: close))
                case .redact(let redaction):
                    documents.append(SyncFormat.document(for: redaction))
                case .forget(let id):
                    entries[id] = nil
                    documents.append(SyncFormat.document(forForgotten: id))
                }
            }
        }
        // Entries last, so each is cut before it is compared with the stored copy.
        for record in records where record.name.kind != .entry { try merge(record) }
        for record in records where record.name.kind == .entry { try merge(record) }
        return entries.values.sorted {
            ($0.savedAtMs, $0.id.uuidString) < ($1.savedAtMs, $1.id.uuidString)
        }.map { SyncFormat.document(for: $0, cuts: state.cuts(in: $0.id)) } + documents
    }
}
