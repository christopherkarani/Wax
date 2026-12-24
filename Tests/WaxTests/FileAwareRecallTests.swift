import Foundation
import Testing
@testable import Wax
@testable import WaxBroker

@Suite
struct MemoryFileTagsTests {
    @Test
    func normalizeRelativizesUnderRepoRootAndCleansSeparators() {
        #expect(MemoryFileTags.normalize("/Users/me/wax/Sources/Foo.swift", repoRoot: "/Users/me/wax") == "Sources/Foo.swift")
        #expect(MemoryFileTags.normalize("/Users/me/wax/Sources/Foo.swift", repoRoot: "/Users/me/wax/") == "Sources/Foo.swift")
        #expect(MemoryFileTags.normalize("file:///Users/me/wax//Sources/Foo.swift", repoRoot: "/Users/me/wax") == "Sources/Foo.swift")
        #expect(MemoryFileTags.normalize("./Sources/Foo.swift", repoRoot: nil) == "Sources/Foo.swift")
        #expect(MemoryFileTags.normalize("/elsewhere/Foo.swift", repoRoot: "/Users/me/wax") == "/elsewhere/Foo.swift")
        #expect(MemoryFileTags.normalize("Sources/", repoRoot: nil) == "Sources")
        #expect(MemoryFileTags.normalize("  ", repoRoot: nil) == nil)
        #expect(MemoryFileTags.normalize("/Users/me/wax", repoRoot: "/Users/me/wax") == nil)
        #expect(MemoryFileTags.normalize("a\nb", repoRoot: nil) == nil)
    }

    @Test
    func normalizeListDedupesAndCaps() {
        let many = (0..<40).map { "Sources/File\($0).swift" }
        let paths = MemoryFileTags.normalize(["a.swift", "./a.swift"] + many, repoRoot: nil)
        #expect(paths.first == "a.swift")
        #expect(paths.count == MemoryFileTags.maxPaths)
        #expect(Set(paths).count == paths.count)
    }

    @Test
    func encodeDecodeRoundTrips() {
        let encoded = MemoryFileTags.encode(["Sources/A.swift", "README.md"])
        #expect(encoded == "Sources/A.swift\nREADME.md")
        #expect(MemoryFileTags.decode([MemoryMetadataKeys.files: encoded ?? ""]) == ["Sources/A.swift", "README.md"])
        #expect(MemoryFileTags.encode([]) == nil)
        #expect(MemoryFileTags.decode([:]).isEmpty)
    }

    @Test
    func matchesAtPathComponentBoundaryOnly() {
        #expect(MemoryFileTags.matches(tagged: "Sources/Foo.swift", path: "Sources/Foo.swift"))
        #expect(MemoryFileTags.matches(tagged: "Sources/Foo.swift", path: "/Users/me/wax/Sources/Foo.swift"))
        #expect(MemoryFileTags.matches(tagged: "/Users/me/wax/Sources/Foo.swift", path: "Sources/Foo.swift"))
        #expect(!MemoryFileTags.matches(tagged: "Sources/Foo.swift", path: "Sources/MyFoo.swift"))
        #expect(!MemoryFileTags.matches(tagged: "Foo.swift", path: "Sources/Foo.swift.bak"))
    }

    @Test
    func hostLabelCanonicalizesKnownClients() {
        #expect(MemoryHostLabel.normalize("claude-code") == "claude-code")
        #expect(MemoryHostLabel.normalize("Claude Code") == "claude-code")
        #expect(MemoryHostLabel.normalize("codex-mcp-client") == "codex")
        #expect(MemoryHostLabel.normalize("cursor-vscode") == "cursor")
        #expect(MemoryHostLabel.normalize("My Agent/2") == "my-agent-2")
        #expect(MemoryHostLabel.normalize(MCPClientIdentity.syntheticRecoveryName) == nil)
        #expect(MemoryHostLabel.normalize("  ") == nil)
        #expect(MemoryHostLabel.normalize(nil) == nil)
        #expect((MemoryHostLabel.normalize(String(repeating: "a", count: 200)) ?? "").count == MemoryHostLabel.maxBytes)
    }

