#if MCPServer
import Foundation
import Testing
@testable import Wax
@testable import WaxBroker
import WaxCore
@testable import wax_mcp
import XCTest
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

final class MCPServerProcessHarness: @unchecked Sendable {
    struct BootstrapResult {
        let initialize: String
        let toolsList: String?
    }

    private let process = Process()
    private let stdinPipe = Pipe()
    private let stdoutPipe = Pipe()
    private let stderrPipe = Pipe()
    private let lock = NSLock()
    private var stdoutLines: [String] = []
    private var stdoutPending = Data()
    private var stderrPending = Data()
    private var stderrLines: [String] = []
    private let brokerConfiguration: AgentBrokerConfiguration
    private let harnessRootURL: URL
    private let harnessHomeURL: URL
    private let harnessBrokerRootURL: URL

    let storeURL: URL
    var brokerSessionRootURL: URL {
        URL(fileURLWithPath: brokerConfiguration.sessionRootPath, isDirectory: true)
    }
    var brokerSocketPath: String { brokerConfiguration.socketPath }

    var isRunning: Bool { process.isRunning }
    var processIdentifier: Int32 { process.processIdentifier }

    init(
        useRealEmbedder: Bool = false,
        storeURL: URL? = nil,
        extraArguments: [String] = [],
        isolateSessionRootEnv: Bool = true,
        currentDirectory: URL? = nil,
        extraEnvironment: [String: String] = [:]
    ) throws {
        prepareWaxMCPTestProcessIO()
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        self.storeURL = storeURL ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-mcp-process-\(UUID().uuidString)")
            .appendingPathExtension("wax")

        let executableURL = try Self.waxMCPBinaryURL(packageRoot: root)
        process.executableURL = executableURL
        var args = ["--store-path", self.storeURL.path]
        if !useRealEmbedder {
            args.append("--no-embedder")
        }
        args.append(contentsOf: extraArguments)
        process.arguments = args
        if let currentDirectory {
            process.currentDirectoryURL = currentDirectory
        }
        let envRoot = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("wmh-\(Self.stableTestHash(self.storeURL.path))", isDirectory: true)
        harnessRootURL = envRoot
        harnessHomeURL = envRoot.appendingPathComponent("h", isDirectory: true)
        harnessBrokerRootURL = envRoot.appendingPathComponent("b", isDirectory: true)
        try FileManager.default.createDirectory(at: harnessHomeURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: harnessBrokerRootURL, withIntermediateDirectories: true)
        let sessionRootPath = envRoot.appendingPathComponent("s", isDirectory: true).path
        var environment = ProcessInfo.processInfo.environment
        environment["HOME"] = harnessHomeURL.path
        environment["WAX_BROKER_DIR"] = harnessBrokerRootURL.path
        if isolateSessionRootEnv {
            environment["WAX_SESSION_ROOT_DIR"] = sessionRootPath
        } else {
            environment.removeValue(forKey: "WAX_SESSION_ROOT_DIR")
            environment.removeValue(forKey: "WAX_SESSION_ROOT")
        }
        environment["WAX_BROKER_IDLE_TIMEOUT_SECS"] = "1"
        environment.removeValue(forKey: "WAX_MCP_TOOLS")
        for (key, value) in extraEnvironment {
            environment[key] = value
        }
        process.environment = environment
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        brokerConfiguration = try AgentBrokerPathing.configuration(
            brokerExecutablePath: AgentBrokerPathing.resolveBrokerCLIPath(
                currentExecutablePath: executableURL.path
            ),
            storePath: self.storeURL.path,
            sessionRootPath: sessionRootPath,
            socketRootPath: harnessBrokerRootURL.path,
            embedderChoice: "minilm",
            noEmbedder: !useRealEmbedder
        )
    }

