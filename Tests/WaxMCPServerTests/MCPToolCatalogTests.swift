#if MCPServer
import Foundation
import MCP
import Testing
@testable import Wax
@testable import WaxBroker
import WaxCore
@testable import wax_mcp

@Test
func toolsListContainsExpectedTools() {
    let expected: Set<String> = [
        "remember",
        "recall",
        "forget",
        "stats",
    ]
    let names = Set(
        ToolSchemas.tools(
            structuredMemoryEnabled: true,
            profile: .fromEnvironment([:])
        ).map(\.name)
    )
    #expect(MCPToolProfile.dailyNames == [
        "remember",
        "recall",
        "forget",
        "stats",
    ])
    #expect(MCPToolProfile.legacyNames == [
        "session_open",
        "remember",
        "recall",
        "session_close",
        "stats",
        "memory_get",
        "compact_context",
        "session_resume",
    ])
    #expect(names == expected)
    #expect(
        ToolSchemas.tools(structuredMemoryEnabled: true, profile: .daily).map(\.name)
            == MCPToolProfile.dailyNames
    )
    #expect(
        ToolSchemas.tools(structuredMemoryEnabled: true, profile: .legacy).map(\.name)
            == MCPToolProfile.legacyNames
    )
    #expect(names.count == 4)
    #expect(!names.contains("session_open"))
    #expect(!names.contains("memory_get"))
    #expect(!names.contains("memory_append"))
    #expect(!names.contains("promote"))
    #expect(!names.contains("memory_promote"))
    #expect(!names.contains("search"))
    #expect(!names.contains("flush"))
    #expect(!names.contains("memory_maintain"))
    #expect(!names.contains("sessions_prune"))
}

@Test
func mcpToolProfileFromEnvironmentSelectsDailyLegacyAndFull() {
    #expect(MCPToolProfile.fromEnvironment([:]) == .daily)
    #expect(MCPToolProfile.fromEnvironment(["WAX_MCP_TOOLS": "daily"]) == .daily)
    #expect(MCPToolProfile.fromEnvironment(["WAX_MCP_TOOLS": "legacy"]) == .legacy)
    #expect(MCPToolProfile.fromEnvironment(["WAX_MCP_TOOLS": "LEGACY"]) == .legacy)
    #expect(MCPToolProfile.fromEnvironment(["WAX_MCP_TOOLS": "full"]) == .full)
    #expect(MCPToolProfile.fromEnvironment(["WAX_MCP_TOOLS": "FULL"]) == .full)
    #expect(MCPToolProfile.fromEnvironment(["WAX_MCP_TOOLS": " full "]) == .full)
    #expect(MCPToolProfile.fromEnvironment(["WAX_MCP_TOOLS": "aliases"]) == .daily)
    let fullNames = Set(
        ToolSchemas.tools(
            structuredMemoryEnabled: true,
            profile: .fromEnvironment(["WAX_MCP_TOOLS": "full"])
        ).map(\.name)
    )
    #expect(fullNames.contains("memory_append"))
    #expect(fullNames.contains("promote"))
}

@Test
func allToolsIsTheFullPublishedCatalog() {
    #expect(ToolSchemas.allTools.map(\.name) == ToolSchemas.allPublishedTools.map(\.name))
    #expect(ToolSchemas.allTools.map(\.name).contains("memory_append"))
    #expect(ToolSchemas.allTools.map(\.name).contains("remember"))
}

@Test
func toolsListFullProfileContainsAliases() {
    let names = Set(ToolSchemas.tools(structuredMemoryEnabled: true, profile: .full).map(\.name))
    #expect(names.contains("memory_append"))
    #expect(names.contains("memory_search"))
    #expect(names.contains("memory_get"))
    #expect(names.contains("remember"))
    #expect(names.contains("recall"))
    #expect(names.contains("search"))
    #expect(names.contains("session_synthesize"))
    #expect(names.contains("memory_promote"))
    #expect(names.contains("promote"))
    #expect(names.contains("memory_health"))
    #expect(names.contains("knowledge_capture"))
    #expect(names.contains("corpus_search"))
    #expect(!names.contains("flush"))
    #expect(!names.contains("memory_maintain"))
    #expect(names.contains("stats"))
    #expect(names.contains("session_start"))
    #expect(names.contains("session_resume"))
    #expect(names.contains("session_end"))
    #expect(names.contains("session_close"))
    #expect(names.contains("session_open"))
    #expect(names.contains("handoff"))
    #expect(names.contains("handoff_latest"))
    #expect(names.contains("compact_context"))
    #expect(names.contains("markdown_export"))
    #expect(names.contains("markdown_sync"))
    #expect(names.contains("task_state_migrate"))
    #expect(names.contains("entity_upsert"))
    #expect(names.contains("fact_assert"))
    #expect(names.contains("fact_retract"))
    #expect(names.contains("facts_query"))
    #expect(names.contains("entity_resolve"))
    #expect(names.contains("forget"))
    #expect(names.count == ToolSchemas.allPublishedTools.count)
}