    @Test
    func ageIsCompact() {
        let day: Int64 = 86_400_000
        let now: Int64 = 1_000 * day
        #expect(MemoryHostLabel.age(createdAtMs: now - 1, nowMs: now) == "today")
        #expect(MemoryHostLabel.age(createdAtMs: now - 3 * day, nowMs: now) == "3d")
        #expect(MemoryHostLabel.age(createdAtMs: now - 21 * day, nowMs: now) == "3w")
        #expect(MemoryHostLabel.age(createdAtMs: now - 120 * day, nowMs: now) == "4mo")
        #expect(MemoryHostLabel.age(createdAtMs: now - 800 * day, nowMs: now) == "2y")
        #expect(MemoryHostLabel.age(createdAtMs: 0, nowMs: now) == nil)
    }

    @Test
    func indexLineCarriesIdTypeAgeHostAndSummary() {
        let day: Int64 = 86_400_000
        let hit = LayeredRecall.Hit(
            id: .durable(frameID: 42),
            score: 0.5,
            text: "Use the canonical store path for the broker socket key.",
            preview: "",
            metadata: [
                MemoryMetadataKeys.type: MemoryType.decision.rawValue,
                MemoryMetadataKeys.host: "claude-code",
            ],
            explanations: [],
            timestampMs: 10 * day
        )
        let line = RecallPresent.indexLine(hit, nowMs: 13 * day)
        #expect(line == "durable:42 · decision · 3d · claude-code · Use the canonical store path for the broker socket key.")
        let summary = RecallPresent.summaryLine(index: 1, hit: hit, nowMs: 13 * day)
        #expect(summary.hasSuffix("· 3d · claude-code"))
        let rendered = RecallPresent.renderIndexHit(hit, nowMs: 13 * day).objectValue
        #expect(rendered?["id"]?.stringValue == "durable:42")
        #expect(rendered?["text"] == nil)
    }

    @Test
    func compactHitObjectShowsHostAndFiles() {
        let object = RecallPresent.compactHitObject(
            id: "durable:1",
            text: "t",
            preview: nil,
            metadata: [
                MemoryMetadataKeys.host: "codex",
                MemoryMetadataKeys.files: "Sources/A.swift\nSources/B.swift",
            ],
            score: 0,
            createdAtMs: 0,
            nowMs: 0
        )
        #expect(object["host"]?.stringValue == "codex")
        #expect(object["files"]?.arrayValue?.compactMap(\.stringValue) == ["Sources/A.swift", "Sources/B.swift"])
    }
}

@Suite
struct FileAwareRecallDecodeTests {
    @Test
    func recallWithIDsDecodesToFetch() throws {
        let command = try BrokerCommand.decode(
            command: "recall",
            arguments: ["ids": .array([.string("durable:7"), .string("durable:7"), .string("durable:9")])]
        )
        #expect(command == .recallByIDs(.init(ids: [.durable(frameID: 7), .durable(frameID: 9)])))
    }

    @Test
    func recallWithFileDecodesToFileLookup() throws {
        let command = try BrokerCommand.decode(
            command: "recall",
            arguments: ["file": .string("Sources/Foo.swift"), "format": .string("index"), "limit": .int(3)]
        )
        guard case .recallByFile(let lookup) = command else {
            Issue.record("expected recallByFile, got \(command)")
            return
        }
        #expect(lookup.path == "Sources/Foo.swift")
        #expect(lookup.limit == 3)
        #expect(lookup.format == .index)
        #expect(lookup.scope == .project)
    }

