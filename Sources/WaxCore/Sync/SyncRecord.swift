import Foundation

/// One memory or fact as it travels between devices. Never changes once written: an edit is a
/// new entry plus a ``SyncClose``.
package struct SyncEntry: Equatable, Sendable {
    package var id: UUID
    /// When the entry was saved, on the device that saved it.
    package var savedAtMs: Int64
    /// The frame kind, such as "fact"; `nil` for an ordinary memory.
    package var kind: String?
    package var text: String
    package var metadata: [String: String]

    package init(
        id: UUID,
        savedAtMs: Int64,
        kind: String? = nil,
        text: String,
        metadata: [String: String] = [:]
    ) {
        self.id = id
        self.savedAtMs = savedAtMs
        self.kind = kind
        self.text = text
        self.metadata = metadata
    }

    /// Metadata naming the entries a derived entry (a fact) was read from, one ID per line.
    /// Anything after an ID, such as the range of its words, is ignored here.
    package static let sourcesKey = "wax.fact.sources"

    /// Forgetting the last of these forgets the entry.
    package var sources: [UUID] { Self.sources(in: metadata) }

    package static func sources(in metadata: [String: String]) -> [UUID] {
        (metadata[sourcesKey] ?? "").split(separator: "\n").compactMap { UUID(uuidString: String($0.prefix(36))) }
    }

    package func digest() throws -> Data {
        try Self.digest(
            id: id,
            savedAtMs: savedAtMs,
            kind: kind,
            textChecksum: SHA256Checksum.digest(Data(text.utf8)),
            metadata: metadata
        )
    }

    /// Identifies an entry's content from its text's SHA-256, which a frame already records, so
    /// a store can be compared without reading its texts.
    package static func digest(
        id: UUID,
        savedAtMs: Int64,
        kind: String?,
        textChecksum: Data,
        metadata: [String: String]
    ) throws -> Data {
        var encoder = BinaryEncoder()
        encoder.encodeFixedBytes(id.bytes)
        encoder.encode(savedAtMs)
        try encoder.encode(kind)
        encoder.encodeFixedBytes(textChecksum)
        var entries = Metadata(metadata)
        try entries.encode(to: &encoder)
        return SHA256Checksum.digest(encoder.data)
    }
}

/// Ends an entry without removing it. Its own record, even when another entry replaces the
/// target: the close must survive forgetting the replacement, on a device that never saw it.
package struct SyncClose: Equatable, Sendable {
    package var id: UUID
    package var target: UUID
    package var closedAtMs: Int64
    /// When a closed fact stopped being true, which can be long before anyone recorded it.
    package var validToMs: Int64?

    package init(id: UUID, target: UUID, closedAtMs: Int64, validToMs: Int64? = nil) {
        self.id = id
        self.target = target
        self.closedAtMs = closedAtMs
        self.validToMs = validToMs
    }
}

