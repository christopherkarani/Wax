import Foundation
import WaxCore

/// Metadata keys and frame kinds of facts, corrections, users and forgetting.
///
/// A fact is a searchable document frame of kind ``factKind``. Frames never change once
/// written, so every later change is a record: a small system frame that names its target by
/// ``MemoryID``. Records mean the same in every copy of the store, which frame numbers and
/// frame statuses do not. Other devices read this format: add keys, never change one.
package enum EntryMetadata {
    // MARK: Kinds

    package static let factKind = "fact"
    /// The target stopped being true, or was replaced. Holds ``target``, and for a fact
    /// ``validTo``.
    package static let closeKind = "wax.close"
    /// The target was forgotten. Holds ``target`` and nothing that says what it was.
    package static let forgetKind = "wax.forget"
    /// Words of the target were removed with a fact that quoted them. Holds ``target`` and
    /// ``redactedRange``. The target keeps its ID and length: the cut bytes are spaces, so
    /// ranges into it stay valid and cuts made on two devices combine in any order.
    package static let redactKind = "wax.redact"
    /// The latest progress a writer saved, under ``progressName``. Never leaves the device.
    package static let progressKind = "wax.progress"

    // MARK: Any entry

    /// Whose entry it is. Missing for the default person.
    package static let user = "wax.user"
    /// "true" on entries, and records about them, that must not leave the device.
    package static let deviceOnly = "wax.device_only"
    /// The version this one corrects.
    package static let replaces = "wax.replaces"
    /// `start-end`: UTF-8 bytes of the target's text as saved.
    package static let redactedRange = "wax.redact.range"
    /// On a memory stored again after cuts: the ranges that are blank in its text, as
    /// `start-end,start-end`.
    package static let redactionsApplied = "wax.redact.applied"
    package static let target = "wax.target"
    package static let progressName = "wax.progress.name"

    // MARK: Facts

    package static let factKey = "wax.fact.key"
    package static let validFrom = "wax.fact.valid_from_ms"
    package static let validTo = "wax.fact.valid_to_ms"
    package static let learnedAt = "wax.fact.learned_at_ms"
    /// The code that wrote the fact: ``appWriter``, or a name of its own.
    package static let writer = "wax.fact.writer"
    /// ``FactAuthor``: who decided what the fact says.
    package static let author = "wax.fact.author"
    /// The fact this one took over from because the world changed.
    package static let factReplaces = "wax.fact.replaces"
    /// One ``FactSourceReference`` per line.
    package static let sources = "wax.fact.sources"

    package static let appWriter = "app"

    /// Fact keys are compared without case and surrounding space.
    package static func comparableKey(_ key: String) -> String {
        key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

package enum FactAuthor: String, Sendable {
    case person
    case model
}

/// The memory a fact came from, and where its words are in that memory's stored text.
package struct FactSourceReference: Hashable, Sendable {
    package var id: MemoryID
    /// UTF-8 bytes. `nil` when the fact came from the memory as a whole.
    package var range: Range<Int>?

    package init(id: MemoryID, range: Range<Int>? = nil) {
        self.id = id
        self.range = range
    }

    /// `ID` or `ID:start-end`.
    package var encoded: String {
        guard let range else { return id.description }
        return "\(id):\(ByteRange.encode(range))"
    }

    package init?(encoded: some StringProtocol) {
        let parts = encoded.split(separator: ":", maxSplits: 1)
        guard let id = parts.first.flatMap({ MemoryID(String($0)) }) else { return nil }
        self.init(id: id, range: parts.count > 1 ? ByteRange.decode(parts[1]) : nil)
    }

    package static func decodeList(_ text: String?) -> [FactSourceReference] {
        (text ?? "").split(separator: "\n").compactMap { FactSourceReference(encoded: $0) }
    }
}

/// `start-end`: a byte range as stored in metadata.
package enum ByteRange {
    package static func encode(_ range: Range<Int>) -> String {
        "\(range.lowerBound)-\(range.upperBound)"
    }

    package static func encodeList(_ ranges: [Range<Int>]) -> String {
        ranges.map(encode).joined(separator: ",")
    }

    package static func decodeList(_ text: String?) -> [Range<Int>] {
        (text ?? "").split(separator: ",").compactMap(decode)
    }

    package static func decode(_ text: some StringProtocol) -> Range<Int>? {
        let ends = text.split(separator: "-")
        guard ends.count == 2, let start = Int(ends[0]), let end = Int(ends[1]),
              start >= 0, start < end else { return nil }
        return start..<end
    }
}

extension FrameMeta {
    package func entry(_ key: String) -> String? {
        metadata?.entries[key]
    }

    func milliseconds(_ key: String) -> Int64? {
        entry(key).flatMap(Int64.init)
    }

    /// Whose frame it is; `nil` for the default person.
    package var entryUser: String? {
        entry(EntryMetadata.user).flatMap { $0.isEmpty ? nil : $0 }
    }

    package var isDeviceOnly: Bool {
        entry(EntryMetadata.deviceOnly) == "true"
    }

    /// Whether the frame is a memory or fact in its own right, and not a part of one or
    /// Wax's bookkeeping.
    package var isEntryRoot: Bool {
        role != .system && role != .chunk && parentId == nil
    }

    var isLive: Bool {
        status == .active && supersededBy == nil
    }
}