    @Test
    func recallStillRequiresQueryWithoutIDsOrFile() {
        #expect(throws: BrokerValidationError.self) {
            _ = try BrokerCommand.decode(command: "recall", arguments: [:])
        }
        #expect(throws: BrokerValidationError.self) {
            _ = try BrokerCommand.decode(command: "recall", arguments: ["ids": .array([])])
        }
        #expect(throws: BrokerValidationError.self) {
            _ = try BrokerCommand.decode(command: "recall", arguments: ["ids": .array([.string("nope")])])
        }
        #expect(throws: BrokerValidationError.self) {
            _ = try BrokerCommand.decode(
                command: "recall",
                arguments: ["query": .string("x"), "format": .string("tiny")]
            )
        }
        #expect(throws: BrokerValidationError.self) {
            _ = try BrokerCommand.decode(
                command: "recall",
                arguments: ["file": .string("a.swift"), "limit": .int(50)]
            )
        }
    }

    @Test
    func recallIDsCapIsAdvertisedAndCoversTheLargestRecall() throws {
        #expect(BrokerLimits.maxRecallFetchIDs >= BrokerLimits.maxRecallLimit)
        let atCap = (1...BrokerLimits.maxRecallFetchIDs).map { AgentBrokerValue.string("durable:\($0)") }
        let command = try BrokerCommand.decode(command: "recall", arguments: ["ids": .array(atCap)])
        guard case .recallByIDs(let fetch) = command else {
            Issue.record("expected recallByIDs, got \(command)")
            return
        }
        #expect(fetch.ids.count == BrokerLimits.maxRecallFetchIDs)
        #expect(throws: BrokerValidationError.self) {
            _ = try BrokerCommand.decode(
                command: "recall",
                arguments: ["ids": .array(atCap + [.string("durable:999999")])]
            )
        }

        let entry = try #require(BrokerCommandCatalog.entry(for: "recall"))
        let ids = try #require(entry.arguments.first { $0.name == "ids" })
        #expect(ids.maxItems == BrokerLimits.maxRecallFetchIDs)
        #expect(ids.description?.contains("Up to \(BrokerLimits.maxRecallFetchIDs)") == true)
        let fragment = BrokerCommandCatalog.schemaFragment(for: ids).objectValue
        #expect(fragment?["maxItems"]?.intValue == Int64(BrokerLimits.maxRecallFetchIDs))
    }

    @Test
    func rememberDecodesFilesAndNormalizedHost() throws {
        let command = try BrokerCommand.decode(
            command: "remember",
            arguments: [
                "content": .string("The broker socket is keyed on one store path."),
                "files": .array([.string("Sources/Wax/Broker/AgentBrokerClient.swift")]),
                "host": .string("Claude Code"),
            ]
        )
        guard case .remember(let remember) = command else {
            Issue.record("expected remember")
            return
        }
        #expect(remember.files == ["Sources/Wax/Broker/AgentBrokerClient.swift"])
        #expect(remember.host == "claude-code")
    }

    @Test
    func recallSchemaNoLongerRequiresQuery() throws {
        let entry = try #require(BrokerCommandCatalog.entry(for: "recall"))
        #expect(entry.requiredArgumentNames.isEmpty)
        let names = Set(entry.arguments.map(\.name))
        #expect(names.isSuperset(of: ["query", "format", "ids", "file"]))
        let remember = try #require(BrokerCommandCatalog.entry(for: "remember"))
        #expect(Set(remember.arguments.map(\.name)).isSuperset(of: ["files", "host"]))
        #expect(BrokerCommandCatalog.Profile.daily.toolNames.contains("memory_get") == false)
    }
}

