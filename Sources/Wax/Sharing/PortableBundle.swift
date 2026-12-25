import Foundation
import WaxCore

/// One app's file in a shared folder: a Portable Memory bundle, MacPaw's open format for moving
/// memories between apps (https://github.com/MacPaw/portable-memory, format 1.2). A bundle is a
/// directory of JSON lines with a manifest of checksums and an Ed25519 signature.
///
/// Wax writes the `fact` records and tombstones of that format, and also reads `episode`
/// records, which other writers use for plain memories.
struct PortableBundle: Equatable, Sendable {
    struct Fact: Equatable, Sendable {
        /// As the bundle writes it: a UUID from Wax, anything from other writers.
        var id: String
        /// IDs of earlier versions, so that a forget of one of those reaches this one.
        var earlierIDs: [String] = []
        var text: String
        var key: String?
        var validFrom: Date
        var createdAt: Date
        /// Whether a person stated or corrected it, as far as its writer says.
        var isAsserted = false
    }

    struct Tombstone: Equatable, Hashable, Sendable {
        var targetID: String
        var deletedAt: Date
    }

    var appName: String
    var facts: [Fact]
    var tombstones: [Tombstone]

    static let fileExtension = "mem"
    static let formatVersion = "1.2.0"

    enum ReadError: Error, Equatable {
        /// A file is missing or does not match its checksum: still arriving, or damaged.
        case incomplete
        case unsupportedFormat
        case tooLarge
    }

    struct Contents: Sendable {
        var bundle: PortableBundle
        var writtenAt: Date
        /// Hex public key of the valid signature. `nil` when the bundle is not signed.
        var signer: String?
        /// Everything that says what is shared, for telling whether it changed.
        var files: [String: Data]
    }

    // MARK: Limits on what another app can make this one read

    static let maxFileBytes = 4 * 1024 * 1024
    static let maxFacts = 2_000
    static let maxTombstones = 40_000

    private static let factsPath = "items/fact.jsonl"
    private static let episodesPath = "items/episode.jsonl"
    private static let tombstonesPath = "audit/tombstones.jsonl"
    private static let checksumsPath = "CHECKSUMS"
    private static let manifestPath = "manifest.json"
    private static let signaturePath = "manifest.sig"
    static let writtenPaths = [factsPath, tombstonesPath, checksumsPath, manifestPath, signaturePath]

    // MARK: Writing