@Test
func dailyToolNamesAreSubsetOfPublicCatalog() {
    #expect(MCPToolProfile.dailyNameSet.isSubset(of: BrokerCommandCatalog.publicCommandNames))
}

@Test
func agentInstructionsDescribeDailyAndLegacySurfaces() {
    let daily = MCPAgentInstructions.text(version: "9.9.9", profile: .daily)
    #expect(daily.contains("server v9.9.9"))
    #expect(daily.contains("remember"))
    #expect(daily.contains("recall"))
    #expect(daily.contains("stats"))
    #expect(daily.contains("Do not invent a session_id"))
    #expect(daily.contains("auto-opens"))
    #expect(daily.contains("memory_id"))
    #expect(daily.contains("stored"))
    #expect(daily.contains("do not recall again"))
    #expect(daily.contains("proof"))
    #expect(daily.contains("checkout_status"))
    #expect(daily.contains("intent"))
    #expect(daily.contains("on_this_tree"))
    #expect(daily.contains("label, not a skip"))
    #expect(daily.contains("Do not treat intent as shipped"))
    #expect(daily.contains("Pass cwd only"))
    #expect(daily.contains("Do not close on Stop"))
    #expect(daily.contains("do not load a second lifecycle from a skill"))
    let dailyForbids = [
        "session_open",
        "memory_get",
        "compact_context",
        "session_resume",
        "session_close",
        "before you spawn",
        "task_state",
        "Person prefs are in person",
        "scope: durable",
        "leftover_reasons",
        "always pass cwd",
    ]
    for phrase in dailyForbids {
        if daily.contains(phrase) {
            Issue.record("daily instructions still mention \(phrase): \(daily)")
        }
    }
    for name in MCPToolProfile.dailyNames {
        #expect(daily.contains(name), "daily instructions must name \(name)")
    }

    let legacy = MCPAgentInstructions.text(version: "9.9.9", profile: .legacy)
    #expect(legacy.contains("WAX_MCP_TOOLS=legacy"))
    #expect(legacy.contains("Call session_open"))
    #expect(legacy.contains("handoff_latest"))
    #expect(legacy.contains("session_start"))
    #expect(legacy.contains("session_end"))
    #expect(legacy.contains("remaining_active"))
    #expect(legacy.contains("other_sessions_active"))
    #expect(legacy.contains("active_session_count"))
    #expect(!legacy.contains("or call handoff_latest first"))
    for name in MCPToolProfile.legacyNames {
        #expect(legacy.contains(name), "legacy instructions must name \(name)")
    }
    #expect(legacy.contains("memory_type selects the horizon"))
    #expect(legacy.contains("do not call memory_promote"))
    #expect(!legacy.contains("session_synthesize then memory_promote"))
    #expect(legacy.contains("The same agent_id+run_id resumes"))
    #expect(legacy.contains("exactly one live session"))
    #expect(legacy.contains("agent_id+resolved project rebinds"))
    #expect(legacy.contains("durable types stay durable even if session_id is present"))
    #expect(!legacy.contains("durable types must omit session_id"))
    #expect(legacy.contains("remember and memory_append inherit session_id unless scope=durable"))
    #expect(legacy.contains("Omit mode unless you need an override"))
    #expect(!legacy.contains("Prefer mode hybrid"))
}

