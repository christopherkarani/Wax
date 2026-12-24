import Foundation
import Wax
import WaxCore

/// `memory_list`: the read side of the local memory viewer.
///
/// Recall ranks memories for one question. A person auditing what their agents
/// share needs the opposite: every active durable memory, newest first, with
/// enough provenance (host, project, kind, age) to decide what to retire.
extension AgentBrokerService {
    /// Memory text past this many characters is cut in the listing.
    static let memoryListMaxTextCharacters = 4000
    /// Provenance keys stamped by remember (`wax.host`) and file-aware
    /// remember (`wax.files`, one repo-relative path per line).
    static let memoryListHostKey = "wax.host"
    static let memoryListFilesKey = "wax.files"
    static let memoryListMaxFiles = 20

    func memoryList(_ command: BrokerCommand.MemoryList) async throws -> AgentBrokerValue {
        try await longTermMemory.flush()
        let nowMs = BrokerClock.nowMs()
        let documents = try await longTermMemory.corpusSourceDocuments(matchingMetadata: { metadata in
            Self.memoryListMetadataMatches(metadata, command: command)
        })

        // Facets come from the unfiltered-by-query set so the viewer's filter
        // menus do not shrink as the person types.
        var projects = Set<String>()
        var memoryTypes = Set<String>()
        var hosts = Set<String>()
        for document in documents {
            if let project = document.metadata[MemoryMetadataKeys.project], !project.isEmpty { projects.insert(project) }
            if let type = document.metadata[MemoryMetadataKeys.type], !type.isEmpty { memoryTypes.insert(type) }
            if let host = document.metadata[Self.memoryListHostKey], !host.isEmpty { hosts.insert(host) }
        }

        let matching = documents
            .filter { Self.memoryListTextMatches($0.text, query: command.query) }
            .sorted { lhs, rhs in
                let lhsCreated = Self.memoryListCreatedAtMs(lhs)
                let rhsCreated = Self.memoryListCreatedAtMs(rhs)
                if lhsCreated != rhsCreated { return lhsCreated > rhsCreated }
                return lhs.frameId > rhs.frameId
            }

        let page = matching.dropFirst(command.offset).prefix(command.limit)
        let items: [AgentBrokerValue] = page.map { document in
            Self.memoryListItem(document, nowMs: nowMs)
        }

        return .object([
            "status": .string("ok"),
            "total": .int(Int64(matching.count)),
            "offset": .int(Int64(command.offset)),
            "limit": .int(Int64(command.limit)),
            "returned": .int(Int64(items.count)),
            "memories": .array(items),
            "facets": .object([
                "projects": .array(projects.sorted().map(AgentBrokerValue.string)),
                "memory_types": .array(memoryTypes.sorted().map(AgentBrokerValue.string)),
                "hosts": .array(hosts.sorted().map(AgentBrokerValue.string)),
            ]),
        ])
    }

    static func memoryListMetadataMatches(
        _ metadata: [String: String],
        command: BrokerCommand.MemoryList
    ) -> Bool {
        if let project = command.project, metadata[MemoryMetadataKeys.project] != project { return false }
        if let type = command.memoryType, metadata[MemoryMetadataKeys.type] != type { return false }
        if let host = command.host, metadata[memoryListHostKey] != host { return false }
        return true
    }

    static func memoryListTextMatches(_ text: String, query: String?) -> Bool {
        guard let query, !query.isEmpty else { return true }
        return text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }

    /// Prefers the write-time stamp; frames imported or written before it
    /// existed fall back to the frame timestamp.
    static func memoryListCreatedAtMs(_ document: MemoryOrchestrator.CorpusSourceDocument) -> Int64 {
        document.metadata[MemoryMetadataKeys.createdAtMs].flatMap(Int64.init) ?? document.timestampMs
    }

    static func memoryListItem(
        _ document: MemoryOrchestrator.CorpusSourceDocument,
        nowMs: Int64
    ) -> AgentBrokerValue {
        let metadata = document.metadata
        let createdAtMs = memoryListCreatedAtMs(document)
        let ageMs = TimestampAge.elapsedMs(since: createdAtMs, nowMs: nowMs)
        let truncated = document.text.count > memoryListMaxTextCharacters
        let text = truncated ? String(document.text.prefix(memoryListMaxTextCharacters)) : document.text
        let locked = metadata[MemoryMetadataKeys.durability] == MemoryDurability.locked.rawValue

        var object: [String: AgentBrokerValue] = [
            "memory_id": .string(BrokerMemoryID.durable(frameID: document.frameId).wire),
            "frame_id": .from(document.frameId),
            "text": .string(text),
            "text_truncated": .bool(truncated),
            "created_at_ms": .int(createdAtMs),
            "age_ms": .int(ageMs),
            "age": .string(memoryListAgeLabel(ageMs)),
            "locked": .bool(locked),
        ]
        let optionalFields: [(String, String)] = [
            ("memory_type", MemoryMetadataKeys.type),
            ("durability", MemoryMetadataKeys.durability),
            ("project", MemoryMetadataKeys.project),
            ("repo", MemoryMetadataKeys.repo),
            ("host", memoryListHostKey),
            ("git_branch", MemoryMetadataKeys.gitBranch),
            ("checkout_status", MemoryMetadataKeys.checkoutStatus),
            ("source_kind", MemoryMetadataKeys.sourceKind),
        ]
        for (field, key) in optionalFields {
            if let value = metadata[key], !value.isEmpty {
                object[field] = .string(value)
            }
        }
        let files = (metadata[memoryListFilesKey] ?? "")
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        if !files.isEmpty {
            object["files"] = .array(files.prefix(memoryListMaxFiles).map(AgentBrokerValue.string))
        }
        return .object(object)
    }

    /// Coarse "3d ago" style label; the viewer shows it next to the exact date.
    static func memoryListAgeLabel(_ ageMs: Int64) -> String {
        let seconds = ageMs / 1000
        switch seconds {
        case ..<60: return "just now"
        case ..<3600: return "\(seconds / 60)m ago"
        case ..<86_400: return "\(seconds / 3600)h ago"
        case ..<(86_400 * 60): return "\(seconds / 86_400)d ago"
        case ..<(86_400 * 730): return "\(seconds / (86_400 * 30))mo ago"
        default: return "\(seconds / (86_400 * 365))y ago"
        }
    }
}
