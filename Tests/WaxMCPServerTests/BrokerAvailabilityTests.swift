#if MCPServer
import Foundation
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

@Test
func agentBrokerResponseWireFormatMatchesLegacyShape() throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]

    let success = AgentBrokerResponse.success(
        id: "req-1",
        payload: .object(["status": .string("ok")])
    )
    #expect(
        String(data: try encoder.encode(success), encoding: .utf8)
            == #"{"id":"req-1","ok":true,"payload":{"status":"ok"},"shouldExit":false}"#
    )

    let successNoID = AgentBrokerResponse.success(payload: .object([:]), shouldExit: true)
    #expect(
        String(data: try encoder.encode(successNoID), encoding: .utf8)
            == #"{"ok":true,"payload":{},"shouldExit":true}"#
    )

    let failure = AgentBrokerResponse.failure(
        id: "req-2",
        payload: .object(["code": .string("bad_request")]),
        message: "unsupported argument"
    )
    #expect(
        String(data: try encoder.encode(failure), encoding: .utf8)
            == #"{"error":"unsupported argument","id":"req-2","ok":false,"payload":{"code":"bad_request"},"shouldExit":false}"#
    )

    let failureNoPayload = AgentBrokerResponse.failure(id: "req-3", message: "boom")
    #expect(
        String(data: try encoder.encode(failureNoPayload), encoding: .utf8)
            == #"{"error":"boom","id":"req-3","ok":false,"shouldExit":false}"#
    )

    let decoder = JSONDecoder()
    let decodedSuccess = try decoder.decode(
        AgentBrokerResponse.self,
        from: Data(#"{"id":"req-1","ok":true,"payload":{"status":"ok"},"shouldExit":false}"#.utf8)
    )
    #expect(decodedSuccess == success)

    let successNullPayload = AgentBrokerResponse.success(payload: .null)
    #expect(
        String(data: try encoder.encode(successNullPayload), encoding: .utf8)
            == #"{"ok":true,"payload":null,"shouldExit":false}"#
    )

    let decodedLegacyEmptyPayload = try decoder.decode(
        AgentBrokerResponse.self,
        from: Data(#"{"id":"req-4","ok":true,"shouldExit":false}"#.utf8)
    )
    #expect(decodedLegacyEmptyPayload.ok)
    #expect(decodedLegacyEmptyPayload.payload == nil)

    let decodedLegacyFailureWithoutError = try decoder.decode(
        AgentBrokerResponse.self,
        from: Data(#"{"id":"req-5","ok":false,"shouldExit":false}"#.utf8)
    )
    #expect(!decodedLegacyFailureWithoutError.ok)
    #expect(decodedLegacyFailureWithoutError.error == "Broker execution failed")
    #expect(decodedLegacyFailureWithoutError.payload == nil)

    let decodedFailure = try decoder.decode(
        AgentBrokerResponse.self,
        from: Data(
            #"{"id":"req-2","ok":false,"payload":{"code":"bad_request"},"error":"unsupported argument","shouldExit":false}"#.utf8
        )
    )
    #expect(decodedFailure == failure)
}

@Test
func brokerRejectsInvalidEmbedderChoice() async throws {
    let rootURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("wax-broker-invalid-embedder-\(UUID().uuidString)", isDirectory: true)
    let storeURL = rootURL.appendingPathComponent("memory.wax")
    let sessionRootURL = rootURL.appendingPathComponent("sessions", isDirectory: true)
    try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: rootURL) }

    do {
        let service = try await AgentBrokerService(
            storePath: storeURL.path,
            sessionRootPath: sessionRootURL.path,
            noEmbedder: false,
            embedderChoice: "definitelyInvalid",
            requireVector: false
        )
        try await service.close()
        Issue.record("invalid embedder choice should fail instead of falling back to MiniLM")
    } catch {
        #expect(error.localizedDescription.contains("Invalid embedder choice"))
        #expect(error.localizedDescription.contains("minilm"))
        #expect(error.localizedDescription.contains("arctic"))
    }
}