@Test
func coreToolDescriptionsIncludeOperatorHints() {
    let tools = Dictionary(
        uniqueKeysWithValues: ToolSchemas.allPublishedTools.map { ($0.name, $0.description ?? "") }
    )
    #expect(tools["handoff_latest"]?.contains("Call first at session start") != true)
    #expect(tools["handoff_latest"]?.localizedCaseInsensitiveContains("latest handoff") == true)
    #expect(tools["session_start"]?.contains("Prefer `session_open`") == true
            || tools["session_start"]?.contains("Prefer session_open") == true)
    #expect(tools["session_open"]?.localizedCaseInsensitiveContains("one-shot") == true
            || tools["session_open"]?.localizedCaseInsensitiveContains("one call") == true)
    #expect(tools["session_open"]?.contains("handoff_latest then") != true)
    #expect(tools["remember"]?.contains("session_id") == true)
    if tools["remember"]?.contains("session_open") == true {
        Issue.record("remember description still mentions session_open: \(tools["remember"] ?? "")")
    }
    #expect(tools["recall"]?.contains("Preferred read path") == true)
    if tools["recall"]?.contains("session_open") == true {
        Issue.record("recall description still mentions session_open: \(tools["recall"] ?? "")")
    }
    #expect(tools["recall"]?.contains("Omit mode unless you need an override") == true)
    #expect(tools["recall"]?.contains("Default scope is the current project") == true)
    #expect(tools["recall"]?.contains("scope=global") == true)
    #expect(tools["search"]?.contains("Omit mode unless you need an override") == true)
    #expect(tools["search"]?.contains("Prefer mode hybrid") != true)
    #expect(tools["recall"]?.localizedCaseInsensitiveContains("optional session_id") == true)
    #expect(tools["recall"]?.localizedCaseInsensitiveContains("required uuid") != true)
    #expect(tools["remember"]?.localizedCaseInsensitiveContains("required uuid") != true)
    #expect(tools["session_open"]?.localizedCaseInsensitiveContains("required uuid") != true)
    for description in tools.values {
        #expect(description.localizedCaseInsensitiveContains("deferral") == false)
        #expect(description.localizedCaseInsensitiveContains("deferral-router") == false)
    }
    let recallScope = schemaPropertyDescription(ToolSchemas.waxRecall, property: "scope") ?? ""
    #expect(recallScope.contains("project (default)"))
    #expect(recallScope.contains("global searches the complete trusted local store"))
    #expect(recallScope.localizedCaseInsensitiveContains("deferral") == false)
    #expect(tools["handoff"]?.contains("end-of-session") == true)
}

@Test
func toolsListHonorsStructuredMemoryFlag() {
    let withStructuredMemory = Set(ToolSchemas.tools(structuredMemoryEnabled: true, profile: .full).map(\.name))
    let withoutStructuredMemory = Set(ToolSchemas.tools(structuredMemoryEnabled: false, profile: .full).map(\.name))
    #expect(withStructuredMemory.contains("facts_query"))
    #expect(!withoutStructuredMemory.contains("facts_query"))
    #expect(withStructuredMemory.contains("entity_upsert"))
    #expect(!withoutStructuredMemory.contains("entity_upsert"))
    #expect(!withoutStructuredMemory.contains("fact_assert"))
    #expect(!withoutStructuredMemory.contains("knowledge_capture"))
}

@Test
func toolSchemasStayWithinCommandCatalogSurface() {
    let tools = ToolSchemas.allPublishedTools
    let toolNames = Set(tools.map(\.name))
    #expect(toolNames == BrokerCommandCatalog.publicCommandNames)

    for tool in tools {
        guard let entry = BrokerCommandCatalog.entry(for: tool.name) else {
            Issue.record("Tool '\(tool.name)' is missing from the command catalog")
            continue
        }
        #expect(entry.exposure == .publicCommand)
        #expect(schemaPropertyNames(tool.inputSchema).isSubset(of: entry.acceptedArgumentKeys))
    }
}

