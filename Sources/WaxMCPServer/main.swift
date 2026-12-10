#if MCPServer
import ArgumentParser
import Dispatch
import Foundation
import MCP
import Wax
import WaxCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

#if MiniLMEmbeddings && canImport(WaxVectorSearchMiniLM) && canImport(CoreML)
import WaxVectorSearchMiniLM
#endif

#if ArcticEmbeddings && canImport(WaxVectorSearchArctic) && canImport(CoreML)
import WaxVectorSearchArctic
#endif

enum WaxMCPServerMetadata {
    static let version = WaxReleaseInfo.version
}

/// The transport a `Server` serves. Behaviour that differs by transport
/// reads it from here, never from the spelling of a connection key.
enum MCPServedTransport: Sendable, Equatable {
    case stdio
    case http

    /// A stdio server is launched by the host inside the workspace it serves,
    /// so its working directory is an allowed path root. An HTTP server is
    /// shared, so its working directory never is.
    var includesProcessDirectory: Bool { self == .stdio }

    /// Unique per process. The key is the auto-session's broker `run_id` and
    /// transport conversation id, so a shared literal would put every stdio
    /// server (one per editor window) into one session, and each one's exit
    /// would close it under the others.
    static func makeStdioConnectionKey() -> String {
        "stdio-\(UUID().uuidString)"
    }
}