@Test
func isSocketLiveDistinguishesMissingStaleAndListeningSockets() throws {
    let root = URL(fileURLWithPath: "/tmp", isDirectory: true)
        .appendingPathComponent("wxsa-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let missing = root.appendingPathComponent("missing.sock").path
    #expect(!AgentBrokerClient.isSocketLive(socketPath: missing))

    let stale = root.appendingPathComponent("stale.sock").path
    try makeStaleUnixSocket(at: stale)
    #expect(FileManager.default.fileExists(atPath: stale))
    #expect(!AgentBrokerClient.isSocketLive(socketPath: stale))

    let live = root.appendingPathComponent("live.sock").path
    let listener = try bindAndListenUnixSocket(at: live)
    defer {
        close(listener)
        unlink(live)
    }
    #expect(AgentBrokerClient.isSocketLive(socketPath: live))
}

@Test
func ensureAvailableDoesNotUnlinkSocketOnConnectFailure() async throws {
    let root = URL(fileURLWithPath: "/tmp", isDirectory: true)
        .appendingPathComponent("wxsa-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let socketPath = root.appendingPathComponent("broker.sock").path
    try makeStaleUnixSocket(at: socketPath)

    do {
        _ = try await AgentBrokerClient.ensureAvailable(
            configuration: testBrokerConfiguration(root: root, socketPath: socketPath)
        )
        Issue.record("expected ensureAvailable to fail without a broker executable")
    } catch {
        #expect(error.localizedDescription.contains("not executable"))
    }

    #expect(FileManager.default.fileExists(atPath: socketPath))
}

@Test
func ensureAvailableReusesLiveBrokerWithoutStartingReplacement() async throws {
    let root = URL(fileURLWithPath: "/tmp", isDirectory: true)
        .appendingPathComponent("wxsa-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let socketPath = root.appendingPathComponent("broker.sock").path
    let listener = try bindAndListenUnixSocket(at: socketPath)
    defer {
        close(listener)
        unlink(socketPath)
    }

    let server = UnixStatsResponder(listener: listener)
    server.start(holdFirstRequest: false)
    defer { server.stop() }
    defer { server.reportRetries() }

    do {
        let started = try await AgentBrokerClient.ensureAvailable(
            configuration: testBrokerConfiguration(root: root, socketPath: socketPath)
        )
        #expect(started == false, "stub log:\n\(server.logText())")
    } catch {
        Issue.record("ensureAvailable threw \(error)\nstub log:\n\(server.logText())")
    }
}

@Test(.timeLimit(.minutes(2)))
func deadPeerWithLockStderrFailsFastWithSharingGuidance() async throws {
    let root = URL(fileURLWithPath: "/tmp", isDirectory: true)
        .appendingPathComponent("wxsa-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let canary = root.appendingPathComponent("lock-broker")
    try """
    #!/bin/sh
    echo "Error: Lock unavailable: timed out waiting for exclusive lock on store.wax after 2.00s" >&2
    exit 1
    """.write(to: canary, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: canary.path)

    var configuration = testBrokerConfiguration(
        root: root,
        socketPath: root.appendingPathComponent("broker.sock").path
    )
    configuration = AgentBrokerConfiguration(
        brokerExecutablePath: canary.path,
        storePath: configuration.storePath,
        sessionRootPath: configuration.sessionRootPath,
        socketPath: configuration.socketPath,
        embedderChoice: configuration.embedderChoice,
        noEmbedder: configuration.noEmbedder,
        requireVector: configuration.requireVector,
        embedderTuning: configuration.embedderTuning
    )

    // The dead peer must fail as soon as it exits, not wait out the start
    // deadline. The deadline is large so that a regression waiting on it
    // misses the bound below by a wide margin, however slow the host is.
    let startTimeoutSeconds: TimeInterval = 60
    let started = Date()
    do {
        _ = try await AgentBrokerClient.ensureAvailable(
            configuration: configuration,
            startTimeoutSecondsOverride: startTimeoutSeconds
        )
        Issue.record("expected lock contention to throw")
    } catch {
        #expect(Date().timeIntervalSince(started) < startTimeoutSeconds / 2)
        #expect(error.localizedDescription.contains("http://127.0.0.1:3000/mcp"))
        #expect(error.localizedDescription.contains("identical server settings"))
    }
}

@Test(.timeLimit(.minutes(1)))
func shortAttachPingTimeoutFallsThroughToLiveRetry() async throws {
    let root = URL(fileURLWithPath: "/tmp", isDirectory: true)
        .appendingPathComponent("wxsa-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let socketPath = root.appendingPathComponent("broker.sock").path
    let listener = try bindAndListenUnixSocket(at: socketPath)
    defer {
        close(listener)
        unlink(socketPath)
    }

    let server = UnixStatsResponder(listener: listener)
    server.start(holdFirstRequest: true)
    defer { server.stop() }
    defer { server.reportRetries() }

    do {
        let started = try await AgentBrokerClient.ensureAvailable(
            configuration: testBrokerConfiguration(root: root, socketPath: socketPath)
        )
        #expect(started == false, "stub log:\n\(server.logText())")
    } catch {
        Issue.record("ensureAvailable threw \(error)\nstub log:\n\(server.logText())")
    }
}

@Test(.timeLimit(.minutes(2)))
func muteLiveSocketFailsFastWithoutStartingSecondDaemon() async throws {
    let root = URL(fileURLWithPath: "/tmp", isDirectory: true)
        .appendingPathComponent("wxsa-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let socketPath = root.appendingPathComponent("broker.sock").path
    let listener = try bindAndListenUnixSocket(at: socketPath)
    defer {
        close(listener)
        unlink(socketPath)
    }

    let startedAt = Date()
    do {
        _ = try await AgentBrokerClient.ensureAvailable(
            configuration: testBrokerConfiguration(root: root, socketPath: socketPath)
        )
        Issue.record("expected mute live socket to fail")
    } catch {
        // A mute socket costs two pings capped at 5s each. A regression that
        // waits the full response timeout on either ping misses this bound.
        let elapsed = Date().timeIntervalSince(startedAt)
        #expect(elapsed < AgentBrokerClient.responseTimeoutSeconds)
        #expect(error.localizedDescription.contains("did not answer"))
        #expect(error.localizedDescription.contains("not starting a second daemon")
            || error.localizedDescription.contains("Not starting a second daemon"))
        #expect(error.localizedDescription.contains("committed=false"))
        #expect(error.localizedDescription.contains("conversation_id"))
        #expect(error.localizedDescription.contains("Restart wax-mcp") || error.localizedDescription.contains("launchctl"))
    }
}

/// A broker from a build without `ping` rejects it as an unknown command. The
/// client must fall back to `stats` and reuse that broker, not call it mute.
@Test
func availabilityCheckFallsBackToStatsForABrokerWithoutPing() async throws {
    let root = URL(fileURLWithPath: "/tmp", isDirectory: true)
        .appendingPathComponent("wxsp-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let socketPath = root.appendingPathComponent("broker.sock").path
    let listener = try bindAndListenUnixSocket(at: socketPath)
    let responder = Thread {
        while true {
            let client = accept(listener, nil, nil)
            guard client >= 0 else { return }
            var buffer = Data()
            var chunk = [UInt8](repeating: 0, count: 4096)
            while !buffer.contains(0x0A) {
                let count = read(client, &chunk, chunk.count)
                guard count > 0 else { break }
                buffer.append(contentsOf: chunk.prefix(count))
            }
            let line = buffer.prefix { $0 != 0x0A }
            let request = try? JSONDecoder().decode(AgentBrokerRequest.self, from: Data(line))
            let response: AgentBrokerResponse = request?.command == "stats"
                ? .success(id: request?.id, payload: .object([:]))
                : .failure(id: request?.id, message: "Unknown broker command '\(request?.command ?? "")'.")
            if var reply = try? JSONEncoder().encode(response) {
                reply.append(0x0A)
                _ = reply.withUnsafeBytes { write(client, $0.baseAddress, $0.count) }
            }
            close(client)
        }
    }
    responder.start()
    defer {
        shutdown(listener, SHUT_RDWR)
        close(listener)
        unlink(socketPath)
    }

    let started = try await AgentBrokerClient.ensureAvailable(
        configuration: testBrokerConfiguration(root: root, socketPath: socketPath)
    )
    #expect(started == false)
}

@Test
func brokerCLIPathResolvesSiblingWhenLaunchedViaPath() throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("wax-broker-path-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let cliPath = tempDir.appendingPathComponent("wax-cli")
    let mcpPath = tempDir.appendingPathComponent("wax-mcp")
    try "#!/bin/sh\nexit 0\n".write(to: cliPath, atomically: true, encoding: .utf8)
    try "#!/bin/sh\nexit 0\n".write(to: mcpPath, atomically: true, encoding: .utf8)
    guard chmod(cliPath.path, 0o755) == 0, chmod(mcpPath.path, 0o755) == 0 else {
        throw NSError(domain: "WaxMCPServerTests", code: 41, userInfo: [NSLocalizedDescriptionKey: "Failed to make test executables"])
    }

    // Inject PATH instead of mutating the process environment: a global
    // `setenv("PATH")` races with every concurrently spawned child process.
    var environment = ProcessInfo.processInfo.environment
    let pathPrefix = tempDir.path
    environment["PATH"] = environment["PATH"].map { "\(pathPrefix):\($0)" } ?? pathPrefix

    let resolved = AgentBrokerPathing.resolveBrokerCLIPath(
        currentExecutablePath: "wax-mcp",
        environment: environment
    )
    #expect(resolved == cliPath.path)
}

#if canImport(Darwin)
private let testUnixStreamSocketType: Int32 = SOCK_STREAM
#else
private let testUnixStreamSocketType: Int32 = Int32(SOCK_STREAM.rawValue)
#endif

private func testBrokerConfiguration(root: URL, socketPath: String) -> AgentBrokerConfiguration {
    AgentBrokerConfiguration(
        brokerExecutablePath: "/nonexistent/wax-cli-must-not-start",
        storePath: root.appendingPathComponent("memory.wax").path,
        sessionRootPath: root.appendingPathComponent("sessions").path,
        socketPath: socketPath,
        embedderChoice: "auto",
        noEmbedder: true,
        requireVector: false,
        embedderTuning: .fromEnvironment()
    )
}

private func bindAndListenUnixSocket(at path: String) throws -> Int32 {
    let fd = socket(AF_UNIX, testUnixStreamSocketType, 0)
    guard fd >= 0 else {
        throw TestUnixSocketError("socket: \(String(cString: strerror(errno)))")
    }

    var address = sockaddr_un()
    #if canImport(Darwin)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    #endif
    address.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = Array(path.utf8)
    guard pathBytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
        close(fd)
        throw TestUnixSocketError("path too long: \(path)")
    }
    withUnsafeMutableBytes(of: &address.sun_path) { buffer in
        buffer.initializeMemory(as: CChar.self, repeating: 0)
        for (index, byte) in pathBytes.enumerated() {
            buffer[index] = byte
        }
    }

    let bindResult = withUnsafePointer(to: &address) { pointer -> Int32 in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
            bind(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard bindResult == 0 else {
        close(fd)
        throw TestUnixSocketError("bind: \(String(cString: strerror(errno)))")
    }
    guard listen(fd, 16) == 0 else {
        close(fd)
        unlink(path)
        throw TestUnixSocketError("listen: \(String(cString: strerror(errno)))")
    }
    return fd
}

private func makeStaleUnixSocket(at path: String) throws {
    let fd = try bindAndListenUnixSocket(at: path)
    close(fd)
}

private struct TestUnixSocketError: Error, CustomStringConvertible {
    let message: String
    init(_ message: String) { self.message = message }
    var description: String { message }
}

private final class UnixStatsResponder: @unchecked Sendable {
    private let listener: Int32
    private let lock = NSLock()
    private let ready = DispatchSemaphore(value: 0)
    private var stopped = false
    private var heldFDs: [Int32] = []
    private var holdFirstRequest = false
    private var heldFirstRequest = false
    // Every connection event, so a failure shows which branch the stub took.
    private let startedAt = DispatchTime.now().uptimeNanoseconds
    private var events: [String] = []
    private var eintrRetries = 0

    init(listener: Int32) {
        self.listener = listener
    }

    func logText() -> String {
        lock.withLock { events.joined(separator: "\n") }
    }

    /// One line per run, so CI output shows whether EINTR occurs at all. With
    /// WAX_TEST_REPORT_STUB_EINTR=1 a retry is also recorded as an issue.
    func reportRetries() {
        let (retries, count) = lock.withLock { (eintrRetries, events.count) }
        print("ATTACH_STUB: eintr_retries=\(retries) events=\(count)")
        if retries > 0, ProcessInfo.processInfo.environment["WAX_TEST_REPORT_STUB_EINTR"] == "1" {
            Issue.record("stub retried EINTR \(retries) times\n\(logText())")
        }
    }

    private func log(_ event: String) {
        let ms = Double(DispatchTime.now().uptimeNanoseconds - startedAt) / 1_000_000
        lock.withLock { events.append(String(format: "%9.3f ms ", ms) + event) }
    }

    private func countRetry(_ event: String) {
        lock.withLock { eintrRetries += 1 }
        log(event)
    }

    /// The socket's inode: an fd closed or reused under the stub reads EBADF or a new inode.
    private func identity(_ fd: Int32) -> String {
        var info = stat()
        guard fstat(fd, &info) == 0 else { return "fstat errno=\(errno)" }
        return "ino=\(info.st_ino)"
    }

    private func closeConnection(_ fd: Int32, reason: String, errno code: Int32 = 0) {
        log("close fd=\(fd) \(identity(fd)) reason=\(reason) errno=\(code)")
        close(fd)
    }

    func start(holdFirstRequest: Bool) {
        lock.lock()
        self.holdFirstRequest = holdFirstRequest
        lock.unlock()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            self.ready.signal()
            while true {
                guard !self.isStopped else { return }
                var descriptor = pollfd(fd: self.listener, events: Int16(POLLIN), revents: 0)
                let pollResult = poll(&descriptor, 1, 50)
                if pollResult == 0 { continue }
                if pollResult < 0 {
                    let code = errno
                    if code == EINTR {
                        self.countRetry("listener poll EINTR")
                        continue
                    }
                    self.log("listener poll failed errno=\(code); responder exits")
                    return
                }
                let client = accept(self.listener, nil, nil)
                if client < 0 {
                    let code = errno
                    if code == EINTR {
                        self.countRetry("accept EINTR")
                        continue
                    }
                    self.log("accept failed errno=\(code); responder exits")
                    return
                }
                self.log("accept fd=\(client) \(self.identity(client))")
                self.handle(client: client)
            }
        }
        ready.wait()
    }

    func stop() {
        lock.lock()
        stopped = true
        let held = heldFDs
        heldFDs.removeAll()
        lock.unlock()
        for fd in held {
            closeConnection(fd, reason: "stop (held)")
        }
    }

    private var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    private func handle(client: Int32) {
        // The bound only catches a hang. The client's ping is written from a shared
        // blocking pool that can lag by seconds under `--parallel`; a 2s window made
        // the stub hang up first, so the ping looked unanswered. Liveness probes
        // close right after connecting and end this wait at once.
        var descriptor = pollfd(fd: client, events: Int16(POLLIN), revents: 0)
        var pollResult: Int32
        repeat {
            pollResult = poll(&descriptor, 1, 30_000)
            if pollResult < 0, errno == EINTR {
                countRetry("poll EINTR fd=\(client)")
                continue
            }
            break
        } while true
        if pollResult <= 0 {
            closeConnection(client, reason: pollResult == 0 ? "poll timeout" : "poll failed", errno: errno)
            return
        }
        log("poll fd=\(client) revents=0x\(String(descriptor.revents, radix: 16))")

        var chunk = [UInt8](repeating: 0, count: 4096)
        var count: Int
        repeat {
            count = recv(client, &chunk, chunk.count, 0)
            if count < 0, errno == EINTR {
                countRetry("recv EINTR fd=\(client)")
                continue
            }
            break
        } while true
        if count <= 0 {
            closeConnection(client, reason: count == 0 ? "recv EOF" : "recv failed", errno: count == 0 ? 0 : errno)
            return
        }

        let shouldHold: Bool = {
            lock.lock()
            defer { lock.unlock() }
            if holdFirstRequest && !heldFirstRequest {
                heldFirstRequest = true
                heldFDs.append(client)
                return true
            }
            return false
        }()
        if shouldHold {
            log("held fd=\(client) bytes=\(count)")
            return
        }

        let response = AgentBrokerResponse.success(id: "__ping__", payload: .object([:]))
        guard let payload = try? JSONEncoder().encode(response) else {
            closeConnection(client, reason: "encode failed")
            return
        }
        var data = payload
        data.append(0x0A)
        let written = data.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            return write(client, base, data.count)
        }
        log("answered fd=\(client) request_bytes=\(count) written=\(written)/\(data.count)")
        closeConnection(client, reason: "answered", errno: written < 0 ? errno : 0)
    }
}
#endif
