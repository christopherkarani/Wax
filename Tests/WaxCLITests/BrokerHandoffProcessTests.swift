#if os(macOS)
import Darwin
import Foundation
import Testing
@testable import Wax
@testable import WaxBroker
@testable import WaxCore
@testable import wax_cli

/// The upgrade lockout with real daemons: a broker of this build holds the store
/// under a socket current clients never look at, as one started by a session left
/// open across an upgrade does. A current client must take the store over without
/// losing what the old broker wrote, and a daemon that cannot lock the store must
/// say who holds it.
@Suite struct BrokerHandoffProcessTests {
    @Test(.timeLimit(.minutes(3)))
    func aCurrentClientTakesTheStoreOverFromABrokerOnAStaleSocket() async throws {
        let fixture = try HandoffFixture()
        defer { fixture.remove() }
        let client = try fixture.clientConfiguration()
        let stale = try fixture.launchDaemon(socketPath: fixture.staleSocketPath, like: client)
        defer { stale.stop() }
        let staleClient = fixture.handBuiltConfiguration(socketPath: fixture.staleSocketPath, like: client)
        try await fixture.waitUntilAnswering(staleClient, daemon: stale)

        let remembered = try await AgentBrokerClient.perform(
            request: AgentBrokerRequest(command: "remember", arguments: ["content": .string("\(fixture.token) before handoff")]),
            configuration: staleClient
        )
        #expect(remembered.ok, "remember failed: \(String(describing: remembered.error))")
        let framesBefore = try await fixture.frameCount(staleClient)
        #expect(framesBefore > 0)

        let started = try await AgentBrokerClient.ensureAvailable(configuration: client)
        defer { try? AgentBrokerClient.shutdownOwnedBrokerIfReachable(configuration: client) }
        #expect(started, "the client did not start its own broker")

        // The outdated broker shut down gracefully and let go of its socket.
        let exit = try await stale.waitForExit(seconds: 30)
        #expect(exit == 0, "the replaced broker exited with \(String(describing: exit)); stderr: \(stale.stderrText())")
        #expect(!FileManager.default.fileExists(atPath: fixture.staleSocketPath))

        let ping = try #require(try await AgentBrokerClient.probeOffPool(
            request: AgentBrokerRequest(command: "ping"),
            configuration: client,
            timeoutSeconds: 5
        ))
        let identityValue = try #require(ping.payload?.objectValue?[BrokerIdentity.payloadKey])
        let identity = try #require(BrokerIdentity(brokerValue: identityValue))
        #expect(identity.version == WaxReleaseInfo.version)
        #expect(identity.socketPath == client.socketPath)
        #expect(identity.settings == BrokerSettings(configuration: client))

        // Nothing the old broker committed was lost.
        #expect(try await fixture.frameCount(client) == framesBefore)
    }

    /// A session started with other flags (here another embedder choice) used to fail
    /// every call on the store lock while a current broker served the store. It now
    /// sends its requests to that broker, never stops it, and starts its own broker
    /// once that one is gone.
    @Test(.timeLimit(.minutes(3)))
    func aClientWithOtherSettingsAttachesToTheCurrentBrokerInsteadOfFailing() async throws {
        let fixture = try HandoffFixture()
        defer { fixture.remove() }
        let client = try fixture.clientConfiguration()
        let holder = try fixture.launchDaemon(
            socketPath: fixture.staleSocketPath,
            like: client,
            embedderChoice: "minilm"
        )
        defer { holder.stop() }
        let holderClient = fixture.handBuiltConfiguration(socketPath: fixture.staleSocketPath, like: client)
        try await fixture.waitUntilAnswering(holderClient, daemon: holder)
        let remembered = try await AgentBrokerClient.perform(
            request: AgentBrokerRequest(command: "remember", arguments: ["content": .string("\(fixture.token) via holder")]),
            configuration: holderClient
        )
        #expect(remembered.ok, "remember failed: \(String(describing: remembered.error))")
        let framesBefore = try await fixture.frameCount(holderClient)

        let started = try await AgentBrokerClient.ensureAvailable(configuration: client)
        #expect(!started, "the client started a second broker instead of attaching")
        #expect(holder.process.isRunning, "attaching stopped the other client's broker")
        #expect(AgentBrokerClient.resolvedConfiguration(client).socketPath == fixture.staleSocketPath)

        let viaClient = try await AgentBrokerClient.perform(
            request: AgentBrokerRequest(command: "remember", arguments: ["content": .string("\(fixture.token) via attached client")]),
            configuration: client
        )
        #expect(viaClient.ok, "attached remember failed: \(String(describing: viaClient.error))")
        #expect(try await fixture.frameCount(holderClient) > framesBefore)
        #expect(!FileManager.default.fileExists(atPath: client.socketPath))

        // The holder goes away: the client drops the attachment and starts its own.
        holder.stop()
        _ = try await holder.waitForExit(seconds: 30)
        let restarted = try await AgentBrokerClient.ensureAvailable(configuration: client)
        defer { try? AgentBrokerClient.shutdownOwnedBrokerIfReachable(configuration: client) }
        #expect(restarted, "the client did not start its own broker after the holder left")
        #expect(AgentBrokerClient.resolvedConfiguration(client).socketPath == client.socketPath)
    }

    @Test(.timeLimit(.minutes(3)))
    func aDaemonThatCannotLockTheStoreNamesTheBrokerHoldingIt() async throws {
        let fixture = try HandoffFixture()
        defer { fixture.remove() }
        let client = try fixture.clientConfiguration()
        let holder = try fixture.launchDaemon(socketPath: fixture.staleSocketPath, like: client)
        defer { holder.stop() }
        let holderClient = fixture.handBuiltConfiguration(socketPath: fixture.staleSocketPath, like: client)
        try await fixture.waitUntilAnswering(holderClient, daemon: holder)

        let second = try fixture.launchDaemon(socketPath: client.socketPath, like: client)
        defer { second.stop() }
        let status = try await second.waitForExit(seconds: 60)
        let stderr = second.stderrText()
        #expect(status != 0)
        #expect(stderr.contains("Lock unavailable"), "stderr: \(stderr)")
        #expect(stderr.contains("held by Wax broker \(WaxReleaseInfo.version)"), "stderr: \(stderr)")
        #expect(stderr.contains(fixture.staleSocketPath), "stderr: \(stderr)")
        #expect(stderr.contains("Restart the app or session"), "stderr: \(stderr)")
    }
}

