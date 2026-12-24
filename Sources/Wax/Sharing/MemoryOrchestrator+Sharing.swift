import Foundation
import WaxCore

extension MemoryOrchestrator {
    /// What there is to share of an entry now.
    struct ShareableEntry: Sendable {
        enum State: Sendable, Equatable {
            case current
            /// Replaced by something that is not a correction of it, or no longer true.
            case outdated
            case forgotten
            /// This store has never had it, or has lost it.
            case unknown
        }

        var state: State
        /// Every version this store knows, by ID.
        var versionIDs: Set<MemoryID>
        /// The versions that are true now. More than one after corrections on two devices.
        var facts: [PortableBundle.Fact] = []
        var isKeptOnDevice = false
        /// A model saved it after reading another app's claim.
        var repeatsClaim = false
    }

    /// The text of a shared entry as other apps read it.
    package func sharedText(of id: MemoryID) async throws -> String? {
        try await shareableEntry(id).facts.first?.text
    }

    /// The default person's entry with this ID, and its versions.
    func shareableEntry(_ id: MemoryID) async throws -> ShareableEntry {
        guard let frame = await entryFrame(id) else {
            let isForgotten = await currentEntryIndex().forgottenIDs.contains(id)
            return ShareableEntry(state: isForgotten ? .forgotten : .unknown, versionIDs: [id])
        }
        guard frame.entryUser == nil, frame.role == .document else {
            return ShareableEntry(state: .unknown, versionIDs: [id])
        }
        let index = await currentEntryIndex()
        let versionIDs = index.versions(of: id)
        let versions = await entryVersions(of: id).filter { !index.forgottenIDs.contains(MemoryID(document: $0)) }
        guard !versions.isEmpty else { return ShareableEntry(state: .forgotten, versionIDs: versionIDs) }

        let nowMs = nowProvider()
        var entry = ShareableEntry(state: .outdated, versionIDs: versionIDs)
        entry.isKeptOnDevice = versions.contains(where: \.isDeviceOnly)
        entry.repeatsClaim = versions.contains {
            if case .repeats = SharedClaim.Mark(metadata: $0.metadata?.entries ?? [:]) { true } else { false }
        }
        let stored = Dictionary(
            try await storedFacts().filter { versionIDs.contains($0.id) }.map { ($0.id, $0) },
            uniquingKeysWith: { _, last in last }
        )
        for version in versions {
            let versionID = MemoryID(document: version)
            let earlier = versionIDs.subtracting([versionID]).map(\.description)
            if version.kind == EntryMetadata.factKind {
                guard let fact = stored[versionID], fact.isCurrent(atMs: nowMs) else { continue }
                entry.facts.append(.init(
                    id: versionID.description,
                    earlierIDs: earlier,
                    text: fact.statement,
                    key: fact.key,
                    validFrom: Date(timeIntervalSince1970: Double(fact.validFromMs) / 1000),
                    createdAt: Date(timeIntervalSince1970: Double(fact.learnedAtMs) / 1000),
                    isAsserted: fact.author == .person
                ))
            } else {
                guard version.isLive, index.closings[versionID] == nil else { continue }
                let text = try await storedText(of: version)
                let original = RelativeDateMetadata.originalText(text, metadata: version.metadata?.entries ?? [:]) ?? text
                let savedAt = Date(timeIntervalSince1970: Double(
                    version.milliseconds(MemoryMetadataKeys.createdAtMs) ?? version.timestamp
                ) / 1000)
                entry.facts.append(.init(
                    id: versionID.description,
                    earlierIDs: earlier,
                    text: index.redactedRanges[versionID] == nil ? original : EntryText.closingGaps(in: original),
                    validFrom: savedAt,
                    createdAt: savedAt
                ))
            }
        }
        if !entry.facts.isEmpty { entry.state = .current }
        return entry
    }

    /// Keys of the default person's current facts, as ``EntryMetadata/comparableKey(_:)`` gives them.
    func currentFactKeys() async throws -> Set<String> {
        let nowMs = nowProvider()
        return Set(try await storedFacts().filter { $0.user == nil && $0.isCurrent(atMs: nowMs) }.compactMap(\.comparableKey))
    }

    /// How close each text is to the query by meaning, or `nil` without a ready embedder.
    func similarities(of texts: [String], to query: String) async -> [Float]? {
        guard config.enableVectorSearch, let embedder = readyEmbedderSnapshot, !texts.isEmpty else { return nil }
        do {
            let target = try await Self.embedOne(
                query, attached: embedder, cache: embeddingCache, timeout: .seconds(2), isQuery: true
            )
            var scores: [Float] = []
            for text in texts {
                let vector = try await Self.embedOne(text, attached: embedder, cache: embeddingCache, timeout: .seconds(2))
                scores.append(Self.cosine(target, vector))
            }
            return scores
        } catch {
            WaxDiagnostics.logSwallowed(
                error,
                context: "embedding facts from other apps",
                fallback: "they are matched by their words"
            )
            return nil
        }
    }

    private static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count else { return 0 }
        var dot: Float = 0, aa: Float = 0, bb: Float = 0
        for index in a.indices {
            dot += a[index] * b[index]
            aa += a[index] * a[index]
            bb += b[index] * b[index]
        }
        return aa > 0 && bb > 0 ? dot / (aa * bb).squareRoot() : 0
    }
}
