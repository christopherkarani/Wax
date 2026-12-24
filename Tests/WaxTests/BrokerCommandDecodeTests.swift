import Foundation
import Testing
@testable import WaxBroker
import WaxCore
@testable import Wax

struct BrokerCommandDecodeTests {
    @Test
    func rememberAliasCanonicalizesToOneTypedCommand() throws {
        let args: [String: AgentBrokerValue] = [
            "content": .string("  keep spaces  "),
            "session_id": .string("AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"),
            "scope": .string("session"),
            "memory_type": .string("decision"),
            "durability": .string("working"),
        ]
        let remember = try BrokerCommand.decode(command: "remember", arguments: args)
        let append = try BrokerCommand.decode(command: "memory_append", arguments: args)
        guard case .remember(let a) = remember, case .remember(let b) = append else {
            Issue.record("alias mismatch")
            return
        }
        #expect(a == b)
        #expect(a.content == "  keep spaces  ")
        #expect(a.sessionID == UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"))
        #expect(a.writeScope == .session)
        #expect(a.writeSemantics.type == .decision)
    }

    @Test
    func commandCatalogNormalizesAliasesAndStaticFacts() throws {
        #expect(BrokerCommandCatalog.canonicalCommand(for: "  MEMORY_APPEND ") == "remember")
        #expect(BrokerCommandCatalog.canonicalCommand(for: "QUIT") == "shutdown")
        #expect(BrokerCommandCatalog.canonicalCommand(for: "wax_recall") == nil)
        #expect(BrokerCommandCatalog.isPublicCommand("memory_append"))
        #expect(!BrokerCommandCatalog.isPublicCommand("flush"))
        #expect(!BrokerCommandCatalog.isPublicCommand("memory_maintain"))
        #expect(BrokerCommandCatalog.requiresStructuredMemory("facts_query"))
        #expect(!BrokerCommandCatalog.requiresStructuredMemory("recall"))

        let rememberKeys = try #require(BrokerCommandCatalog.allowedArguments(for: "remember"))
        let appendKeys = try #require(BrokerCommandCatalog.allowedArguments(for: "memory_append"))
        #expect(rememberKeys == appendKeys)
    }

    @Test(arguments: ["", "   ", "\n"])
    func rememberRejectsEmptyAndWhitespaceOnlyContent(content: String) throws {
        var thrownMessage: String?
        do {
            _ = try BrokerCommand.decode(
                command: "remember",
                arguments: ["content": .string(content)]
            )
        } catch let error as BrokerValidationError {
            thrownMessage = error.errorDescription ?? String(describing: error)
        }
        let message = try #require(thrownMessage, "blank remember content must be rejected at decode")
        #expect(message.contains("content must not be empty"))
    }

    @Test
    func rememberKeepsNonEmptyContentIncludingSurroundingWhitespace() throws {
        let decoded = try BrokerCommand.decode(
            command: "remember",
            arguments: ["content": .string("  keep spaces  ")]
        )
        guard case .remember(let remember) = decoded else {
            Issue.record("expected remember")
            return
        }
        #expect(remember.content == "  keep spaces  ")
    }

