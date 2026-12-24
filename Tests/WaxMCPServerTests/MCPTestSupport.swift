#if MCPServer
import Foundation
import MCP
import Testing
@testable import Wax
@testable import WaxBroker
import WaxCore
@testable import wax_mcp
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

private let waxMCPTestSignalSetup: Void = {
    // Process and broker peers can close while another parallel test is
    // finishing its request. Keep a broken pipe as EPIPE instead of killing
    // the shared Swift test runner with SIGPIPE.
    signal(SIGPIPE, SIG_IGN)
}()

func prepareWaxMCPTestProcessIO() {
    _ = waxMCPTestSignalSetup
}

func withAgentBrokerService<T>(
    _ body: (AgentBrokerService, URL) async throws -> T
) async throws -> T {
    prepareWaxMCPTestProcessIO()
    let rootURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("wax-broker-test-\(UUID().uuidString)", isDirectory: true)
    let storeURL = rootURL.appendingPathComponent("memory.wax")
    let sessionRootURL = rootURL.appendingPathComponent("sessions", isDirectory: true)
    try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: rootURL) }

    let service = try await AgentBrokerService(
        storePath: storeURL.path,
        sessionRootPath: sessionRootURL.path,
        noEmbedder: true,
        embedderChoice: "auto",
        requireVector: false
    )
    do {
        let result = try await body(service, sessionRootURL)
        try await service.close()
        return result
    } catch {
        try? await service.close()
        throw error
    }
}

func openTextOnlyMemory(
    at url: URL,
    structuredMemoryEnabled: Bool
) async throws -> MemoryOrchestrator {
    var config = OrchestratorConfig.default
    config.enableVectorSearch = false
    config.enableStructuredMemory = structuredMemoryEnabled
    config.chunking = .tokenCount(targetTokens: 8, overlapTokens: 2)
    config.rag = FastRAGConfig(
        maxContextTokens: 120,
        expansionMaxTokens: 60,
        snippetMaxTokens: 30,
        maxSnippets: 8,
        searchTopK: 20,
        searchMode: .textOnly
    )
    return try await MemoryOrchestrator(at: url, config: config)
}

func firstText(in result: CallTool.Result) -> String {
    for content in result.content {
        if case .text(text: let text, annotations: _, _meta: _) = content {
            return text
        }
    }
    return ""
}

func containsKeyRecursively(_ key: String, in value: Any) -> Bool {
    if let object = value as? [String: Any] {
        if object[key] != nil { return true }
        return object.values.contains { containsKeyRecursively(key, in: $0) }
    }
    if let array = value as? [Any] {
        return array.contains { containsKeyRecursively(key, in: $0) }
    }
    return false
}

func parseJSONText(in result: CallTool.Result) throws -> [String: Any] {
    let text = firstText(in: result)
    if let dict = decodeJSONObject(text) {
        return dict
    }
    for content in result.content {
        if case .resource(let resource, _, _) = content,
           let resourceText = resource.text,
           let dict = decodeJSONObject(resourceText) {
            return dict
        }
    }
    let preview = text.isEmpty ? "<empty>" : String(text.prefix(200))
    throw NSError(
        domain: "WaxMCPServerTests",
        code: 3,
        userInfo: [NSLocalizedDescriptionKey: "Result is not a JSON object: \(preview)"]
    )
}

func decodeJSONObject(_ text: String) -> [String: Any]? {
    guard !text.isEmpty, let data = text.data(using: .utf8),
          let object = try? JSONSerialization.jsonObject(with: data) else {
        return nil
    }
    return object as? [String: Any]
}

func parseJSONResource(in result: CallTool.Result, uriSuffix: String) throws -> [String: Any] {
    if let textPayload = try? parseJSONText(in: result) {
        return textPayload
    }
    for content in result.content {
        if case .resource(let resource, _, _) = content,
           resource.uri.hasSuffix(uriSuffix),
           let text = resource.text,
           let data = text.data(using: .utf8) {
            let object = try JSONSerialization.jsonObject(with: data)
            guard let dict = object as? [String: Any] else {
                throw NSError(domain: "WaxMCPServerTests", code: 6, userInfo: [NSLocalizedDescriptionKey: "Resource is not a JSON object"])
            }
            return dict
        }
    }
    throw NSError(domain: "WaxMCPServerTests", code: 7, userInfo: [NSLocalizedDescriptionKey: "Missing JSON resource with suffix '\(uriSuffix)'"])
}