@available(macOS 10.15, macCatalyst 13, iOS 13, tvOS 13, watchOS 6, *)
struct WaxMCPServerCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "wax-mcp",
        abstract: "MCP server exposing Wax memory tools over stdio or HTTP.",
        version: WaxMCPServerMetadata.version
    )

    @Option(name: .customLong("store-path"), help: "Path to the Wax memory store (.wax)")
    var storePath = "~/.wax/memory.wax"

    @Option(name: .customLong("session-root"), help: "Directory for broker-managed virtual session stores. Custom --store-path values isolate a private session root unless this flag or WAX_SESSION_ROOT / WAX_SESSION_ROOT_DIR is set.")
    var sessionRoot = AgentBrokerPathing.defaultSessionRootPath

    @Option(name: .customLong("license-key"), help: "Wax license key (fallback: WAX_LICENSE_KEY)")
    var licenseKey: String?

    @Option(name: .customLong("embedder"), help: "Embedder for new stores: auto (default), minilm, arctic, or e5. auto picks e5 unless a store the broker serves is bound to MiniLM; existing stores keep the embedder that wrote them")
    var embedderChoice: String = "auto"

    @Flag(name: .customLong("no-embedder"), help: "Run in text-only mode without any embedder")
    var noEmbedder = false

    @Flag(name: .customLong("no-rerank"), help: "Keep recall in the broker's merged order instead of reranking hybrid recall with the built-in cross-encoder")
    var noRerank = false

    @Option(name: .customLong("transport"), help: "Transport to serve: stdio (default) or http.")
    var transport = "stdio"

    @Option(name: .customLong("http-host"), help: "HTTP bind host when --transport http is used.")
    var httpHost = "127.0.0.1"

    @Option(name: .customLong("http-port"), help: "HTTP bind port when --transport http is used.")
    var httpPort = 3000

    @Option(name: .customLong("http-endpoint"), help: "HTTP MCP endpoint path when --transport http is used.")
    var httpEndpoint = "/mcp"

    @Option(name: .customLong("http-max-body-bytes"), help: "Maximum accepted HTTP request body size.")
    var httpMaxBodyBytes = 1_048_576

    @Option(name: .customLong("http-auth-token"), help: "Bearer token every HTTP request must send once set, loopback included; required for non-loopback binds (fallback: WAX_MCP_HTTP_AUTH_TOKEN).")
    var httpAuthToken: String?

    @Flag(name: .customLong("no-http-viewer"), help: "Do not serve the local memory viewer at /viewer when --transport http is used.")
    var noHTTPViewer = false

    mutating func run() throws {
        signal(SIGPIPE, SIG_IGN)
        let command = self
        Task(priority: .userInitiated) {
            do {
                try await command.runServer()
                exitProcess(EXIT_SUCCESS)
            } catch let error as LicenseValidator.ValidationError {
                writeStderr(error.localizedDescription)
                exitProcess(EXIT_FAILURE)
            } catch {
                writeStderr("wax-mcp failed: \(error)")
                exitProcess(EXIT_FAILURE)
            }
        }

        dispatchMain()
    }

    private func runServer() async throws {
        let normalizedTransport = transport.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard normalizedTransport == "stdio" || normalizedTransport == "http" else {
            throw MCP.MCPError.invalidRequest("transport must be 'stdio' or 'http'")
        }
        let licenseEnabled = licenseValidationEnabled()
        if licenseEnabled {
            let resolvedLicense = normalizedLicense()
            // LicenseValidator is nonisolated — call directly, no MainActor hop needed.
            try LicenseValidator.validate(key: resolvedLicense)
        }

        var memoryConfig = OrchestratorConfig.default
        memoryConfig.enableStructuredMemory = featureFlagEnabled(
            "WAX_MCP_FEATURE_STRUCTURED_MEMORY",
            default: true
        )
        memoryConfig.enableAccessStatsScoring = featureFlagEnabled(
            "WAX_MCP_FEATURE_ACCESS_STATS",
            default: true
        )

        let currentExecutablePath = try resolveCurrentExecutablePath()
        let embedderTuning = CommandLineEmbedderRuntimeTuning.fromEnvironment()
        let brokerConfiguration = try AgentBrokerPathing.configuration(
            brokerExecutablePath: AgentBrokerPathing.resolveBrokerCLIPath(currentExecutablePath: currentExecutablePath),
            storePath: storePath,
            sessionRootPath: sessionRoot,
            embedderChoice: embedderChoice,
            noEmbedder: noEmbedder,
            requireVector: false,
            embedderTuning: embedderTuning,
            noRerank: noRerank
        )
        // Owned daemon prewarms the embedder in a background Task unless --no-embedder
        // (AgentBrokerClient no longer passes --skip-prewarm). First recall still waits
        // up to 30s if MiniLM is still loading.
        //
        // A failed start is not fatal: a server that exits leaves its host with no
        // memory tools for the whole session, while every tool call and the
        // keepalive below retry the start.
        do {
            _ = try await AgentBrokerClient.ensureAvailable(configuration: brokerConfiguration)
        } catch {
            writeStderr("wax-mcp: broker unavailable at startup; tool calls will retry: \(error)")
        }
        // The broker is shared by every server on this store, so no server stops
        // it on exit; it leaves on its own once idle. The keepalive holds it up
        // while this server runs and restarts it if it dies.
        let keepalive: Task<Void, Never>? = BrokerKeepalive.intervalSeconds().map { (interval: Double) in
            Task {
                await BrokerKeepalive.run(configuration: brokerConfiguration, intervalSeconds: interval) { (error: any Error) in
                    writeStderr("wax-mcp: broker keepalive failed: \(error)")
                }
            }
        }
        defer { keepalive?.cancel() }
        let structuredMemoryEnabled = memoryConfig.enableStructuredMemory

        let activeToolNames = ToolSchemas.tools(structuredMemoryEnabled: memoryConfig.enableStructuredMemory)
            .map(\.name)

        writeStderr(
            "wax-mcp config: broker=\"\(brokerConfiguration.socketPath)\" store=\"\(brokerConfiguration.storePath)\" " +
                "transport=\(normalizedTransport) " +
                "structuredMemory=\(memoryConfig.enableStructuredMemory) " +
                "accessStatsScoring=\(memoryConfig.enableAccessStatsScoring) " +
                "licenseValidation=\(licenseEnabled) " +
                "vectorSearch=\(!noEmbedder) " +
                "embedder=\(noEmbedder ? "text-only" : embedderChoice.lowercased()) " +
                "rerank=\(!noRerank)"
        )
        writeStderr("wax-mcp toolset: \(activeToolNames.joined(separator: ","))")

        let serverVersion = WaxMCPServerMetadata.version
        writeStderr("wax-mcp v\(serverVersion) starting")
        switch normalizedTransport {
        case "stdio":
            let connectionKey = MCPServedTransport.makeStdioConnectionKey()
            let server = await makeServer(
                version: serverVersion,
                brokerConfiguration: brokerConfiguration,
                structuredMemoryEnabled: structuredMemoryEnabled,
                transport: .stdio,
                connectionKey: connectionKey
            )
            let signalSources = installSignalHandlers {
                await server.stop()
            }

            var runError: Error?
            do {
                let transport = GracefulStdioTransport()
                let launchEnvironment = ProcessInfo.processInfo.environment
                try await server.start(transport: transport) { clientInfo, _ in
                    MCPStdioHostConversation.adopt(
                        connectionKey: connectionKey,
                        clientName: clientInfo.name,
                        clientVersion: clientInfo.version,
                        environment: launchEnvironment
                    )
                }
                await server.waitUntilCompleted()
            } catch {
                runError = error
            }

            _ = await MCPTransportTeardown.checkpointBoundTransportSession(
                connectionKey: connectionKey,
                reason: .stdioEOF,
                perform: MCPTransportTeardown.boundedPerform(
                    configuration: brokerConfiguration
                )
            )
            MCPRootsProviderRegistry.shared.remove(key: connectionKey)
            MCPStickyAttributionRegistry.shared.remove(for: connectionKey)
            for source in signalSources { source.cancel() }
            await server.stop()

            if let runError {
                throw runError
            }

        case "http":
            let app = MCPHTTPApplication(
                configuration: .init(
                    host: httpHost,
                    port: httpPort,
                    endpoint: httpEndpoint,
                    maxRequestBodyBytes: httpMaxBodyBytes,
                    authToken: normalizedHTTPAuthToken()
                ),
                viewer: noHTTPViewer ? nil : MCPMemoryViewer(brokerConfiguration: brokerConfiguration),
                onTransportTeardown: MCPTransportTeardown.makeHTTPCallback(
                    configuration: brokerConfiguration
                ),
                serverFactory: { sessionID, transport in
                    let server = await makeServer(
                        version: serverVersion,
                        brokerConfiguration: brokerConfiguration,
                        structuredMemoryEnabled: structuredMemoryEnabled,
                        transport: .http,
                        connectionKey: sessionID
                    )
                    return server
                }
            )
            let signalSources = installSignalHandlers {
                await app.stop()
            }
            defer {
                for source in signalSources { source.cancel() }
            }
            writeStderr("wax-mcp HTTP listening on http://\(httpHost):\(httpPort)\(httpEndpoint)")
            if !noHTTPViewer {
                writeStderr("wax-mcp memory viewer at http://\(httpHost):\(httpPort)\(MCPMemoryViewer.pagePath)")
            }
            try await app.start()

        default:
            break
        }
    }

    private func makeServer(
        version: String,
        brokerConfiguration: AgentBrokerConfiguration,
        structuredMemoryEnabled: Bool,
        transport: MCPServedTransport,
        connectionKey: String?
    ) async -> Server {
        let server = Server(
            name: "wax-mcp",
            version: version,
            instructions: MCPAgentInstructions.text(
                version: version,
                profile: MCPToolProfile.fromEnvironment()
            ),
            capabilities: .init(tools: .init(listChanged: false)),
            configuration: .default
        )
        if let connectionKey {
            let rootsGate = MCPRootsFetchGate()
            MCPRootsProviderRegistry.shared.remember(key: connectionKey) {
                await MCPRootsFetcher.fetchRoots(server: server, gate: rootsGate)
            }
        }
        let context = connectionKey.flatMap {
            MCPHTTPConnectionContextRegistry.shared.current(sessionID: $0)
        } ?? connectionKey.map { MCPConnectionContext(transportKey: $0) }
        if let connectionKey, let context,
           MCPHTTPConnectionContextRegistry.shared.current(sessionID: connectionKey) == nil {
            MCPHTTPConnectionContextRegistry.shared.remember(sessionID: connectionKey, context: context)
        }
        await WaxMCPTools.register(
            on: server,
            brokerConfiguration: brokerConfiguration,
            structuredMemoryEnabled: structuredMemoryEnabled,
            transport: transport,
            connectionKey: connectionKey,
            connectionContext: context
        )
        return server
    }

    private func normalizedLicense() -> String? {
        if let licenseKey {
            return licenseKey
        }
        return ProcessInfo.processInfo.environment["WAX_LICENSE_KEY"]
    }

    private func normalizedHTTPAuthToken() -> String? {
        HTTPAuthPolicy.normalizedToken(httpAuthToken)
            ?? HTTPAuthPolicy.normalizedToken(ProcessInfo.processInfo.environment["WAX_MCP_HTTP_AUTH_TOKEN"])
    }

    private func licenseValidationEnabled() -> Bool {
        featureFlagEnabled("WAX_MCP_FEATURE_LICENSE", default: false)
    }

    private func featureFlagEnabled(_ key: String, default defaultValue: Bool) -> Bool {
        let env = ProcessInfo.processInfo.environment
        guard let raw = env[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty
        else {
            return defaultValue
        }

        switch raw.lowercased() {
        case "1", "true", "yes", "on":
            return true
        case "0", "false", "no", "off":
            return false
        default:
            return defaultValue
        }
    }

    private func resolveCurrentExecutablePath() throws -> String {
        guard let raw = CommandLine.arguments.first else {
            throw MCP.MCPError.internalError("Unable to resolve current executable path")
        }
        if raw.contains("/") {
            return URL(fileURLWithPath: raw).resolvingSymlinksInPath().standardizedFileURL.path
        }
        if let resolved = resolveExecutableOnPath(named: raw) {
            return resolved.path
        }
        let currentDirectory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        return currentDirectory.appendingPathComponent(raw).standardizedFileURL.path
    }

}