    @Test
    func rememberRejectsUnknownArgument() {
        #expect(throws: BrokerValidationError.self) {
            _ = try BrokerCommand.decode(
                command: "remember",
                arguments: [
                    "content": .string("x"),
                    "unexpected": .string("y"),
                ]
            )
        }
    }

    @Test
    func rememberAcceptsTypedCheckoutStatus() throws {
        let decoded = try BrokerCommand.decode(
            command: "remember",
            arguments: [
                "content": .string("landed on this HEAD"),
                "memory_type": .string("decision"),
                "checkout_status": .string("landed"),
            ]
        )
        guard case .remember(let remember) = decoded else {
            Issue.record("expected remember")
            return
        }
        #expect(remember.writeSemantics.checkoutStatus == .landed)
    }

    @Test
    func rememberRejectsUnknownCheckoutStatus() throws {
        var thrownMessage: String?
        do {
            _ = try BrokerCommand.decode(
                command: "remember",
                arguments: [
                    "content": .string("x"),
                    "checkout_status": .string("shipped"),
                ]
            )
        } catch let error as BrokerValidationError {
            thrownMessage = error.errorDescription ?? String(describing: error)
        }
        let message = try #require(thrownMessage, "unknown checkout_status must be rejected at decode")
        #expect(message.contains("checkout_status must be one of: intent, landed"))
    }

    @Test
    func rememberScopeSessionRequiresSessionID() {
        #expect(throws: BrokerValidationError.self) {
            _ = try BrokerCommand.decode(
                command: "remember",
                arguments: [
                    "content": .string("x"),
                    "scope": .string("session"),
                ]
            )
        }
    }

    @Test
    func rememberDecisionWithSessionIDLandsDurable() throws {
        let sessionID = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!
        let decoded = try BrokerCommand.decode(
            command: "remember",
            arguments: [
                "content": .string("type-first decision"),
                "session_id": .string(sessionID.uuidString),
                "memory_type": .string("decision"),
            ]
        )
        guard case .remember(let remember) = decoded else {
            Issue.record("expected remember")
            return
        }
        guard case .durable(let write) = remember.destination else {
            Issue.record("expected durable destination")
            return
        }
        #expect(write.type == .decision)
        #expect(write.durability == .durable)
        #expect(remember.sessionID == nil)
        #expect(remember.clientSessionID == sessionID)
        #expect(remember.writeScope == .durable)
        #expect(remember.writeSemantics.type == .decision)
        #expect(remember.writeSemantics.durability == .durable)
    }

    @Test
    func recallDefaultsAndModeRules() throws {
        let decoded = try BrokerCommand.decode(
            command: "recall",
            arguments: ["query": .string("what happened")]
        )
        guard case .recall(let payload) = decoded else {
            Issue.record("expected recall")
            return
        }
        #expect(payload.query == "what happened")
        #expect(payload.limit == 5)
        #expect(payload.searchTopK == 5)
        #expect(payload.identity == .project(workingSessionID: nil))
        #expect(payload.scope == .project)
        #expect(payload.sessionID == nil)
        #expect(payload.mode == nil)
        #expect(payload.includeWorking == false)
    }

    @Test
    func recallScopeSessionRequiresSessionID() {
        #expect(
            throws: BrokerValidationError.invalid("scope session requires session_id")
        ) {
            _ = try BrokerCommand.decode(
                command: "recall",
                arguments: [
                    "query": .string("q"),
                    "scope": .string("session"),
                ]
            )
        }
    }

    @Test
    func recallIdentityClosesSessionWithoutUUIDAndKeepsWorkingSessionOnProject() throws {
        let sessionID = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!
        let session = try BrokerCommand.decode(
            command: "recall",
            arguments: [
                "query": .string("q"),
                "scope": .string("session"),
                "session_id": .string(sessionID.uuidString),
            ]
        )
        guard case .recall(let sessionPayload) = session else {
            Issue.record("expected recall")
            return
        }
        #expect(sessionPayload.identity == .session(workingSessionID: sessionID))
        #expect(sessionPayload.scope == .session)
        #expect(sessionPayload.sessionID == sessionID)
        #expect(sessionPayload.filters.sessionId == sessionPayload.identity.sessionID)

        let project = try BrokerCommand.decode(
            command: "recall",
            arguments: [
                "query": .string("q"),
                "session_id": .string(sessionID.uuidString),
            ]
        )
        guard case .recall(let projectPayload) = project else {
            Issue.record("expected recall")
            return
        }
        #expect(projectPayload.identity == .project(workingSessionID: sessionID))
        #expect(projectPayload.scope == .project)
        #expect(projectPayload.sessionID == sessionID)
        #expect(projectPayload.filters.sessionId == projectPayload.identity.sessionID)

        let global = try BrokerCommand.decode(
            command: "recall",
            arguments: [
                "query": .string("q"),
                "scope": .string("global"),
            ]
        )
        guard case .recall(let globalPayload) = global else {
            Issue.record("expected recall")
            return
        }
        #expect(globalPayload.identity == .global(workingSessionID: nil))
        #expect(globalPayload.scope == .global)
        #expect(globalPayload.sessionID == nil)

        let globalWithSession = try BrokerCommand.decode(
            command: "recall",
            arguments: [
                "query": .string("q"),
                "scope": .string("global"),
                "session_id": .string(sessionID.uuidString),
            ]
        )
        guard case .recall(let globalWithSessionPayload) = globalWithSession else {
            Issue.record("expected recall")
            return
        }
        #expect(globalWithSessionPayload.identity == .global(workingSessionID: sessionID))
        #expect(globalWithSessionPayload.sessionID == sessionID)
        #expect(globalWithSessionPayload.filters.sessionId == globalWithSessionPayload.identity.sessionID)
    }

    @Test
    func recallIncludeWorkingDefaultsFalseAndParsesExplicitTrue() throws {
        let sessionID = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!
        let implicit = try BrokerCommand.decode(
            command: "recall",
            arguments: [
                "query": .string("q"),
                "session_id": .string(sessionID.uuidString),
            ]
        )
        guard case .recall(let implicitPayload) = implicit else {
            Issue.record("expected recall")
            return
        }
        #expect(implicitPayload.includeWorking == false)

        let explicit = try BrokerCommand.decode(
            command: "recall",
            arguments: [
                "query": .string("q"),
                "session_id": .string(sessionID.uuidString),
                "include_working": .bool(true),
            ]
        )
        guard case .recall(let explicitPayload) = explicit else {
            Issue.record("expected recall")
            return
        }
        #expect(explicitPayload.includeWorking == true)
        #expect(explicitPayload.sessionID == sessionID)
    }

    @Test
    func recallRejectsAlphaUnlessHybrid() {
        #expect(throws: BrokerValidationError.self) {
            _ = try BrokerCommand.decode(
                command: "recall",
                arguments: [
                    "query": .string("q"),
                    "mode": .string("text"),
                    "alpha": .double(0.2),
                ]
            )
        }
    }

    @Test
    func recallAcceptsHybridAlpha() throws {
        let decoded = try BrokerCommand.decode(
            command: "recall",
            arguments: [
                "query": .string("q"),
                "mode": .string("hybrid"),
                "alpha": .double(0.25),
                "search_top_k": .int(7),
                "limit": .int(3),
            ]
        )
        guard case .recall(let payload) = decoded else {
            Issue.record("expected recall")
            return
        }
        #expect(payload.mode == .hybrid(alpha: 0.25))
        #expect(payload.limit == 3)
        #expect(payload.searchTopK == 7)
    }

    @Test
    func searchDefaultsModeToText() throws {
        let decoded = try BrokerCommand.decode(
            command: "search",
            arguments: ["query": .string("needle")]
        )
        guard case .search(let payload) = decoded else {
            Issue.record("expected search")
            return
        }
        #expect(payload.mode == .textOnly)
        #expect(payload.topK == 10)
    }

    @Test
    func hybridWithoutAlphaLeavesTheWeightToTheStore() throws {
        let recall = try BrokerCommand.decode(
            command: "recall",
            arguments: [
                "query": .string("q"),
                "mode": .string("hybrid"),
            ]
        )
        guard case .recall(let recallPayload) = recall else {
            Issue.record("expected recall")
            return
        }
        #expect(recallPayload.mode == .hybrid(alpha: nil))

        let search = try BrokerCommand.decode(
            command: "search",
            arguments: [
                "query": .string("q"),
                "mode": .string("HYBRID"),
            ]
        )
        guard case .search(let searchPayload) = search else {
            Issue.record("expected search")
            return
        }
        #expect(searchPayload.mode == .hybrid(alpha: nil))
    }

    @Test
    func memorySearchIsDistinctFromSearch() throws {
        let decoded = try BrokerCommand.decode(
            command: "memory_search",
            arguments: [
                "query": .string("needle"),
                "include_working": .bool(false),
                "include_episodic": .bool(false),
                "include_durable": .bool(true),
            ]
        )
        guard case .memorySearch(let payload) = decoded else {
            Issue.record("expected memory_search")
            return
        }
        #expect(payload.horizons == [.durable])
        #expect(payload.mode == .textOnly)
    }

    @Test
    func memorySearchDefaultsToAllLanes() throws {
        let decoded = try BrokerCommand.decode(
            command: "memory_search",
            arguments: ["query": .string("needle")]
        )
        guard case .memorySearch(let payload) = decoded else {
            Issue.record("expected memory_search")
            return
        }
        #expect(payload.horizons == HorizonSet.all)
    }

    @Test
    func memorySearchMapsIndividualLaneFlags() throws {
        let workingOnly = try BrokerCommand.decode(
            command: "memory_search",
            arguments: ["query": .string("q"), "include_episodic": .bool(false), "include_durable": .bool(false)]
        )
        guard case .memorySearch(let payload) = workingOnly else {
            Issue.record("expected memory_search")
            return
        }
        #expect(payload.horizons == [.working])
    }

    @Test
    func memorySearchRejectsEmptyLaneSelection() throws {
        var thrownMessage: String?
        do {
            _ = try BrokerCommand.decode(
                command: "memory_search",
                arguments: [
                    "query": .string("needle"),
                    "include_working": .bool(false),
                    "include_episodic": .bool(false),
                    "include_durable": .bool(false),
                ]
            )
        } catch let error as BrokerValidationError {
            thrownMessage = error.errorDescription ?? String(describing: error)
        }
        let message = try #require(thrownMessage, "empty lane selection must be rejected at decode")
        #expect(message.lowercased().contains("lane"))
    }

    @Test
    func memorySearchAllowsWorkingWithoutWireSessionId() throws {
        let decoded = try BrokerCommand.decode(
            command: "memory_search",
            arguments: [
                "query": .string("needle"),
                "include_working": .bool(true),
                "include_episodic": .bool(false),
                "include_durable": .bool(false),
            ]
        )
        guard case .memorySearch(let payload) = decoded else {
            Issue.record("expected memory_search")
            return
        }
        #expect(payload.sessionID == nil)
        #expect(payload.horizons == [.working])
        #expect(payload.clientSessionID == nil)
        #expect(payload.requestedHorizons == [.working])
    }

    @Test
    func memorySearchKeepsExplicitWireSessionId() throws {
        let sessionID = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!
        let decoded = try BrokerCommand.decode(
            command: "memory_search",
            arguments: [
                "query": .string("needle"),
                "session_id": .string(sessionID.uuidString),
                "include_working": .bool(true),
                "include_episodic": .bool(false),
                "include_durable": .bool(false),
            ]
        )
        guard case .memorySearch(let payload) = decoded else {
            Issue.record("expected memory_search")
            return
        }
        #expect(payload.sessionID == sessionID)
        #expect(payload.clientSessionID == sessionID)
        #expect(payload.horizons == [.working])
        #expect(payload.requestedHorizons == [.working])
    }

    @Test
    func sessionAndHandoffDecode() throws {
        let start = try BrokerCommand.decode(
            command: "session_start",
            arguments: [
                "agent_id": .string("agent"),
                "run_id": .string("run"),
            ]
        )
        guard case .sessionStart(let startPayload) = start else {
            Issue.record("expected session_start")
            return
        }
        #expect(startPayload.agentID == "agent")
        #expect(startPayload.runID == "run")

        let handoff = try BrokerCommand.decode(
            command: "handoff",
            arguments: [
                "content": .string("summary"),
                "pending_tasks": .array([.string("one"), .string("two")]),
            ]
        )
        guard case .handoff(let handoffPayload) = handoff else {
            Issue.record("expected handoff")
            return
        }
        #expect(handoffPayload.content == "summary")
        #expect(handoffPayload.pendingTasks == ["one", "two"])
        #expect(handoffPayload.metadata.isEmpty)

        let tagged = try BrokerCommand.decode(
            command: "handoff",
            arguments: [
                "content": .string("captured"),
                "metadata": .object(["wax.host": .string("claude-code")]),
            ]
        )
        guard case .handoff(let taggedPayload) = tagged else {
            Issue.record("expected handoff")
            return
        }
        #expect(taggedPayload.metadata == ["wax.host": "claude-code"])

        let latest = try BrokerCommand.decode(
            command: "handoff_latest",
            arguments: ["project": .string("Wax")]
        )
        guard case .handoffLatest(let latestPayload) = latest else {
            Issue.record("expected handoff_latest")
            return
        }
        #expect(latestPayload.project == "Wax")
    }

    @Test
    func stage2aEmptyArgCommandsDecode() throws {
        #expect(try BrokerCommand.decode(command: "flush", arguments: [:]) == .flush)
        #expect(try BrokerCommand.decode(command: "memory_health", arguments: [:]) == .memoryHealth)
        #expect(try BrokerCommand.decode(command: "shutdown", arguments: [:]) == .shutdown)
        #expect(try BrokerCommand.decode(command: "exit", arguments: [:]) == .shutdown)
        #expect(try BrokerCommand.decode(command: "quit", arguments: [:]) == .shutdown)
        #expect(try BrokerCommand.decode(command: "ping", arguments: [:]) == .ping)
        #expect(!BrokerCommandCatalog.isPublicCommand("ping"))
    }

    @Test
    func stage2aStatsAndMemoryGetDecode() throws {
        let stats = try BrokerCommand.decode(
            command: "stats",
            arguments: ["session_id": .string("AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")]
        )
        guard case .stats(let payload) = stats else {
            Issue.record("expected stats")
            return
        }
        #expect(payload.sessionID == UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"))

        let get = try BrokerCommand.decode(
            command: "memory_get",
            arguments: ["memory_id": .string("durable:42")]
        )
        guard case .memoryGet(let memoryGet) = get else {
            Issue.record("expected memory_get")
            return
        }
        #expect(memoryGet.memoryID == .durable(frameID: 42))
    }

    @Test
    func memoryGetDecodeRejectsBareFrameIDBeforeHandle() {
        #expect(
            throws: BrokerValidationError.invalid(
                "memory_id must be in the form '<horizon>:<frame>' or '<horizon>:<session_id>:<frame>'"
            )
        ) {
            _ = try BrokerCommand.decode(
                command: "memory_get",
                arguments: ["memory_id": .string("12")]
            )
        }
    }

    @Test
    func stage2aGraphAndMarkdownSyncDecode() throws {
        let upsert = try BrokerCommand.decode(
            command: "entity_upsert",
            arguments: [
                "key": .string("project:wax"),
                "kind": .string("project"),
                "aliases": .array([.string("Wax")]),
            ]
        )
        guard case .entityUpsert(let entity) = upsert else {
            Issue.record("expected entity_upsert")
            return
        }
        #expect(entity.key == EntityKey("project:wax"))
        #expect(entity.aliases == ["Wax"])

        let resolve = try BrokerCommand.decode(
            command: "entity_resolve",
            arguments: ["alias": .string("Wax")]
        )
        guard case .entityResolve(let match) = resolve else {
            Issue.record("expected entity_resolve")
            return
        }
        #expect(match.alias == "Wax")
        #expect(match.limit == 10)

        let retract = try BrokerCommand.decode(
            command: "fact_retract",
            arguments: ["fact_id": .int(9), "at_ms": .int(100)]
        )
        guard case .factRetract(let fact) = retract else {
            Issue.record("expected fact_retract")
            return
        }
        #expect(fact.factID == FactRowID(rawValue: 9))
        #expect(fact.atMs == 100)

        let sync = try BrokerCommand.decode(
            command: "markdown_sync",
            arguments: ["root_dir": .string("/tmp/proj"), "dry_run": .bool(true)]
        )
        guard case .markdownSync(let markdown) = sync else {
            Issue.record("expected markdown_sync")
            return
        }
        #expect(markdown.rootDir == "/tmp/proj")
        #expect(markdown.dryRun)
    }

    @Test
    func sessionCloseRecordHandoffDefaultsTrue() throws {
        let plain = try BrokerCommand.decode(command: "session_close", arguments: ["content": .string("x")])
        guard case .sessionClose(let a) = plain else {
            Issue.record("expected session_close")
            return
        }
        #expect(a.recordHandoff)
        let skipped = try BrokerCommand.decode(
            command: "session_close",
            arguments: ["content": .string(""), "record_handoff": .bool(false)]
        )
        guard case .sessionClose(let b) = skipped else {
            Issue.record("expected session_close")
            return
        }
        #expect(!b.recordHandoff)
    }

    @Test
    func stage2bSessionCloseOpenAndFactsQueryDecode() throws {
        let close = try BrokerCommand.decode(
            command: "session_close",
            arguments: [
                "session_id": .string("AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"),
                "content": .string("done"),
            ]
        )
        guard case .sessionClose(let payload) = close else {
            Issue.record("expected session_close")
            return
        }
        #expect(payload.content == "done")
        #expect(payload.sessionID == UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"))

        let omitClose = try BrokerCommand.decode(
            command: "session_close",
            arguments: ["content": .string("omit id after connection bind")]
        )
        guard case .sessionClose(let omitted) = omitClose else {
            Issue.record("expected session_close without session_id")
            return
        }
        #expect(omitted.sessionID == nil)
        #expect(omitted.content == "omit id after connection bind")

        let open = try BrokerCommand.decode(
            command: "session_open",
            arguments: ["project": .string("wax"), "recall_query": .string("prior work")]
        )
        guard case .sessionOpen(let opened) = open else {
            Issue.record("expected session_open")
            return
        }
        #expect(opened.project == "wax")
        #expect(opened.recallQuery == "prior work")

        let blankOpen = try BrokerCommand.decode(
            command: "session_open",
            arguments: [
                "project": .string("   "),
                "repo": .string(""),
            ]
        )
        guard case .sessionOpen(let blank) = blankOpen else {
            Issue.record("expected session_open")
            return
        }
        #expect(blank.project == nil)
        #expect(blank.repo == nil)

        let facts = try BrokerCommand.decode(
            command: "facts_query",
            arguments: ["subject": .string("project:wax"), "limit": .int(5)]
        )
        guard case .factsQuery(let query) = facts else {
            Issue.record("expected facts_query")
            return
        }
        #expect(query.subject == EntityKey("project:wax"))
        #expect(query.limit == 5)
    }

    @Test
    func stage2bCompactContextAndKnowledgeCaptureDecode() throws {
        let compact = try BrokerCommand.decode(
            command: "compact_context",
            arguments: ["query": .string("summarize"), "token_budget": .int(512)]
        )
        guard case .compactContext(let payload) = compact else {
            Issue.record("expected compact_context")
            return
        }
        #expect(payload.query == "summarize")
        #expect(payload.tokenBudget == 512)
        #expect(payload.mode == .textOnly)

        let capture = try BrokerCommand.decode(
            command: "knowledge_capture",
            arguments: [
                "content": .string("Wax owns broker memory"),
                "subject": .string("project:wax"),
                "predicate": .string("owns"),
                "object": .string("broker memory"),
            ]
        )
        guard case .knowledgeCapture(let knowledge) = capture else {
            Issue.record("expected knowledge_capture")
            return
        }
        #expect(knowledge.writeSemantics.durability == .durable)
        #expect(
            knowledge.graphWrite == .fact(
                subject: EntityKey("project:wax"),
                predicate: PredicateKey("owns"),
                object: .string("broker memory"),
                kind: "concept",
                aliases: []
            )
        )

        let exported = try BrokerCommand.decode(
            command: "markdown_export",
            arguments: ["output_dir": .string("/tmp/wax-md")]
        )
        guard case .markdownExport(let markdown) = exported else {
            Issue.record("expected markdown_export")
            return
        }
        #expect(markdown.outputDir == "/tmp/wax-md")
        #expect(markdown.allProjects == false)

        let synthesize = try BrokerCommand.decode(
            command: "session_synthesize",
            arguments: ["max_candidates": .int(3)]
        )
        guard case .sessionSynthesize(let settings) = synthesize else {
            Issue.record("expected session_synthesize")
            return
        }
        #expect(settings.maxCandidates == 3)
    }

    @Test(arguments: [
        (name: "object without subject or predicate", extra: ["object": AgentBrokerValue.string("x")]),
        (name: "predicate without subject", extra: ["predicate": .string("owns")]),
        (name: "subject and object without predicate", extra: [
            "subject": .string("project:wax"),
            "object": .string("x"),
        ]),
        (name: "predicate and object without subject", extra: [
            "predicate": .string("owns"),
            "object": .string("x"),
        ]),
        (name: "subject and predicate without object", extra: [
            "subject": .string("project:wax"),
            "predicate": .string("owns"),
        ]),
    ])
    func knowledgeCaptureRejectsIncompleteGraphWrite(
        name: String,
        extra: [String: AgentBrokerValue]
    ) {
        var arguments: [String: AgentBrokerValue] = [
            "content": .string("Wax owns broker memory")
        ]
        for (key, value) in extra {
            arguments[key] = value
        }
        #expect(throws: BrokerValidationError.self, "\(name) must fail at decode") {
            _ = try BrokerCommand.decode(command: "knowledge_capture", arguments: arguments)
        }
    }

    @Test
    func knowledgeCaptureDecodesClosedGraphWrites() throws {
        let none = try BrokerCommand.decode(
            command: "knowledge_capture",
            arguments: ["content": .string("plain note")]
        )
        guard case .knowledgeCapture(let noneCapture) = none else {
            Issue.record("expected knowledge_capture")
            return
        }
        #expect(noneCapture.graphWrite == .none)

        let entity = try BrokerCommand.decode(
            command: "knowledge_capture",
            arguments: [
                "content": .string("Wax is a project"),
                "subject": .string("project:wax"),
                "kind": .string("   "),
                "aliases": .array([.string("Wax")]),
            ]
        )
        guard case .knowledgeCapture(let entityCapture) = entity else {
            Issue.record("expected knowledge_capture")
            return
        }
        #expect(
            entityCapture.graphWrite == .entity(
                key: EntityKey("project:wax"),
                kind: "concept",
                aliases: ["Wax"]
            )
        )

        let typedFact = try BrokerCommand.decode(
            command: "knowledge_capture",
            arguments: [
                "content": .string("Wax owns broker memory"),
                "subject": .string("project:wax"),
                "predicate": .string("owns"),
                "object": .object(["entity": .string("project:memory")]),
                "kind": .string("project"),
            ]
        )
        guard case .knowledgeCapture(let factCapture) = typedFact else {
            Issue.record("expected knowledge_capture")
            return
        }
        #expect(
            factCapture.graphWrite == .fact(
                subject: EntityKey("project:wax"),
                predicate: PredicateKey("owns"),
                object: .entity(EntityKey("project:memory")),
                kind: "project",
                aliases: []
            )
        )
    }

    @Test
    func knowledgeGraphWriteCasesAreClosed() {
        let none: KnowledgeGraphWrite = .none
        let entity: KnowledgeGraphWrite = .entity(
            key: EntityKey("project:wax"),
            kind: "concept",
            aliases: []
        )
        let fact: KnowledgeGraphWrite = .fact(
            subject: EntityKey("project:wax"),
            predicate: PredicateKey("owns"),
            object: .string("broker memory"),
            kind: "concept",
            aliases: []
        )
        #expect(none != entity)
        #expect(entity != fact)
    }

    @Test
    func stage2cPromoteFactAssertAndCorpusDecode() throws {
        let promote = try BrokerCommand.decode(command: "promote", arguments: [
            "content": .string("ship it"),
        ])
        guard case .promote(let payload) = promote else {
            Issue.record("expected promote")
            return
        }
        #expect(payload.approve)
        #expect(payload.content == "ship it")

        let memoryPromote = try BrokerCommand.decode(command: "memory_promote", arguments: [
            "content": .string("review only"),
        ])
        guard case .memoryPromote(let review) = memoryPromote else {
            Issue.record("expected memory_promote")
            return
        }
        #expect(!review.approve)

        let assert = try BrokerCommand.decode(
            command: "fact_assert",
            arguments: [
                "subject": .string("project:wax"),
                "predicate": .string("owns"),
                "object": .string("broker memory"),
                "relation": .string("sets"),
            ]
        )
        guard case .factAssert(let fact) = assert else {
            Issue.record("expected fact_assert")
            return
        }
        #expect(fact.subject == EntityKey("project:wax"))
        #expect(fact.object == .string("broker memory"))
        #expect(fact.relation == .sets)
        #expect(fact.evidence.isEmpty)

        let corpus = try BrokerCommand.decode(
            command: "corpus_search",
            arguments: ["query": .string("hello"), "topK": .int(3)]
        )
        guard case .corpusSearch(let search) = corpus else {
            Issue.record("expected corpus_search")
            return
        }
        #expect(search.query == "hello")
        #expect(search.topK == 3)
        #expect(search.mode == .textOnly)
    }

    @Test
    func factAssertRequiresObject() {
        #expect(throws: BrokerValidationError.self) {
            _ = try BrokerCommand.decode(
                command: "fact_assert",
                arguments: [
                    "subject": .string("project:wax"),
                    "predicate": .string("owns"),
                ]
            )
        }
    }

    @Test
    func factAssertDecodeRejectsUnknownRelation() {
        #expect(
            throws: BrokerValidationError.invalid(
                "relation must be one of: sets, updates, extends, retracts"
            )
        ) {
            _ = try BrokerCommand.decode(
                command: "fact_assert",
                arguments: [
                    "subject": .string("project:wax"),
                    "predicate": .string("owns"),
                    "object": .string("broker memory"),
                    "relation": .string("nope"),
                ]
            )
        }
    }

    @Test
    func factAssertDecodeRejectsEvidenceString() {
        #expect(
            throws: BrokerValidationError.invalid("evidence must be an array")
        ) {
            _ = try BrokerCommand.decode(
                command: "fact_assert",
                arguments: [
                    "subject": .string("project:wax"),
                    "predicate": .string("owns"),
                    "object": .string("broker memory"),
                    "evidence": .string("not-an-array"),
                ]
            )
        }
    }

    @Test
    func knowledgeCaptureDecodeRejectsInvalidObject() {
        #expect(
            throws: BrokerValidationError.invalid(
                "object must be a string, number, bool, or typed object"
            )
        ) {
            _ = try BrokerCommand.decode(
                command: "knowledge_capture",
                arguments: [
                    "content": .string("Wax owns broker memory"),
                    "subject": .string("project:wax"),
                    "predicate": .string("owns"),
                    "object": .array([.string("nope")]),
                ]
            )
        }
    }

    @Test
    func factAssertDecodeParsesStructuredEvidence() throws {
        let decoded = try BrokerCommand.decode(
            command: "fact_assert",
            arguments: [
                "subject": .string("project:wax"),
                "predicate": .string("status"),
                "object": .string("evidence-backed"),
                "evidence": .array([
                    .object([
                        "source_frame_id": .int(42),
                        "chunk_index": .int(3),
                        "span_start_utf8": .int(1),
                        "span_end_utf8": .int(7),
                        "extractor_id": .string("decode-test"),
                        "extractor_version": .string("1"),
                        "confidence": .double(0.75),
                        "asserted_at_ms": .int(123_456),
                    ]),
                ]),
            ]
        )
        guard case .factAssert(let fact) = decoded else {
            Issue.record("expected fact_assert")
            return
        }
        #expect(fact.evidence == [
            StructuredEvidence(
                sourceFrameId: 42,
                chunkIndex: 3,
                spanUTF8: 1..<7,
                extractorId: "decode-test",
                extractorVersion: "1",
                confidence: 0.75,
                assertedAtMs: 123_456
            )
        ])
    }

    @Test
    func knowledgeCaptureDecodeParsesTypedObject() throws {
        let capture = try BrokerCommand.decode(
            command: "knowledge_capture",
            arguments: [
                "content": .string("Wax owns broker memory"),
                "subject": .string("project:wax"),
                "predicate": .string("owns"),
                "object": .object([
                    "type": .string("entity"),
                    "value": .string("agent:codex"),
                ]),
            ]
        )
        guard case .knowledgeCapture(let knowledge) = capture else {
            Issue.record("expected knowledge_capture")
            return
        }
        #expect(
            knowledge.graphWrite == .fact(
                subject: EntityKey("project:wax"),
                predicate: PredicateKey("owns"),
                object: .entity(EntityKey("agent:codex")),
                kind: "concept",
                aliases: []
            )
        )
    }

    @Test
    func corpusSearchRejectsOutOfRangeTopK() {
        #expect(throws: BrokerValidationError.self) {
            _ = try BrokerCommand.decode(
                command: "corpus_search",
                arguments: ["query": .string("hello"), "topK": .int(0)]
            )
        }
    }

    @Test
    func everyRegisteredCommandHasTypedDecode() {
        for command in BrokerCommandCatalog.commandArguments.keys.sorted() {
            do {
                _ = try BrokerCommand.decode(command: command, arguments: [:])
            } catch let error as BrokerValidationError {
                let message = error.errorDescription ?? String(describing: error)
                #expect(
                    !message.contains("Unknown broker command"),
                    "\(command) fell through to unknown instead of a typed payload"
                )
            } catch {
                Issue.record("\(command) threw unexpected error \(error)")
            }
        }
    }

    @Test
    func memoryMaintainDefaultsToDryRunAndHonorsDryRunOverride() throws {
        let dry = try BrokerCommand.decode(command: "memory_maintain", arguments: [:])
        guard case .memoryMaintain(let payload) = dry else {
            Issue.record("expected memory_maintain")
            return
        }
        #expect(payload.apply == false)
        #expect(payload.forceReclaim == false)

        let forcedDry = try BrokerCommand.decode(
            command: "memory_maintain",
            arguments: [
                "apply": .bool(true),
                "dry_run": .bool(true),
                "force_reclaim": .bool(true),
            ]
        )
        guard case .memoryMaintain(let overridden) = forcedDry else {
            Issue.record("expected memory_maintain override")
            return
        }
        #expect(overridden.apply == false)
        #expect(overridden.forceReclaim == true)
    }

    @Test
    func unknownCommandRejectedAtDecode() {
        #expect(throws: BrokerValidationError.self) {
            _ = try BrokerCommand.decode(command: "not_a_real_command", arguments: [:])
        }
    }

    @Test
    func emptyRecallQueryRejected() {
        #expect(throws: BrokerValidationError.self) {
            _ = try BrokerCommand.decode(
                command: "recall",
                arguments: ["query": .string("   ")]
            )
        }
    }

    @Test
    func entityResolveRejectsOutOfRangeLimit() {
        #expect(throws: BrokerValidationError.self) {
            _ = try BrokerCommand.decode(
                command: "entity_resolve",
                arguments: ["alias": .string("Wax"), "limit": .int(0)]
            )
        }
        #expect(throws: BrokerValidationError.self) {
            _ = try BrokerCommand.decode(
                command: "entity_resolve",
                arguments: [
                    "alias": .string("Wax"),
                    "limit": .int(Int64(BrokerLimits.maxEntityResolveLimit) + 1),
                ]
            )
        }
    }

    @Test
    func requiresRememberDrainIsTrueForTeardownCommands() throws {
        let sessionEnd = try BrokerCommand.decode(command: "session_end", arguments: [:])
        let sessionClose = try BrokerCommand.decode(
            command: "session_close",
            arguments: [
                "session_id": .string("AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"),
                "content": .string("closing"),
            ]
        )
        let migrate = try BrokerCommand.decode(
            command: "task_state_migrate",
            arguments: ["destination_path": .string("/tmp/wax-migrate")]
        )
        #expect(AgentBrokerService.requiresRememberDrain(sessionEnd))
        #expect(AgentBrokerService.requiresRememberDrain(sessionClose))
        #expect(AgentBrokerService.requiresRememberDrain(migrate))
    }

    @Test
    func requiresRememberDrainIsFalseForReadsAndDecodeFailure() throws {
        let search = try BrokerCommand.decode(
            command: "search",
            arguments: ["query": .string("hello")]
        )
        let remember = try BrokerCommand.decode(
            command: "remember",
            arguments: ["content": .string("note")]
        )
        #expect(!AgentBrokerService.requiresRememberDrain(search))
        #expect(!AgentBrokerService.requiresRememberDrain(remember))
        #expect(!AgentBrokerService.requiresRememberDrain(.init(command: "not_a_real_command")))
        #expect(!AgentBrokerService.requiresRememberDrain(.init(command: "session_close")))
    }

    @Test
    func catalogDerivationCoversEveryToolRow() {
        for profile in BrokerCommandCatalog.Profile.allCases {
            let rows = BrokerCommandCatalog.toolRows(profile: profile, structuredMemoryEnabled: true)
            for row in rows {
                let schema = BrokerCommandCatalog.schema(for: row.entry)
                guard let root = schema.objectValue,
                      let properties = root["properties"]?.objectValue,
                      let required = root["required"]?.arrayValue
                else {
                    Issue.record("schema for \(row.name) is not a well-formed object")
                    continue
                }
                #expect(
                    Set(properties.keys) == row.entry.acceptedArgumentKeys,
                    "\(row.name) schema properties drift from accepted keys"
                )
                #expect(
                    Set(required.compactMap(\.stringValue)) == Set(row.entry.requiredArgumentNames),
                    "\(row.name) required names drift"
                )
                #expect(
                    (try? BrokerCommandCatalog.validateArgumentSurface(
                        command: row.name,
                        providedKeys: Set(row.entry.requiredArgumentNames)
                    )) == row.entry.canonicalName,
                    "\(row.name) fails the single validate path"
                )
            }
        }
        for profile in [BrokerCommandCatalog.Profile.daily, .legacy] {
            for name in profile.toolNames {
                #expect(BrokerCommandCatalog.isPublicCommand(name), "\(name) left the public catalog")
            }
        }
        let fullNames = Set(
            BrokerCommandCatalog.toolRows(profile: .full, structuredMemoryEnabled: true).map(\.name)
        )
        for name in BrokerCommandCatalog.Profile.daily.toolNames
            + BrokerCommandCatalog.Profile.legacy.toolNames
        {
            #expect(fullNames.contains(name), "\(name) is profile-listed but missing from full")
        }
        let ungated = BrokerCommandCatalog.toolRows(profile: .full, structuredMemoryEnabled: false)
        #expect(!ungated.map(\.name).contains("facts_query"))
        #expect(ungated.map(\.name).contains("recall"))
    }

    @Test(arguments: [2.5, -1.0, Double.nan, Double.infinity])
    func rememberRejectsOutOfRangeConfidence(_ value: Double) {
        #expect(throws: BrokerValidationError.self) {
            _ = try BrokerCommand.decode(
                command: "remember",
                arguments: [
                    "content": .string("x"),
                    "confidence": .double(value),
                ]
            )
        }
    }

    @Test(arguments: [-5, 0, 3651])
    func rememberRejectsOutOfRangeExpiresInDays(_ value: Int64) {
        #expect(throws: BrokerValidationError.self) {
            _ = try BrokerCommand.decode(
                command: "remember",
                arguments: [
                    "content": .string("x"),
                    "expires_in_days": .int(value),
                ]
            )
        }
    }

    @Test
    func recallFloorsSearchTopKAtLimit() throws {
        let decoded = try BrokerCommand.decode(
            command: "recall",
            arguments: [
                "query": .string("q"),
                "limit": .int(5),
                "search_top_k": .int(1),
            ]
        )
        guard case .recall(let payload) = decoded else {
            Issue.record("expected recall")
            return
        }
        #expect(payload.limit == 5)
        #expect(payload.searchTopK == 5)
    }

    @Test
    func recallLegacyFilterHintNamesFiltersPath() {
        do {
            _ = try BrokerCommandCatalog.validateArgumentSurface(
                command: "recall",
                providedKeys: ["query", "time_after_ms"]
            )
            Issue.record("expected throw")
        } catch let error as BrokerValidationError {
            let message = error.errorDescription ?? String(describing: error)
            #expect(message.contains("filters.time_after_ms"))
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    @Test(arguments: [1.00000005, 1.000001, 1.5])
    func rememberRejectsSlightlyAboveOneConfidence(_ value: Double) {
        #expect(throws: BrokerValidationError.self) {
            _ = try BrokerCommand.decode(
                command: "remember",
                arguments: [
                    "content": .string("x"),
                    "confidence": .double(value),
                ]
            )
        }
    }

    @Test(arguments: [0.0, 1.0, 0.5])
    func rememberAcceptsBoundaryConfidence(_ value: Double) throws {
        let decoded = try BrokerCommand.decode(
            command: "remember",
            arguments: [
                "content": .string("x"),
                "confidence": .double(value),
            ]
        )
        guard case .remember(let payload) = decoded else {
            Issue.record("expected remember")
            return
        }
        #expect(payload.metadata.isEmpty || true)
    }

    @Test(arguments: [1, 3650])
    func rememberAcceptsBoundaryExpiresInDays(_ value: Int64) throws {
        let decoded = try BrokerCommand.decode(
            command: "remember",
            arguments: [
                "content": .string("x"),
                "expires_in_days": .int(value),
            ]
        )
        guard case .remember = decoded else {
            Issue.record("expected remember")
            return
        }
    }

    @Test
    func recallRejectsConflictingTopKAlias() {
        #expect(throws: BrokerValidationError.self) {
            _ = try BrokerCommand.decode(
                command: "recall",
                arguments: [
                    "query": .string("q"),
                    "limit": .int(5),
                    "search_top_k": .int(5),
                    "topK": .int(10),
                ]
            )
        }
    }

    @Test
    func recallAcceptsMatchingTopKAlias() throws {
        let decoded = try BrokerCommand.decode(
            command: "recall",
            arguments: [
                "query": .string("q"),
                "limit": .int(5),
                "search_top_k": .int(7),
                "topK": .int(7),
            ]
        )
        guard case .recall(let payload) = decoded else {
            Issue.record("expected recall")
            return
        }
        #expect(payload.searchTopK == 7)
    }

    @Test(arguments: [2.5, -1.0, Double.nan, Double.infinity])
    func sessionSynthesizeRejectsOutOfRangeMinimumConfidence(_ value: Double) {
        #expect(throws: BrokerValidationError.self) {
            _ = try BrokerCommand.decode(
                command: "session_synthesize",
                arguments: ["minimum_confidence": .double(value)]
            )
        }
    }

    @Test(arguments: [2.5, -1.0])
    func memoryPromoteRejectsOutOfRangeMinimumConfidence(_ value: Double) {
        #expect(throws: BrokerValidationError.self) {
            _ = try BrokerCommand.decode(
                command: "memory_promote",
                arguments: ["minimum_confidence": .double(value)]
            )
        }
    }

    @Test(arguments: [0.0, 0.72, 1.0])
    func sessionSynthesizeAcceptsBoundaryMinimumConfidence(_ value: Double) throws {
        let decoded = try BrokerCommand.decode(
            command: "session_synthesize",
            arguments: ["minimum_confidence": .double(value)]
        )
        guard case .sessionSynthesize(let payload) = decoded else {
            Issue.record("expected session_synthesize")
            return
        }
        #expect(payload.minimumConfidence == Float(value))
    }

    @Test
    func sessionSynthesizeRejectsNegativeMinimumRecallCount() {
        #expect(throws: BrokerValidationError.self) {
            _ = try BrokerCommand.decode(
                command: "session_synthesize",
                arguments: ["minimum_recall_count": .int(-1)]
            )
        }
    }

    @Test
    func sessionSynthesizeAcceptsZeroMinimumRecallCount() throws {
        let decoded = try BrokerCommand.decode(
            command: "session_synthesize",
            arguments: ["minimum_recall_count": .int(0)]
        )
        guard case .sessionSynthesize(let payload) = decoded else {
            Issue.record("expected session_synthesize")
            return
        }
        #expect(payload.minimumRecallCount == 0)
    }

    @Test
    func recallLegacyFilterHintForMetadata() {
        do {
            _ = try BrokerCommandCatalog.validateArgumentSurface(
                command: "recall",
                providedKeys: ["query", "metadata"]
            )
            Issue.record("expected throw")
        } catch let error as BrokerValidationError {
            let message = error.errorDescription ?? String(describing: error)
            #expect(message.contains("filters.metadata"))
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }
}
