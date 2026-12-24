import Foundation
import Testing
@testable import Wax
@testable import WaxBroker

/// `memory_list`: the local viewer browses every active durable memory with
/// its provenance, and stops showing one once it is forgotten.
private func withListBroker<T>(
    _ body: (AgentBrokerService) async throws -> T
) async throws -> T {
    let rootURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("wax-memory-list-\(UUID().uuidString)", isDirectory: true)
    let storeURL = rootURL.appendingPathComponent("memory.wax")
    let sessionRootURL = rootURL.appendingPathComponent("sessions", isDirectory: true)
    try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: rootURL) }

    var config = OrchestratorConfig.default
    config.enableVectorSearch = false
    config.enableTextSearch = true
    config.liveSetRewriteSchedule = .disabled

    let service = try await AgentBrokerService(
        storePath: storeURL.path,
        sessionRootPath: sessionRootURL.path,
        noEmbedder: true,
        embedderChoice: "auto",
        requireVector: false,
        orchestratorConfig: config
    )
    do {
        let result = try await body(service)
        try await service.close()
        return result
    } catch {
        try? await service.close()
        throw error
    }
}

@discardableResult
private func remember(
    _ service: AgentBrokerService,
    _ content: String,
    project: String,
    memoryType: String = "decision",
    host: String? = nil,
    files: String? = nil,
    createdAtMs: Int64,
    locked: Bool = false
) async throws -> String {
    var metadata: [String: AgentBrokerValue] = [
        MemoryMetadataKeys.createdAtMs: .string(String(createdAtMs)),
    ]
    if let host {
        metadata[AgentBrokerService.memoryListHostKey] = .string(host)
    }
    if let files {
        metadata[AgentBrokerService.memoryListFilesKey] = .string(files)
    }
    var arguments: [String: AgentBrokerValue] = [
        "content": .string(content),
        "memory_type": .string(memoryType),
        "durability": .string(locked ? "locked" : "durable"),
        "project": .string(project),
        "repo": .string(project),
        "metadata": .object(metadata),
    ]
    if locked {
        arguments["locked"] = .bool(true)
    }
    let response = await service.handle(.init(command: "remember", arguments: arguments))
    #expect(response.ok == true, "remember failed: \(response.error ?? "nil")")
    return try #require(response.payload?.objectValue?["memory_id"]?.stringValue)
}

private func list(
    _ service: AgentBrokerService,
    _ arguments: [String: AgentBrokerValue] = [:]
) async throws -> [String: AgentBrokerValue] {
    let response = await service.handle(.init(command: "memory_list", arguments: arguments))
    #expect(response.ok == true, "memory_list failed: \(response.error ?? "nil")")
    return try #require(response.payload?.objectValue)
}

private func memories(_ payload: [String: AgentBrokerValue]) -> [[String: AgentBrokerValue]] {
    (payload["memories"]?.arrayValue ?? []).compactMap(\.objectValue)
}

private func texts(_ payload: [String: AgentBrokerValue]) -> [String] {
    memories(payload).compactMap { $0["text"]?.stringValue }
}

struct BrokerMemoryListDecodeTests {
    @Test
    func decodesDefaultsAndTrimsFilters() throws {
        let command = try BrokerCommand.decode(
            command: "memory_list",
            arguments: ["query": .string("  auth "), "project": .string(""), "limit": .int(10)]
        )
        guard case .memoryList(let list) = command else {
            Issue.record("expected memory_list")
            return
        }
        #expect(list.query == "auth")
        #expect(list.project == nil)
        #expect(list.limit == 10)
        #expect(list.offset == 0)
    }

    @Test
    func rejectsOutOfRangePaging() {
        for arguments: [String: AgentBrokerValue] in [
            ["limit": .int(0)],
            ["limit": .int(Int64(BrokerCommand.MemoryList.maxLimit + 1))],
            ["offset": .int(-1)],
        ] {
            #expect(throws: (any Error).self) {
                _ = try BrokerCommand.decode(command: "memory_list", arguments: arguments)
            }
        }
    }

    @Test
    func isAControlCommandNotAnMCPTool() {
        #expect(BrokerCommandCatalog.canonicalCommand(for: "memory_list") == "memory_list")
        #expect(!BrokerCommandCatalog.isPublicCommand("memory_list"))
    }

    @Test
    func ageLabelsAreCoarse() {
        #expect(AgentBrokerService.memoryListAgeLabel(5_000) == "just now")
        #expect(AgentBrokerService.memoryListAgeLabel(5 * 60_000) == "5m ago")
        #expect(AgentBrokerService.memoryListAgeLabel(3 * 3_600_000) == "3h ago")
        #expect(AgentBrokerService.memoryListAgeLabel(4 * 86_400_000) == "4d ago")
        #expect(AgentBrokerService.memoryListAgeLabel(90 * 86_400_000) == "3mo ago")
        #expect(AgentBrokerService.memoryListAgeLabel(800 * 86_400_000) == "2y ago")
    }
}