private func resolveExecutableOnPath(named executable: String) -> URL? {
    let pathEntries = (ProcessInfo.processInfo.environment["PATH"] ?? "")
        .split(separator: ":", omittingEmptySubsequences: false)
        .map(String.init)

    let fileManager = FileManager.default
    for entry in pathEntries {
        let directoryURL = entry.isEmpty
            ? URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            : URL(fileURLWithPath: entry, isDirectory: true)
        let candidate = directoryURL.appendingPathComponent(executable)
        guard fileManager.isExecutableFile(atPath: candidate.path) else { continue }
        return candidate.resolvingSymlinksInPath().standardizedFileURL
    }
    return nil
}

/// First SIGINT/SIGTERM shuts down gracefully; any later one forces exit so
/// a wedged teardown never needs SIGKILL.
final class MCPShutdownSignalLatch: @unchecked Sendable {
    enum Action: Equatable {
        case graceful
        case forceExit
    }

    private let lock = NSLock()
    private var received = 0

    func record() -> Action {
        lock.lock()
        defer { lock.unlock() }
        received += 1
        return received == 1 ? .graceful : .forceExit
    }
}

private func installSignalHandlers(stop: @escaping @Sendable () async -> Void) -> [DispatchSourceSignal] {
    let latch = MCPShutdownSignalLatch()
    // ShutdownSignals sets SIG_IGN on Darwin only; Linux delivery is libdispatch's.
    return ShutdownSignals.observe(queue: .main) { sig in
        switch latch.record() {
        case .graceful:
            writeStderr("Received signal \(sig), shutting down gracefully… (send again to force exit)")
            Task { await stop() }
        case .forceExit:
            writeStderr("Received signal \(sig) again, forcing exit")
            // _exit: atexit handlers and stdio flushing may be what is wedged.
            _exit(128 + sig)
        }
    }
}

func writeStderr(_ message: String) {
    guard let data = (message + "\n").data(using: .utf8) else { return }
    // The throwing write: with SIGPIPE ignored, the legacy one raises an
    // uncatchable exception once the host closes the stderr pipe.
    try? FileHandle.standardError.write(contentsOf: data)
}

private func exitProcess(_ status: Int32) -> Never {
    exit(status)
}

WaxMCPServerCommand.main()
#else
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

let message = "wax-mcp requires the MCPServer trait. Build with --traits MCPServer.\n"
if let data = message.data(using: .utf8) {
    FileHandle.standardError.write(data)
}
exit(EXIT_FAILURE)
#endif