private struct HandoffFixture {
    let root: URL
    let token = "handoff-\(UUID().uuidString.prefix(8).lowercased())"

    init() throws {
        // Short path: Unix socket paths are limited to about 104 bytes.
        root = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("wxho-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    var socketDirectory: String { root.appendingPathComponent("s").path }
    var staleSocketPath: String { root.appendingPathComponent("s/stale.sock").path }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }

    func clientConfiguration() throws -> AgentBrokerConfiguration {
        try AgentBrokerPathing.configuration(
            brokerExecutablePath: try builtProductPath(named: "wax-cli"),
            storePath: root.appendingPathComponent("memory.wax").path,
            sessionRootPath: root.appendingPathComponent("sessions").path,
            socketRootPath: socketDirectory,
            embedderChoice: "auto",
            noEmbedder: true,
            embedderTuning: CommandLineEmbedderRuntimeTuning(),
            environment: [:]
        )
    }

    /// The same settings at another socket, with no binary identity, as an old client holds.
    func handBuiltConfiguration(socketPath: String, like client: AgentBrokerConfiguration) -> AgentBrokerConfiguration {
        AgentBrokerConfiguration(
            brokerExecutablePath: client.brokerExecutablePath,
            storePath: client.storePath,
            sessionRootPath: client.sessionRootPath,
            socketPath: socketPath,
            embedderChoice: client.embedderChoice,
            noEmbedder: client.noEmbedder,
            requireVector: client.requireVector,
            embedderTuning: client.embedderTuning,
            noRerank: client.noRerank
        )
    }

    /// Launches a daemon with exactly the arguments a client with `client`'s settings passes.
    /// `embedderChoice` overrides the client's, for a daemon started with other settings.
    func launchDaemon(
        socketPath: String,
        like client: AgentBrokerConfiguration,
        embedderChoice: String? = nil
    ) throws -> HandoffDaemon {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: client.brokerExecutablePath)
        process.arguments = [
            "daemon",
            "--store-path", client.storePath,
            "--session-root", client.sessionRootPath,
            "--embedder", embedderChoice ?? client.embedderChoice,
            "--socket-path", socketPath,
            "--idle-timeout-secs", "300",
        ] + client.embedderTuning.daemonArguments() + ["--no-embedder"]
        process.environment = ProcessInfo.processInfo.environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let stderr = Pipe()
        process.standardError = stderr
        try process.run()
        return HandoffDaemon(process: process, stderr: stderr)
    }

    func waitUntilAnswering(_ configuration: AgentBrokerConfiguration, daemon: HandoffDaemon) async throws {
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline {
            if let reply = try? await AgentBrokerClient.probeOffPool(
                request: AgentBrokerRequest(command: "ping"),
                configuration: configuration,
                timeoutSeconds: 1
            ), reply.ok {
                return
            }
            guard daemon.process.isRunning else {
                throw HandoffTestError("daemon exited (\(daemon.process.terminationStatus)) before answering: \(daemon.stderrText())")
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw HandoffTestError("daemon never answered at \(configuration.socketPath)")
    }

    func frameCount(_ configuration: AgentBrokerConfiguration) async throws -> Int64 {
        let stats = try await AgentBrokerClient.perform(
            request: AgentBrokerRequest(command: "stats"),
            configuration: configuration
        )
        let object = try #require(stats.payload?.objectValue, "stats failed: \(String(describing: stats.error))")
        return (object["frameCount"]?.intValue ?? 0) + (object["pendingFrames"]?.intValue ?? 0)
    }
}

private final class HandoffDaemon: @unchecked Sendable {
    let process: Process
    private let stderr: Pipe
    private var stderrCache: String?

    init(process: Process, stderr: Pipe) {
        self.process = process
        self.stderr = stderr
    }

    /// Exit status, or nil if it did not exit within `seconds`.
    func waitForExit(seconds: TimeInterval) async throws -> Int32? {
        let deadline = Date().addingTimeInterval(seconds)
        while process.isRunning, Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        return process.isRunning ? nil : process.terminationStatus
    }

    /// Only once the process has exited, so the read cannot block on a live writer.
    func stderrText() -> String {
        guard !process.isRunning else { return "(still running)" }
        if let stderrCache { return stderrCache }
        let text = String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        stderrCache = text
        return text
    }

    func stop() {
        guard process.isRunning else { return }
        kill(process.processIdentifier, SIGTERM)
        let deadline = Date().addingTimeInterval(5)
        while process.isRunning, Date() < deadline { usleep(20_000) }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    }
}

private struct HandoffTestError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
#endif
