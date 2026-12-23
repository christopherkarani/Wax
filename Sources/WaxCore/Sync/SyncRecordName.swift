import Foundation

/// Names a ``SyncRecord`` wherever records are exchanged. The same record has the same name on
/// every device, so sending it twice stores it once.
package struct SyncRecordName: Hashable, Sendable {
    package enum Kind: String, Sendable {
        case entry
        case close
        case redact
        case forget
    }

    package var kind: Kind
    /// The entry's, close's or redaction's own ID; for a forget, the forgotten entry's.
    package var id: UUID

    package init(kind: Kind, id: UUID) {
        self.kind = kind
        self.id = id
    }

    package var rawValue: String { "\(kind.rawValue)-\(id.uuidString.lowercased())" }

    package init?(rawValue: String) {
        let parts = rawValue.split(separator: "-", maxSplits: 1)
        guard parts.count == 2,
              let kind = Kind(rawValue: String(parts[0])),
              let id = UUID(uuidString: String(parts[1])) else { return nil }
        self.init(kind: kind, id: id)
    }
}

extension SyncRecord {
    package var name: SyncRecordName {
        switch self {
        case .entry(let entry): SyncRecordName(kind: .entry, id: entry.id)
        case .close(let close): SyncRecordName(kind: .close, id: close.id)
        case .redact(let redaction): SyncRecordName(kind: .redact, id: redaction.id)
        case .forget(let target): SyncRecordName(kind: .forget, id: target)
        }
    }
}