    func start() throws {
        try Self.setNonBlocking(stdoutPipe.fileHandleForReading.fileDescriptor)
        try Self.setNonBlocking(stderrPipe.fileHandleForReading.fileDescriptor)
        try process.run()
        Thread.sleep(forTimeInterval: 0.05)
    }

    func terminateIfNeeded() {
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil
        try? stdinPipe.fileHandleForWriting.close()
        if process.isRunning {
            process.terminate()
            let deadline = Date().addingTimeInterval(2)
            while process.isRunning, Date() < deadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
            if process.isRunning {
                Darwin.kill(process.processIdentifier, SIGKILL)
                let forceDeadline = Date().addingTimeInterval(1)
                while process.isRunning, Date() < forceDeadline {
                    Thread.sleep(forTimeInterval: 0.05)
                }
            }
        }
        try? shutdownBrokerIfRunning()
    }

    func sendJSONLine(_ object: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        stdinPipe.fileHandleForWriting.write(data)
        stdinPipe.fileHandleForWriting.write(Data([0x0A]))
    }

    /// Writes one JSON message with no trailing newline, like a script whose
    /// last write is not line-terminated.
    func sendUnterminatedJSON(_ object: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        stdinPipe.fileHandleForWriting.write(data)
    }

    func bootstrap(
        clientName: String,
        initializeID: Int = 1,
        includeToolsList: Bool = false,
        toolsListID: Int = 2,
        initializeTimeout: TimeInterval = 15,
        toolsListTimeout: TimeInterval = 15
    ) async throws -> BootstrapResult {
        try sendJSONLine([
            "jsonrpc": "2.0",
            "id": initializeID,
            "method": "initialize",
            "params": [
                "protocolVersion": "2024-11-05",
                "capabilities": [:],
                "clientInfo": ["name": clientName, "version": "1.0"],
            ],
        ])

        let initialize = try await waitForResponseLine(id: initializeID, timeout: initializeTimeout)
        try sendJSONLine([
            "jsonrpc": "2.0",
            "method": "notifications/initialized",
            "params": [:],
        ])

        if includeToolsList {
            try sendJSONLine([
                "jsonrpc": "2.0",
                "id": toolsListID,
                "method": "tools/list",
                "params": [:],
            ])
        }

        let toolsList = includeToolsList
            ? try await waitForResponseLine(id: toolsListID, timeout: toolsListTimeout)
            : nil
        return BootstrapResult(initialize: initialize, toolsList: toolsList)
    }

    func callTool(
        id: Int,
        name: String,
        arguments: [String: Any],
        timeout: TimeInterval = 10
    ) async throws -> String {
        try sendJSONLine([
            "jsonrpc": "2.0",
            "id": id,
            "method": "tools/call",
            "params": [
                "name": name,
                "arguments": arguments,
            ],
        ])
        return try await waitForResponseLine(id: id, timeout: timeout)
    }

    func closeInput() throws {
        try stdinPipe.fileHandleForWriting.close()
    }

    func sendSignal(_ signal: Int32) throws {
        guard process.processIdentifier > 0 else {
            throw NSError(domain: "MCPServerProcessHarness", code: 1)
        }
        Darwin.kill(process.processIdentifier, signal)
    }