    /// The record files, without the manifest that lists them.
    func recordFiles() -> [String: Data] {
        var files: [String: Data] = [:]
        func add(_ path: String, _ lines: [String]) {
            guard !lines.isEmpty else { return }
            files[path] = Data((lines.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }.joined(separator: "\n") + "\n").utf8)
        }
        add(Self.factsPath, facts.map { CanonicalJSON.line(record(for: $0)) })
        add(Self.tombstonesPath, tombstones.map { CanonicalJSON.line(record(for: $0)) })
        return files
    }

    /// Every file of the bundle, in the order to write them: the manifest and its signature
    /// come last, so a reader that sees only some of them sees checksums that do not match.
    func files(writtenAt: Date, key: Data) throws -> [(path: String, data: Data)] {
        let records = recordFiles().sorted { $0.key < $1.key }
        let checksums = Data(records.map { "\(SHA256Checksum.digest($0.value).hexString)  \($0.key)\n" }.joined().utf8)
        var counts: [String: CanonicalJSON.Value] = [:]
        if !facts.isEmpty { counts["fact"] = .int(facts.count) }
        if !tombstones.isEmpty { counts["tombstone"] = .int(tombstones.count) }
        let manifest = Data(CanonicalJSON.line(.object([
            "format": .string(Self.formatVersion),
            "specURL": .string("https://github.com/MacPaw/portable-memory/blob/main/Spec/portable-memory-spec.md"),
            "generator": .string(appName),
            "conformanceLevel": .string("L0"),
            "createdAt": .string(Self.timestamp(writtenAt)),
            "exportMode": .string("full"),
            "schemaVersion": .int(1),
            "embeddingModel": .string(""),
            "embeddingDim": .int(0),
            "embeddingsIncluded": .bool(false),
            "capabilities": .array(["bitemporal", "tombstones", "signed"].map { .string($0) }),
            "counts": .object(counts),
            "files": .array(records.map { path, data in
                .object([
                    "path": .string(path),
                    "sha256": .string(SHA256Checksum.digest(data).hexString),
                    "bytes": .int(data.count),
                ])
            }),
            "bundleDigest": .string(SHA256Checksum.digest(checksums).hexString),
        ])).utf8)
        let signature = Data((try DetachedSignature.sign(manifest, key: key) + "\n").utf8)
        return records.map { ($0.key, $0.value) }
            + [(Self.checksumsPath, checksums), (Self.manifestPath, manifest), (Self.signaturePath, signature)]
    }

    private func record(for fact: Fact) -> CanonicalJSON.Value {
        var fields: [String: CanonicalJSON.Value] = [
            "id": .string(fact.id),
            // The message a fact came from is not shared, so nothing is named here.
            "episodeID": .string(""),
            "subject": .string("user"),
            "predicate": .string(fact.key ?? "note"),
            "object": .string(fact.text),
            "text": .string(fact.text),
            "tValidFrom": .string(Self.timestamp(fact.validFrom)),
            "createdAt": .string(Self.timestamp(fact.createdAt)),
            "confidence": .int(1),
            "importance": .int(1),
            "claimClass": .string(fact.isAsserted ? "asserted" : "inferred"),
            "assertedBy": .string(fact.isAsserted ? "user" : appName),
        ]
        if !fact.earlierIDs.isEmpty {
            fields["mergedFrom"] = .array(fact.earlierIDs.sorted().map { .string($0) })
        }
        return .object(fields)
    }

    private func record(for tombstone: Tombstone) -> CanonicalJSON.Value {
        .object([
            "id": .string("forget-\(tombstone.targetID)"),
            "op": .string("redact"),
            "targetKind": .string("fact"),
            "targetID": .string(tombstone.targetID),
            "deletedAt": .string(Self.timestamp(tombstone.deletedAt)),
            "actor": .string("user"),
            "derived": .object([
                "sentenceIDs": .array([]), "factIDs": .array([]), "edgeIDs": .array([]), "entityIDs": .array([]),
                "chunkIDs": .array([]), "embeddingCacheKeys": .array([]), "episodeLinkCount": .int(0),
            ]),
        ])
    }

    // MARK: Reading

    private struct Manifest: Decodable {
        struct File: Decodable {
            var path: String
            var sha256: String
            var bytes: Int
        }

        var format: String
        var generator: String
        var createdAt: String
        var files: [File]
    }

    private struct FactRecord: Decodable {
        var id: String
        var text: String
        var predicate: String?
        var tValidFrom: String?
        var tValidTo: String?
        var createdAt: String?
        var supersededBy: String?
        var prunedAt: String?
        var claimClass: String?
        var mergedFrom: [String]?
    }

    private struct EpisodeRecord: Decodable {
        var id: String
        var summary: String
        var eventTime: String?
        var ingestionTime: String?
        var expirationDate: String?
        var deletedAt: String?
        var claimClass: String?
        var mergedFrom: [String]?
    }

    private struct TombstoneRecord: Decodable {
        var targetID: String
        var deletedAt: String?
    }

    /// Reads a bundle that anyone may have written. `file` returns the bytes at a path inside
    /// the bundle, or `nil` when there is no plain file; it throws for one over the limit.
    static func read(now: Date = Date(), file: (String) throws -> Data?) throws -> Contents {
        guard let manifestData = try file(manifestPath) else { throw ReadError.incomplete }
        guard let manifest = try? JSONDecoder().decode(Manifest.self, from: manifestData) else {
            throw ReadError.incomplete
        }
        guard manifest.format.split(separator: ".").first == "1" else { throw ReadError.unsupportedFormat }

        var signer: String?
        var files: [String: Data] = [:]
        if let signature = try file(signaturePath) {
            signer = DetachedSignature.signer(of: manifestData, token: String(decoding: signature, as: UTF8.self))
            guard signer != nil else { throw ReadError.incomplete }
        }
        // Only these paths are ever opened, whatever the manifest lists.
        for path in [factsPath, episodesPath, tombstonesPath] {
            let listed = manifest.files.filter { $0.path == path }
            let data = try file(path)
            guard listed.count <= 1, (listed.first == nil) == (data == nil) else { throw ReadError.incomplete }
            guard let data, let listed = listed.first else { continue }
            guard data.count == listed.bytes, SHA256Checksum.digest(data).hexString == listed.sha256 else {
                throw ReadError.incomplete
            }
            files[path] = data
        }

        let tombstones = lines(TombstoneRecord.self, in: files[tombstonesPath]).map {
            Tombstone(targetID: normalized($0.targetID), deletedAt: $0.deletedAt.flatMap(date) ?? now)
        }
        let facts = lines(FactRecord.self, in: files[factsPath]).compactMap { record -> Fact? in
            guard record.supersededBy == nil, record.prunedAt == nil,
                  isAhead(record.tValidTo, of: now) else { return nil }
            let created = record.createdAt.flatMap(date) ?? now
            return Fact(
                id: normalized(record.id),
                earlierIDs: (record.mergedFrom ?? []).map(normalized),
                text: record.text,
                key: record.predicate.flatMap { $0 == "note" ? nil : $0 },
                validFrom: record.tValidFrom.flatMap(date) ?? created,
                createdAt: created,
                isAsserted: record.claimClass == "asserted"
            )
        } + lines(EpisodeRecord.self, in: files[episodesPath]).compactMap { record -> Fact? in
            guard record.deletedAt == nil, isAhead(record.expirationDate, of: now) else { return nil }
            let created = record.ingestionTime.flatMap(date) ?? now
            return Fact(
                id: normalized(record.id),
                earlierIDs: (record.mergedFrom ?? []).map(normalized),
                text: record.summary,
                validFrom: record.eventTime.flatMap(date) ?? created,
                createdAt: created,
                isAsserted: record.claimClass == "asserted"
            )
        }
        guard facts.count <= maxFacts, tombstones.count <= maxTombstones else { throw ReadError.tooLarge }
        return Contents(
            bundle: PortableBundle(appName: appName(from: manifest.generator), facts: facts, tombstones: tombstones),
            writtenAt: date(manifest.createdAt) ?? .distantPast,
            signer: signer,
            files: files
        )
    }

    /// The records that decode. One a newer writer changed does not hide the others.
    private static func lines<Record: Decodable>(_ type: Record.Type, in data: Data?) -> [Record] {
        (data ?? Data()).split(separator: UInt8(ascii: "\n")).compactMap {
            try? JSONDecoder().decode(type, from: Data($0))
        }
    }

    /// UUIDs may come in either case.
    private static func normalized(_ id: String) -> String {
        MemoryID(id)?.description ?? id
    }

    private static func isAhead(_ end: String?, of now: Date) -> Bool {
        guard let end = end.flatMap(date) else { return true }
        return end > now
    }

    /// The format suggests `name/version`.
    private static func appName(from generator: String) -> String {
        guard let slash = generator.lastIndex(of: "/"), slash > generator.startIndex else { return generator }
        return String(generator[..<slash])
    }

    // MARK: Times

    static func timestamp(_ date: Date) -> String {
        // Four-digit years only: the format has no others.
        let seconds = min(max(date.timeIntervalSince1970.rounded(.down), 0), 253_402_300_799)
        return Date(timeIntervalSince1970: seconds).formatted(.iso8601)
    }

    static func date(_ text: String) -> Date? {
        (try? Date(text, strategy: .iso8601)) ?? (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
    }
}