@Suite
struct FileAwareRecallBrokerTests {
    @Test
    func fileTaggedMemoriesComeBackForTheFileWithProvenance() async throws {
        let project = "file-recall-\(UUID().uuidString.prefix(8))"
        try await withFileRecallBroker { service in
            let tagged = await service.handle(.init(
                command: "remember",
                arguments: [
                    "content": .string("AgentBrokerClient keys the socket on the canonical store path before creation."),
                    "memory_type": .string("fact"),
                    "project": .string(project),
                    "repo": .string(project),
                    "files": .array([.string("Sources/Wax/Broker/AgentBrokerClient.swift")]),
                    "host": .string("claude-code"),
                ]
            ))
            #expect(tagged.ok == true, "remember tagged failed: \(tagged.error ?? "nil")")
            let taggedID = try #require(tagged.payload?.objectValue?["memory_id"]?.stringValue)

            let other = await service.handle(.init(
                command: "remember",
                arguments: [
                    "content": .string("Release notes are generated from merged pull request titles."),
                    "memory_type": .string("fact"),
                    "project": .string(project),
                    "repo": .string(project),
                    "files": .array([.string("CHANGELOG.md")]),
                ]
            ))
            #expect(other.ok == true, "remember other failed: \(other.error ?? "nil")")

            let foreign = await service.handle(.init(
                command: "remember",
                arguments: [
                    "content": .string("A different project also touches a client file with the same name."),
                    "memory_type": .string("fact"),
                    "project": .string(project + "-other"),
                    "repo": .string(project + "-other"),
                    "files": .array([.string("Sources/Wax/Broker/AgentBrokerClient.swift")]),
                ]
            ))
            #expect(foreign.ok == true, "remember foreign failed: \(foreign.error ?? "nil")")

            let byFile = await service.handle(.init(
                command: "recall",
                arguments: [
                    "file": .string("/Users/someone/\(project)/Sources/Wax/Broker/AgentBrokerClient.swift"),
                    "project": .string(project),
                    "repo": .string(project),
                    "format": .string("index"),
                ]
            ))
            #expect(byFile.ok == true, "recall(file:) failed: \(byFile.error ?? "nil")")
            let payload = try #require(byFile.payload?.objectValue)
            let results = payload["results"]?.arrayValue ?? []
            #expect(results.count == 1)
            let row = try #require(results.first?.objectValue)
            #expect(row["id"]?.stringValue == taggedID)
            let line = try #require(row["line"]?.stringValue)
            #expect(line.hasPrefix("\(taggedID) · fact · today · claude-code · "))
            #expect(line.contains("AgentBrokerClient"))
            #expect(row["text"] == nil)

            let fetched = await service.handle(.init(
                command: "recall",
                arguments: ["ids": .array([.string(taggedID), .string("durable:999999")])]
            ))
            #expect(fetched.ok == true, "recall(ids:) failed: \(fetched.error ?? "nil")")
            let fetchedPayload = try #require(fetched.payload?.objectValue)
            let fetchedRows = fetchedPayload["results"]?.arrayValue ?? []
            #expect(fetchedRows.count == 1)
            #expect(fetchedRows.first?.objectValue?["text"]?.stringValue?.contains("canonical store path") == true)
            #expect(fetchedRows.first?.objectValue?["host"]?.stringValue == "claude-code")
            #expect(fetchedPayload["missing"]?.arrayValue?.compactMap(\.stringValue) == ["durable:999999"])
        }
    }

    @Test
    func fetchByIDReturnsSupersededMemoriesMarked() async throws {
        let project = "fetch-superseded-\(UUID().uuidString.prefix(8))"
        try await withFileRecallBroker { service in
            func remember(_ content: String, supersedes: String? = nil) async throws -> String {
                var arguments: [String: AgentBrokerValue] = [
                    "content": .string(content),
                    "memory_type": .string("fact"),
                    "project": .string(project),
                    "repo": .string(project),
                ]
                if let supersedes { arguments["supersedes"] = .string(supersedes) }
                let response = await service.handle(.init(command: "remember", arguments: arguments))
                #expect(response.ok == true, "remember failed: \(response.error ?? "nil")")
                return try #require(response.payload?.objectValue?["memory_id"]?.stringValue)
            }
            let oldID = try await remember("Saoirse is the Q3 release manager.")
            let newID = try await remember("Correction: Malik is the Q3 release manager.", supersedes: oldID)

            let fetched = await service.handle(.init(
                command: "recall",
                arguments: ["ids": .array([.string(oldID), .string(newID)])]
            ))
            #expect(fetched.ok == true, "recall(ids:) failed: \(fetched.error ?? "nil")")
            let payload = try #require(fetched.payload?.objectValue)
            let rows = (payload["results"]?.arrayValue ?? []).compactMap(\.objectValue)
            #expect(rows.count == 2)
            #expect(payload["missing"] == nil)
            let old = try #require(rows.first { $0["id"]?.stringValue == oldID })
            #expect(old["text"]?.stringValue?.contains("Saoirse") == true)
            #expect(old["superseded_by"]?.stringValue == newID)
            let new = try #require(rows.first { $0["id"]?.stringValue == newID })
            #expect(new["superseded_by"] == nil)
        }
    }