@Test
func toolSchemaRegression() {
    let tools = ToolSchemas.allPublishedTools

    // No duplicate tool names
    let names = tools.map(\.name)
    let uniqueNames = Set(names)
    #expect(uniqueNames.count == names.count, "Duplicate tool names detected")

    // Every tool must have a non-empty name and description
    for tool in tools {
        #expect(!tool.name.isEmpty, "Tool has an empty name")
        #expect(!(tool.description ?? "").isEmpty, "Tool '\(tool.name)' has empty or nil description")
    }

    // Core tools must be present (regression: renaming or removing breaks clients)
    let requiredTools = ["memory_append", "memory_search", "memory_get", "remember", "recall", "search", "session_synthesize", "memory_promote", "promote", "memory_health", "knowledge_capture", "corpus_search", "stats", "session_resume", "compact_context", "markdown_export", "markdown_sync", "task_state_migrate"]
    for required in requiredTools {
        #expect(uniqueNames.contains(required), "Required tool '\(required)' is missing from schema")
    }

    // Tool inputSchemas must be well-formed objects, and tools with required inputs
    // must preserve those requirements in the published schema.
    let schemas: [(name: String, schema: Value, requiresNonEmptyFields: Bool)] = [
        ("memory_append", ToolSchemas.waxMemoryAppend, true),
        ("memory_search", ToolSchemas.waxMemorySearch, true),
        ("memory_get", ToolSchemas.waxMemoryGet, true),
        ("remember", ToolSchemas.waxRemember, true),
        // recall requires query only when ids/file are absent; decode enforces
        // that, so the schema lists no required field (checked below).
        ("recall", ToolSchemas.waxRecall, false),
        ("search", ToolSchemas.waxSearch, true),
        ("session_synthesize", ToolSchemas.waxSessionSynthesize, false),
        ("memory_promote", ToolSchemas.waxMemoryPromote, false),
        ("promote", ToolSchemas.waxPromote, false),
        ("memory_health", ToolSchemas.waxMemoryHealth, false),
        ("knowledge_capture", ToolSchemas.waxKnowledgeCapture, true),
        ("corpus_search", ToolSchemas.waxCorpusSearch, true),
        ("stats", ToolSchemas.waxStats, false),
        ("session_start", ToolSchemas.waxSessionStart, false),
        ("session_resume", ToolSchemas.waxSessionResume, false),
        ("session_end", ToolSchemas.waxSessionEnd, false),
        ("session_close", ToolSchemas.waxSessionClose, true),
        ("session_open", ToolSchemas.waxSessionOpen, false),
        ("handoff", ToolSchemas.waxHandoff, true),
        ("handoff_latest", ToolSchemas.waxHandoffLatest, false),
        ("compact_context", ToolSchemas.waxCompactContext, true),
        ("markdown_export", ToolSchemas.waxMarkdownExport, true),
        ("markdown_sync", ToolSchemas.waxMarkdownSync, true),
        ("task_state_migrate", ToolSchemas.waxTaskStateMigrate, true),
        ("entity_upsert", ToolSchemas.waxEntityUpsert, true),
        ("fact_assert", ToolSchemas.waxFactAssert, true),
        ("fact_retract", ToolSchemas.waxFactRetract, true),
        ("facts_query", ToolSchemas.waxFactsQuery, false),
        ("entity_resolve", ToolSchemas.waxEntityResolve, true),
        ("forget", ToolSchemas.waxForget, true),
    ]
    for (toolName, schema, requiresNonEmptyFields) in schemas {
        guard let obj = schema.objectValue else {
            Issue.record("Schema for '\(toolName)' is not an object")
            continue
        }
        if case .string(let typeVal) = obj["type"] {
            #expect(typeVal == "object", "Schema for '\(toolName)' has unexpected type '\(typeVal)'")
        } else {
            Issue.record("Schema for '\(toolName)' is missing 'type' field")
        }
        #expect(obj["properties"] != nil, "Schema for '\(toolName)' is missing 'properties'")
        if case .array(let required) = obj["required"] {
            if requiresNonEmptyFields {
                #expect(!required.isEmpty, "Schema for '\(toolName)' has no required fields")
            }
        } else {
            Issue.record("Schema for '\(toolName)' is missing 'required' array")
        }
    }

    let recallProperties = ToolSchemas.waxRecall.objectValue?["properties"]?.objectValue ?? [:]
    for key in ["query", "ids", "file"] {
        #expect(recallProperties[key] != nil, "recall schema must advertise \(key)")
    }

    for tool in ToolSchemas.tools(structuredMemoryEnabled: true, profile: .daily) {
        let required = schemaRequiredNames(tool.inputSchema)
        if tool.name == "session_close" {
            #expect(required.contains("content"), "session_close still requires handoff content")
            continue
        }
        #expect(
            required.contains("session_id") == false,
            "Daily tool '\(tool.name)' must not require a session UUID"
        )
    }
}

@Test
func recallSchemaExposesLegacyTopKAlias() {
    guard let obj = ToolSchemas.waxRecall.objectValue,
          case .object(let properties) = obj["properties"]
    else {
        Issue.record("recall schema is missing object properties")
        return
    }

    #expect(properties["search_top_k"] != nil)
    #expect(properties["topK"] != nil)
}