func parseToolTextJSON(fromResponseLine line: String) throws -> [String: Any] {
    guard let data = line.data(using: .utf8) else {
        throw NSError(domain: "WaxMCPServerTests", code: 8, userInfo: [NSLocalizedDescriptionKey: "Invalid UTF-8 response line"])
    }
    let object = try JSONSerialization.jsonObject(with: data)
    guard let dict = object as? [String: Any],
          let result = dict["result"] as? [String: Any],
          let content = result["content"] as? [[String: Any]]
    else {
        throw NSError(domain: "WaxMCPServerTests", code: 9, userInfo: [NSLocalizedDescriptionKey: "Missing tool text payload"])
    }

    if let text = content.first(where: { ($0["type"] as? String) == "text" })?["text"] as? String,
       let textData = text.data(using: .utf8),
       let textObject = try? JSONSerialization.jsonObject(with: textData),
       let textDict = textObject as? [String: Any] {
        return textDict
    }

    if let resource = content.first(where: {
        ($0["type"] as? String) == "resource" &&
            ((($0["resource"] as? [String: Any])?["uri"] as? String)?.hasSuffix("tool/result") == true)
    })?["resource"] as? [String: Any],
       let text = resource["text"] as? String,
       let textData = text.data(using: .utf8),
       let resourceObject = try? JSONSerialization.jsonObject(with: textData),
       let resourceDict = resourceObject as? [String: Any] {
        return resourceDict
    }

    throw NSError(domain: "WaxMCPServerTests", code: 10, userInfo: [NSLocalizedDescriptionKey: "Tool payload is not a JSON object"])
}

func parseToolResourceJSON(fromResponseLine line: String, uriSuffix: String) throws -> [String: Any] {
    if let textPayload = try? parseToolTextJSON(fromResponseLine: line) {
        return textPayload
    }
    guard let data = line.data(using: .utf8) else {
        throw NSError(domain: "WaxMCPServerTests", code: 24, userInfo: [NSLocalizedDescriptionKey: "Invalid UTF-8 response line"])
    }
    let object = try JSONSerialization.jsonObject(with: data)
    guard let dict = object as? [String: Any],
          let result = dict["result"] as? [String: Any],
          let content = result["content"] as? [[String: Any]],
          let resource = content.first(where: {
              ($0["type"] as? String) == "resource" &&
              (($0["resource"] as? [String: Any])?["uri"] as? String)?.hasSuffix(uriSuffix) == true
          }),
          let resourceObject = resource["resource"] as? [String: Any],
          let text = resourceObject["text"] as? String,
          let textData = text.data(using: .utf8)
    else {
        throw NSError(domain: "WaxMCPServerTests", code: 25, userInfo: [NSLocalizedDescriptionKey: "Missing tool resource payload"])
    }

    let textObject = try JSONSerialization.jsonObject(with: textData)
    guard let textDict = textObject as? [String: Any] else {
        throw NSError(domain: "WaxMCPServerTests", code: 26, userInfo: [NSLocalizedDescriptionKey: "Tool resource payload is not a JSON object"])
    }
    return textDict
}

func requireString(_ object: [String: Any], key: String) throws -> String {
    guard let value = object[key] as? String, !value.isEmpty else {
        throw NSError(domain: "WaxMCPServerTests", code: 4, userInfo: [NSLocalizedDescriptionKey: "Missing string key '\(key)'"])
    }
    return value
}

func requireObject(_ object: [String: Any], key: String) throws -> [String: Any] {
    guard let nested = object[key] as? [String: Any] else {
        throw NSError(
            domain: "WaxMCPServerTests",
            code: 20,
            userInfo: [NSLocalizedDescriptionKey: "Missing object value for key '\(key)'"]
        )
    }
    return nested
}

func requireJSONObject(_ value: Any) throws -> [String: Any] {
    guard let object = value as? [String: Any] else {
        throw NSError(
            domain: "WaxMCPServerTests",
            code: 21,
            userInfo: [NSLocalizedDescriptionKey: "Value is not a JSON object"]
        )
    }
    return object
}

func requireArray(_ object: [String: Any], key: String) throws -> [Any] {
    guard let array = object[key] as? [Any] else {
        throw NSError(
            domain: "WaxMCPServerTests",
            code: 22,
            userInfo: [NSLocalizedDescriptionKey: "Missing array value for key '\(key)'"]
        )
    }
    return array
}

func requireInt(_ object: [String: Any], key: String) throws -> Int {
    if let value = object[key] as? Int {
        return value
    }
    if let value = object[key] as? NSNumber {
        return value.intValue
    }
    throw NSError(domain: "WaxMCPServerTests", code: 5, userInfo: [NSLocalizedDescriptionKey: "Missing int key '\(key)'"])
}
#endif