struct BrokerMemoryListTests {
    @Test
    func listsNewestFirstWithProvenance() async throws {
        try await withListBroker { service in
            let nowMs = BrokerClock.nowMs()
            try await remember(service, "Use pnpm, not npm, in the web app", project: "web",
                               host: "claude-code", createdAtMs: nowMs - 3 * 86_400_000)
            try await remember(service, "Release builds sign with the CI key", project: "api",
                               memoryType: "constraint", host: "codex",
                               files: "scripts/release.sh\n.github/workflows/release.yml\n",
                               createdAtMs: nowMs - 60_000)
            try await remember(service, "Prefer small focused PRs", project: "web",
                               memoryType: "user_preference", createdAtMs: nowMs - 3_600_000)

            let payload = try await list(service)
            #expect(payload["total"] == .int(3))
            #expect(texts(payload) == [
                "Release builds sign with the CI key",
                "Prefer small focused PRs",
                "Use pnpm, not npm, in the web app",
            ])
            let first = try #require(memories(payload).first)
            #expect(first["host"] == .string("codex"))
            #expect(first["project"] == .string("api"))
            #expect(first["memory_type"] == .string("constraint"))
            #expect(first["age"] == .string("1m ago"))
            #expect(first["locked"] == .bool(false))
            #expect(first["files"] == .array([.string("scripts/release.sh"), .string(".github/workflows/release.yml")]))
            #expect(first["memory_id"]?.stringValue?.hasPrefix("durable:") == true)
            // A memory written without a host has no host field.
            #expect(memories(payload)[1]["host"] == nil)

            let facets = try #require(payload["facets"]?.objectValue)
            #expect(facets["projects"] == .array([.string("api"), .string("web")]))
            #expect(facets["hosts"] == .array([.string("claude-code"), .string("codex")]))
        }
    }

    @Test
    func filtersByTextProjectTypeAndHost() async throws {
        try await withListBroker { service in
            let nowMs = BrokerClock.nowMs()
            try await remember(service, "Auth tokens rotate weekly", project: "api",
                               host: "claude-code", createdAtMs: nowMs - 1_000)
            try await remember(service, "The AUTH service owns sessions", project: "web",
                               host: "cursor", createdAtMs: nowMs - 2_000)
            try await remember(service, "Deploys run on Fridays", project: "api",
                               memoryType: "constraint", host: "claude-code", createdAtMs: nowMs - 3_000)

            #expect(texts(try await list(service, ["query": .string("auth")])) == [
                "Auth tokens rotate weekly",
                "The AUTH service owns sessions",
            ])
            #expect(texts(try await list(service, ["project": .string("api")])).count == 2)
            #expect(texts(try await list(service, ["memory_type": .string("constraint")])) == [
                "Deploys run on Fridays",
            ])
            let byHost = try await list(service, ["host": .string("cursor")])
            #expect(texts(byHost) == ["The AUTH service owns sessions"])
            // Facets follow the metadata filters but not the text query.
            let queried = try await list(service, ["query": .string("fridays")])
            let facets = try #require(queried["facets"]?.objectValue)
            #expect(facets["hosts"] == .array([.string("claude-code"), .string("cursor")]))
        }
    }

    @Test
    func pagesWithLimitAndOffset() async throws {
        try await withListBroker { service in
            let nowMs = BrokerClock.nowMs()
            // Distinct texts so near-duplicate auto-supersede leaves all five active.
            let contents = [
                "Billing retries failed charges three times",
                "Search indexes rebuild nightly at 02:00",
                "Mobile builds target iOS 17 and later",
                "Feature flags live in the config service",
                "Logs ship to the observability cluster",
            ]
            for (index, content) in contents.enumerated() {
                try await remember(service, content, project: "p",
                                   createdAtMs: nowMs - Int64(index) * 1_000)
            }
            let page = try await list(service, ["limit": .int(2), "offset": .int(2)])
            #expect(page["total"] == .int(5))
            #expect(page["returned"] == .int(2))
            #expect(texts(page) == [contents[2], contents[3]])
        }
    }

    @Test
    func forgottenMemoryLeavesTheListAndLockedIsFlagged() async throws {
        try await withListBroker { service in
            let nowMs = BrokerClock.nowMs()
            let stale = try await remember(service, "The API listens on port 8080", project: "api",
                                           createdAtMs: nowMs - 2_000)
            let locked = try await remember(service, "Never commit secrets", project: "api",
                                            createdAtMs: nowMs - 1_000, locked: true)

            let before = try await list(service)
            #expect(memories(before).first?["locked"] == .bool(true))
            #expect(memories(before).first?["memory_id"] == .string(locked))

            let forget = await service.handle(.init(command: "forget", arguments: ["memory_id": .string(stale)]))
            #expect(forget.ok == true, "forget failed: \(forget.error ?? "nil")")
            let after = try await list(service)
            #expect(texts(after) == ["Never commit secrets"])

            let refused = await service.handle(.init(command: "forget", arguments: ["memory_id": .string(locked)]))
            #expect(refused.ok == false)
            #expect(try await list(service)["total"] == .int(1))
        }
    }
}