    @Test
    func recallOutsideAGitRepoSearchesEveryProjectAndSaysSo() async throws {
        let project = "no-git-\(UUID().uuidString.prefix(8))"
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-no-git-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await withFileRecallBroker { service in
            let write = await service.handle(.init(
                command: "remember",
                arguments: [
                    "content": .string("The PLUM-KESTREL-4471 codename belongs to the Halvorsen bakery robot."),
                    "memory_type": .string("fact"),
                    "project": .string(project),
                    "repo": .string(project),
                ]
            ))
            #expect(write.ok == true, "remember failed: \(write.error ?? "nil")")

            let recall = await service.handle(.init(
                command: "recall",
                arguments: [
                    "query": .string("Halvorsen bakery robot codename"),
                    "mode": .string("text"),
                    "cwd": .string(folder.path),
                ]
            ))
            #expect(recall.ok == true, "recall failed: \(recall.error ?? "nil")")
            let payload = try #require(recall.payload?.objectValue)
            let texts = (payload["results"]?.arrayValue ?? []).compactMap { $0.objectValue?["text"]?.stringValue }
            #expect(texts.contains { $0.contains("PLUM-KESTREL-4471") }, "got \(texts)")
            #expect(payload["scope"]?.stringValue == "project")
            #expect(payload["scope_fallback"]?.stringValue == BrokerRecall.allProjectsFallback)
            #expect(payload["scope_note"]?.stringValue?.contains(folder.path) == true)
            #expect(payload["project_miss"]?.boolValue != true)
            #expect(payload["next_action"]?.stringValue != "retry explicitly with scope=global")

            // A resolved project keeps its fence.
            let fenced = await service.handle(.init(
                command: "recall",
                arguments: [
                    "query": .string("Halvorsen bakery robot codename"),
                    "mode": .string("text"),
                    "project": .string(project + "-other"),
                ]
            ))
            let fencedPayload = try #require(fenced.payload?.objectValue)
            #expect((fencedPayload["results"]?.arrayValue ?? []).isEmpty)
            #expect(fencedPayload["scope_fallback"] == nil)
        }
    }

    @Test
    func indexFormatRecallDropsBodiesAndPointsAtIDs() async throws {
        let project = "index-recall-\(UUID().uuidString.prefix(8))"
        try await withFileRecallBroker { service in
            let write = await service.handle(.init(
                command: "remember",
                arguments: [
                    "content": .string("Zephyrine cache warms before the first hybrid recall on a cold broker."),
                    "memory_type": .string("lesson"),
                    "project": .string(project),
                    "repo": .string(project),
                    "host": .string("codex"),
                ]
            ))
            #expect(write.ok == true, "remember failed: \(write.error ?? "nil")")

            let recall = await service.handle(.init(
                command: "recall",
                arguments: [
                    "query": .string("Zephyrine cache"),
                    "mode": .string("text"),
                    "project": .string(project),
                    "repo": .string(project),
                    "format": .string("index"),
                ]
            ))
            #expect(recall.ok == true, "recall failed: \(recall.error ?? "nil")")
            let payload = try #require(recall.payload?.objectValue)
            let rows = payload["results"]?.arrayValue ?? []
            #expect(rows.count == 1)
            let row = try #require(rows.first?.objectValue)
            #expect(row["text"] == nil)
            #expect(row["line"]?.stringValue?.contains("· lesson · today · codex · Zephyrine") == true)
            #expect(payload["summary"] == nil)
            #expect(payload["format"]?.stringValue == "index")
            #expect(payload["next_action"]?.stringValue == RecallPresent.indexNextAction)

            let full = await service.handle(.init(
                command: "recall",
                arguments: [
                    "query": .string("Zephyrine cache"),
                    "mode": .string("text"),
                    "project": .string(project),
                    "repo": .string(project),
                ]
            ))
            let fullPayload = try #require(full.payload?.objectValue)
            let fullRow = try #require(fullPayload["results"]?.arrayValue?.first?.objectValue)
            #expect(fullRow["host"]?.stringValue == "codex")
            #expect(fullPayload["summary"]?.stringValue?.contains("today · codex") == true)
        }
    }
}

private func withFileRecallBroker<T>(
    _ body: (AgentBrokerService) async throws -> T
) async throws -> T {
    let rootURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("wax-file-recall-\(UUID().uuidString)", isDirectory: true)
    let storeURL = rootURL.appendingPathComponent("memory.wax")
    let sessionRootURL = rootURL.appendingPathComponent("sessions", isDirectory: true)
    try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: rootURL) }

    var config = OrchestratorConfig.default
    config.enableVectorSearch = false
    config.enableTextSearch = true
    config.rag.searchMode = .hybrid(alpha: 0.5)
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