/// Cuts words out of an entry, for a person who forgets something a longer message said.
///
/// The cut bytes become spaces and the entry keeps its ID and length, so cuts made on different
/// devices combine in any order and the ranges other facts hold into the entry stay right.
package struct SyncRedaction: Hashable, Sendable {
    package var target: UUID
    /// UTF-8 bytes of the entry's text. A character it covers in part is cut whole.
    package var range: Range<Int>

    package init(target: UUID, range: Range<Int>) {
        self.target = target
        self.range = range
    }

    /// The same cut has the same ID on every device.
    package var id: UUID {
        var encoder = BinaryEncoder()
        encoder.encodeFixedBytes(Data("wax.redact.id.v1".utf8))
        encoder.encodeFixedBytes(target.bytes)
        encoder.encode(Int64(range.lowerBound))
        encoder.encode(Int64(range.upperBound))
        return UUID(hashing: encoder.data)
    }

    package static func applying(_ ranges: some Sequence<Range<Int>>, to text: String) -> String {
        var bytes = Array(text.utf8)
        for range in ranges {
            let range = range.clamped(to: 0..<bytes.count)
            guard !range.isEmpty else { continue }
            var lower = range.lowerBound
            var upper = range.upperBound
            while lower > 0, isContinuation(bytes[lower]) { lower -= 1 }
            while upper < bytes.count, isContinuation(bytes[upper]) { upper += 1 }
            for index in lower..<upper { bytes[index] = UInt8(ascii: " ") }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func isContinuation(_ byte: UInt8) -> Bool { byte & 0xC0 == 0x80 }
}

/// What devices exchange. Records can arrive in any order, more than once, and the merged
/// result is the same (see ``SyncState``).
package enum SyncRecord: Equatable, Sendable {
    case entry(SyncEntry)
    case close(SyncClose)
    case redact(SyncRedaction)
    /// The forgotten entry's ID and nothing else. Kept for good: it is what stops a device that
    /// was offline from bringing the entry back.
    case forget(UUID)
}

extension SyncRecord {
    package static let codecVersion: UInt8 = 1

    private enum Tag {
        static let entry: UInt8 = 1
        static let close: UInt8 = 2
        static let forget: UInt8 = 3
        static let redact: UInt8 = 4
    }

    /// Canonical bytes: equal records encode equally on every device.
    package func encoded() throws -> Data {
        var encoder = BinaryEncoder()
        encoder.encode(Self.codecVersion)
        switch self {
        case .entry(let entry):
            encoder.encode(Tag.entry)
            encoder.encodeFixedBytes(entry.id.bytes)
            encoder.encode(entry.savedAtMs)
            try encoder.encode(entry.kind)
            try encoder.encode(entry.text)
            var metadata = Metadata(entry.metadata)
            try metadata.encode(to: &encoder)
        case .close(let close):
            encoder.encode(Tag.close)
            encoder.encodeFixedBytes(close.id.bytes)
            encoder.encodeFixedBytes(close.target.bytes)
            encoder.encode(close.closedAtMs)
            encoder.encode(close.validToMs)
        case .redact(let redaction):
            encoder.encode(Tag.redact)
            encoder.encodeFixedBytes(redaction.target.bytes)
            encoder.encode(Int64(redaction.range.lowerBound))
            encoder.encode(Int64(redaction.range.upperBound))
        case .forget(let target):
            encoder.encode(Tag.forget)
            encoder.encodeFixedBytes(target.bytes)
        }
        return encoder.data
    }

    package init(encoded: Data) throws {
        var decoder = try BinaryDecoder(data: encoded)
        let version = try decoder.decode(UInt8.self)
        guard version == Self.codecVersion else {
            throw WaxError.decodingError(reason: "unsupported sync record version \(version)")
        }
        let tag = try decoder.decode(UInt8.self)
        switch tag {
        case Tag.entry:
            let id = try decoder.decodeUUID()
            let savedAtMs = try decoder.decode(Int64.self)
            let kind = try decoder.decodeOptional(String.self)
            let text = try decoder.decode(String.self)
            let metadata = try Metadata.decode(from: &decoder)
            self = .entry(SyncEntry(
                id: id,
                savedAtMs: savedAtMs,
                kind: kind,
                text: text,
                metadata: metadata.entries
            ))
        case Tag.close:
            self = .close(SyncClose(
                id: try decoder.decodeUUID(),
                target: try decoder.decodeUUID(),
                closedAtMs: try decoder.decode(Int64.self),
                validToMs: try decoder.decodeOptional(Int64.self)
            ))
        case Tag.redact:
            let target = try decoder.decodeUUID()
            let lower = try decoder.decode(Int64.self)
            let upper = try decoder.decode(Int64.self)
            guard lower >= 0, lower < upper, let lower = Int(exactly: lower), let upper = Int(exactly: upper) else {
                throw WaxError.decodingError(reason: "invalid redaction range \(lower)..<\(upper)")
            }
            self = .redact(SyncRedaction(target: target, range: lower..<upper))
        case Tag.forget:
            self = .forget(try decoder.decodeUUID())
        default:
            throw WaxError.decodingError(reason: "unknown sync record tag \(tag)")
        }
        try decoder.finalize()
    }
}

extension UUID {
    /// The 16 bytes, in RFC 9562 order.
    package var bytes: Data {
        withUnsafeBytes(of: uuid) { Data($0) }
    }

    package init?(bytes: Data) {
        guard bytes.count == 16 else { return nil }
        var value = zeroUUID
        withUnsafeMutableBytes(of: &value) { _ = bytes.copyBytes(to: $0) }
        self.init(uuid: value)
    }

    /// A version 8 (custom) UUID from the content's SHA-256.
    package init(hashing content: Data) {
        var bytes = SHA256Checksum.digest(content).prefix(16)
        bytes[6] = (bytes[6] & 0x0F) | 0x80
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        guard let id = UUID(bytes: bytes) else { preconditionFailure("a SHA-256 prefix is 16 bytes") }
        self = id
    }
}

private let zeroUUID: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)

extension BinaryDecoder {
    fileprivate mutating func decodeUUID() throws -> UUID {
        guard let id = UUID(bytes: try decodeFixedBytes(count: 16)) else {
            throw WaxError.decodingError(reason: "sync record id is not 16 bytes")
        }
        return id
    }
}