    func waitForResponseLine(id: Int, timeout: TimeInterval = 5) async throws -> String {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            drainAvailableOutput()
            if let line = withLocked({ stdoutLines.first(where: { Self.responseLineMatchesID($0, id: id) }) }) {
                return line
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        let running = process.isRunning
        let (stderr, stdoutTail, terminationStatus) = withLocked {
            (
                stderrLines.joined(separator: "\n"),
                Array(stdoutLines.suffix(10)).joined(separator: "\n"),
                process.isRunning ? nil : process.terminationStatus
            )
        }
        throw NSError(
            domain: "MCPServerProcessHarness",
            code: 2,
            userInfo: [
                NSLocalizedDescriptionKey:
                    "Timed out waiting for response id \(id). " +
                    "running=\(running) terminationStatus=\(String(describing: terminationStatus)) " +
                    "stderr=\(stderr) stdoutTail=\(stdoutTail)"
            ]
        )
    }

    func waitForExit(timeout: TimeInterval = 5) async throws -> Int32 {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            drainAvailableOutput()
            if !process.isRunning {
                drainPipes()
                return process.terminationStatus
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw NSError(domain: "MCPServerProcessHarness", code: 3)
    }

    func waitForStderrContaining(_ needle: String, timeout: TimeInterval = 5) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            drainAvailableOutput()
            if withLocked({ stderrLines.joined(separator: "\n") }).contains(needle) {
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        let stderr = withLocked { stderrLines.joined(separator: "\n") }
        throw NSError(
            domain: "MCPServerProcessHarness",
            code: 5,
            userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for stderr containing '\(needle)'. stderr=\(stderr)"]
        )
    }

    private func drainPipes() {
        drainAvailableOutput()
    }

    private func drainAvailableOutput() {
        drainAvailableData(from: stdoutPipe.fileHandleForReading, toStdout: true)
        drainAvailableData(from: stderrPipe.fileHandleForReading, toStdout: false)
    }

    private func drainAvailableData(from handle: FileHandle, toStdout: Bool) {
        let fd = handle.fileDescriptor
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let bytesRead = read(fd, &buffer, buffer.count)
            if bytesRead > 0 {
                appendOutput(Data(buffer[..<bytesRead]), toStdout: toStdout)
                continue
            }
            if bytesRead == 0 {
                return
            }
            if errno == EAGAIN || errno == EWOULDBLOCK {
                return
            }
            return
        }
    }

    private func appendOutput(_ data: Data, toStdout: Bool) {
        lock.lock()
        defer { lock.unlock() }

        if toStdout {
            stdoutPending.append(data)
            Self.extractLines(from: &stdoutPending, into: &stdoutLines)
        } else {
            stderrPending.append(data)
            Self.extractLines(from: &stderrPending, into: &stderrLines)
        }
    }

    private func withLocked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private static func extractLines(from pending: inout Data, into target: inout [String]) {
        while let newline = pending.firstIndex(of: 0x0A) {
            let lineData = pending[..<newline]
            pending = pending[(newline + 1)...]
            guard !lineData.isEmpty, let line = String(data: lineData, encoding: .utf8) else { continue }
            target.append(line)
        }
    }

    private static func responseLineMatchesID(_ line: String, id: Int) -> Bool {
        guard let data = line.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let responseID = object["id"]
        else {
            return false
        }

        if let responseID = responseID as? Int {
            return responseID == id
        }
        if let responseID = responseID as? NSNumber {
            return responseID.intValue == id
        }
        if let responseID = responseID as? String {
            return responseID == String(id)
        }
        return false
    }

    static func waxMCPBinaryURLForTests(packageRoot: URL) throws -> URL {
        try waxMCPBinaryURL(packageRoot: packageRoot)
    }

    private static func waxMCPBinaryURL(packageRoot: URL) throws -> URL {
        let bundleDebugDir = Bundle(for: XCTestCase.self).bundleURL.deletingLastPathComponent()
        let candidates = [
            bundleDebugDir.appendingPathComponent("wax-mcp"),
            packageRoot.appendingPathComponent(".build/debug/wax-mcp"),
            packageRoot.appendingPathComponent(".build/arm64-apple-macosx/debug/wax-mcp"),
        ]

        for candidate in candidates where FileManager.default.isExecutableFile(atPath: candidate.path) {
            return candidate
        }

        let attempted = candidates.map(\.path).joined(separator: "\n")
        throw NSError(
            domain: "MCPServerProcessHarness",
            code: 4,
            userInfo: [NSLocalizedDescriptionKey: "Could not find wax-mcp binary. Tried:\n\(attempted)"]
        )
    }

    private static func stableTestHash(_ text: String) -> String {
        var hash: UInt64 = 14695981039346656037
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return String(hash, radix: 16)
    }

    private static func setNonBlocking(_ fileDescriptor: Int32) throws {
        let flags = fcntl(fileDescriptor, F_GETFL)
        guard flags >= 0 else {
            throw NSError(
                domain: "MCPServerProcessHarness",
                code: 6,
                userInfo: [NSLocalizedDescriptionKey: "Unable to read file status flags for fd \(fileDescriptor)"]
            )
        }
        guard fcntl(fileDescriptor, F_SETFL, flags | O_NONBLOCK) >= 0 else {
            throw NSError(
                domain: "MCPServerProcessHarness",
                code: 7,
                userInfo: [NSLocalizedDescriptionKey: "Unable to set nonblocking mode for fd \(fileDescriptor)"]
            )
        }
    }

    func stderrSnapshot() -> String {
        withLocked { stderrLines.joined(separator: "\n") }
    }

    func shutdownBrokerIfRunning(timeout: TimeInterval = 2) throws {
        guard FileManager.default.fileExists(atPath: brokerConfiguration.socketPath) else {
            return
        }

        try Self.sendBrokerShutdownSignal(socketPath: brokerConfiguration.socketPath)

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try brokerShutdownCompleted() {
                return
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }

    private func brokerShutdownCompleted() throws -> Bool {
        guard !FileManager.default.fileExists(atPath: brokerConfiguration.socketPath) else {
            return false
        }

        try StoreLockProbe.preflightExclusiveAccess(
            at: URL(fileURLWithPath: brokerConfiguration.storePath),
            timeout: .milliseconds(50)
        )
        return true
    }

    private static func sendBrokerRequest(
        _ request: AgentBrokerRequest,
        socketPath: String
    ) throws -> AgentBrokerResponse? {
        guard FileManager.default.fileExists(atPath: socketPath) else {
            return nil
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            return nil
        }
        defer { close(fd) }

        var address = sockaddr_un()
        #if canImport(Darwin)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        #endif
        address.sun_family = sa_family_t(AF_UNIX)

        let pathBytes = Array(socketPath.utf8)
        guard pathBytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            return nil
        }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.initializeMemory(as: CChar.self, repeating: 0)
            for (index, byte) in pathBytes.enumerated() {
                buffer[index] = byte
            }
        }

        let connectResult = withUnsafePointer(to: &address) { pointer -> Int32 in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                connect(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connectResult == 0 else {
            return nil
        }

        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let payload = try JSONEncoder().encode(request)
        handle.write(payload)
        handle.write(Data([0x0A]))
        shutdown(fd, SHUT_WR)

        let data = try handle.readToEnd() ?? Data()
        guard let line = String(data: data, encoding: .utf8)?
            .split(whereSeparator: \.isNewline)
            .map(String.init)
            .first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            return nil
        }

        return try JSONDecoder().decode(AgentBrokerResponse.self, from: Data(line.utf8))
    }

    private static func sendBrokerShutdownSignal(socketPath: String) throws {
        guard FileManager.default.fileExists(atPath: socketPath) else {
            return
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            return
        }
        defer { close(fd) }

        var address = sockaddr_un()
        #if canImport(Darwin)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        #endif
        address.sun_family = sa_family_t(AF_UNIX)

        let pathBytes = Array(socketPath.utf8)
        guard pathBytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            return
        }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.initializeMemory(as: CChar.self, repeating: 0)
            for (index, byte) in pathBytes.enumerated() {
                buffer[index] = byte
            }
        }

        let connectResult = withUnsafePointer(to: &address) { pointer -> Int32 in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                connect(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connectResult == 0 else {
            return
        }

        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let payload = try JSONEncoder().encode(AgentBrokerRequest(command: "shutdown"))
        handle.write(payload)
        handle.write(Data([0x0A]))
        shutdown(fd, SHUT_WR)
    }
}
#endif