@Test
func schemasExposeVectorSearchMode() {
    let schemas = [
        ToolSchemas.waxRecall,
        ToolSchemas.waxSearch,
        ToolSchemas.waxMemorySearch,
        ToolSchemas.waxCorpusSearch,
        ToolSchemas.waxCompactContext,
    ]

    for schema in schemas {
        #expect(schemaEnum(schema, property: "mode") == ["text", "vector", "hybrid"])
    }
}

@Test
func searchAndRecallSchemasExposeLifecycleAndFrameIDFilters() {
    let requiredFilterProperties = [
        "include_deleted",
        "include_superseded",
        "frame_ids",
    ]

    for schema in [ToolSchemas.waxRecall, ToolSchemas.waxSearch] {
        guard let filterProperties = schemaNestedProperties(schema, property: "filters") else {
            Issue.record("search schema is missing filters properties")
            continue
        }
        for property in requiredFilterProperties {
            #expect(filterProperties[property] != nil, "Missing filters.\(property)")
        }
    }
}

@Test
func factAssertSchemaExposesVersionRelation() {
    #expect(schemaEnum(ToolSchemas.waxFactAssert, property: "relation") == ["sets", "updates", "extends", "retracts"])
}

@Test
func factAssertSchemaExposesEvidence() {
    guard case .object(let root) = ToolSchemas.waxFactAssert,
          case .object(let properties)? = root["properties"],
          case .object(let evidenceSchema)? = properties["evidence"],
          case .object(let itemSchema)? = evidenceSchema["items"],
          case .object(let itemProperties)? = itemSchema["properties"] else {
        Issue.record("fact_assert evidence schema is missing item properties")
        return
    }
    #expect(itemProperties["source_frame_id"] != nil)
    #expect(itemProperties["extractor_id"] != nil)
    #expect(itemProperties["extractor_version"] != nil)
    #expect(itemProperties["asserted_at_ms"] != nil)
}

@Test
func openClawPackageDeclaresSDKPeerDependency() throws {
    let packageRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let packageJSONURL = packageRoot
        .appendingPathComponent("Resources/openclaw/wax-memory-plugin/package.json")
    let data = try Data(contentsOf: packageJSONURL)
    let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let peerDependencies = try #require(json["peerDependencies"] as? [String: Any])
    let devDependencies = try #require(json["devDependencies"] as? [String: Any])

    #expect(peerDependencies["openclaw"] as? String == ">=2026.3.24-beta.2")
    #expect(devDependencies["openclaw"] as? String == ">=2026.3.24-beta.2")
}

private func schemaPropertyNames(_ schema: Value) -> Set<String> {
    guard case .object(let root) = schema,
          case .object(let properties)? = root["properties"]
    else {
        return []
    }
    return Set(properties.keys)
}

private func schemaRequiredNames(_ schema: Value) -> [String] {
    guard case .object(let root) = schema,
          case .array(let required)? = root["required"]
    else {
        return []
    }
    return required.compactMap { value in
        guard case .string(let name) = value else { return nil }
        return name
    }
}

private func schemaPropertyDescription(_ schema: Value, property: String) -> String? {
    guard case .object(let root) = schema,
          case .object(let properties)? = root["properties"],
          case .object(let propertySchema)? = properties[property],
          case .string(let description)? = propertySchema["description"]
    else {
        return nil
    }
    return description
}

private func schemaEnum(_ schema: Value, property: String) -> [String]? {
    guard case .object(let root) = schema,
          case .object(let properties)? = root["properties"],
          case .object(let propertySchema)? = properties[property],
          case .array(let values)? = propertySchema["enum"]
    else {
        return nil
    }
    return values.compactMap { value in
        guard case .string(let raw) = value else { return nil }
        return raw
    }
}

private func schemaNestedProperties(_ schema: Value, property: String) -> [String: Value]? {
    guard case .object(let root) = schema,
          case .object(let properties)? = root["properties"],
          case .object(let propertySchema)? = properties[property],
          case .object(let nestedProperties)? = propertySchema["properties"]
    else {
        return nil
    }
    return nestedProperties
}
#else
import Testing

@Test
func mcpServerTestsRequireTrait() {
    #expect(Bool(true))
}
#endif
