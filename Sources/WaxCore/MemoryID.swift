import Foundation

/// Identifies one saved memory or fact, on every device that holds a copy of it.
///
/// Unlike a frame ID, which is a position in one store file, a `MemoryID` stays the same when
/// the memory is copied to another store.
public struct MemoryID: Hashable, Sendable {
    public let uuid: UUID

    public init(uuid: UUID) {
        self.uuid = uuid
    }

    /// A new ID (UUID version 7). IDs made later sort after earlier ones, as far as the
    /// clocks that made them agree.
    package init() {
        self.init(date: Date())
    }

    package init(date: Date) {
        var generator = SystemRandomNumberGenerator()
        self.init(date: date, using: &generator)
    }

    package init(date: Date, using generator: inout some RandomNumberGenerator) {
        let milliseconds = min(max(date.timeIntervalSince1970 * 1000, 0), Double(1 << 48 - 1))
        let whole = milliseconds.rounded(.down)
        // RFC 9562, section 6.2, method 3: the 12 bits after the version hold the fraction
        // of the millisecond, so IDs made within one millisecond still sort by time.
        let fraction = UInt64((milliseconds - whole) * 4096)
        self.init(
            high: UInt64(whole) << 16 | fraction,
            low: generator.next(),
            version: 7
        )
    }

    /// The ID of a memory saved without one: a hash (UUID version 8) of what the frame keeps
    /// unchanged for life. The frame number is left out, because copies of the memory in other
    /// stores have different ones. `checksum` counts only without a content hash in `metadata`:
    /// compaction drops the content of deleted and superseded frames, which changes it.
    ///
    /// Stores hold references to these IDs, so the result for a given input must never change.
    package init(derivedFromTimestampMs timestampMs: Int64, checksum: Data, metadata: [String: String]) {
        var bytes = Data("wax.memory-id.v1".utf8)
        func append(_ value: UInt64) {
            withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
        }
        func append(_ field: some Collection<UInt8>) {
            append(UInt64(field.count))
            bytes.append(contentsOf: field)
        }
        append(UInt64(bitPattern: timestampMs))
        if let contentHash = metadata[RememberDedupIndex.contentHashKey] {
            append(contentHash.utf8)
        } else {
            append(checksum)
        }
        append(UInt64(metadata.count))
        // Byte order: `String` comparison follows Unicode tables, which can change.
        for (key, value) in metadata.sorted(by: { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }) {
            append(key.utf8)
            append(value.utf8)
        }
        let digest = SHA256Checksum.digest(bytes)
        func word(at offset: Int) -> UInt64 {
            digest.dropFirst(offset).prefix(8).reduce(0) { $0 << 8 | UInt64($1) }
        }
        self.init(high: word(at: 0), low: word(at: 8), version: 8)
    }

    /// The ID stored with the frame, or the derived one when it has none.
    ///
    /// Pass a document frame. A chunk has no identity of its own: use its parent.
    package init(document frame: FrameMeta) {
        let metadata = frame.metadata?.entries ?? [:]
        if let stored = metadata[Self.metadataKey].flatMap(Self.init) {
            self = stored
        } else {
            self.init(derivedFromTimestampMs: frame.timestamp, checksum: frame.checksum, metadata: metadata)
        }
    }

    /// Frame metadata key of an ID assigned when the memory was saved.
    package static let metadataKey = "wax.id"

    /// The ID right after this one, for writers that need several in order within one instant.
    package var successor: MemoryID {
        var bytes = withUnsafeBytes(of: uuid.uuid, Array.init)
        // The random field after the variant bits. It starts at random, so in practice this
        // never carries past it.
        for index in (9..<16).reversed() {
            bytes[index] &+= 1
            if bytes[index] != 0 { break }
        }
        return MemoryID(uuid: bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) })
    }

    private init(high: UInt64, low: UInt64, version: UInt64) {
        let high = high & ~0xF000 | version << 12
        let low = low & ~(0b11 << 62) | 0b10 << 62
        func byte(_ value: UInt64, _ index: UInt64) -> UInt8 {
            UInt8(truncatingIfNeeded: value >> (56 - 8 * index))
        }
        uuid = UUID(uuid: (
            byte(high, 0), byte(high, 1), byte(high, 2), byte(high, 3),
            byte(high, 4), byte(high, 5), byte(high, 6), byte(high, 7),
            byte(low, 0), byte(low, 1), byte(low, 2), byte(low, 3),
            byte(low, 4), byte(low, 5), byte(low, 6), byte(low, 7)
        ))
    }
}

extension MemoryID: LosslessStringConvertible {
    public init?(_ description: String) {
        guard let uuid = UUID(uuidString: description) else { return nil }
        self.init(uuid: uuid)
    }

    /// Lowercase UUID text, the form stored in metadata.
    public var description: String { uuid.uuidString.lowercased() }
}

extension MemoryID: Comparable {
    public static func < (lhs: MemoryID, rhs: MemoryID) -> Bool {
        withUnsafeBytes(of: lhs.uuid.uuid) { left in
            withUnsafeBytes(of: rhs.uuid.uuid) { right in
                left.lexicographicallyPrecedes(right)
            }
        }
    }
}

extension MemoryID: Codable {
    public init(from decoder: any Decoder) throws {
        uuid = try decoder.singleValueContainer().decode(UUID.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(uuid)
    }
}
