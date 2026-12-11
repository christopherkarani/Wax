import Foundation
import WaxCore

#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Darwin)
import Darwin
#endif

package enum AgentBrokerValue: Sendable, Equatable, Codable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([AgentBrokerValue])
    case object([String: AgentBrokerValue])

    package init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let boolValue = try? container.decode(Bool.self) {
            self = .bool(boolValue)
        } else if let intValue = try? container.decode(Int64.self) {
            self = .int(intValue)
        } else if let doubleValue = try? container.decode(Double.self) {
            self = .double(doubleValue)
        } else if let stringValue = try? container.decode(String.self) {
            self = .string(stringValue)
        } else if let arrayValue = try? container.decode([AgentBrokerValue].self) {
            self = .array(arrayValue)
        } else if let objectValue = try? container.decode([String: AgentBrokerValue].self) {
            self = .object(objectValue)
        } else {
            throw DecodingError.typeMismatch(
                AgentBrokerValue.self,
                .init(codingPath: decoder.codingPath, debugDescription: "Unsupported JSON value")
            )
        }
    }

    package func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let value):
            try container.encode(value)
        case .int(let value):
            try container.encode(value)
        case .double(let value):
            try container.encode(value)
        case .string(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        }
    }

    package var stringValue: String? {
        if case .string(let value) = self {
            return value
        }
        return nil
    }

    package var boolValue: Bool? {
        if case .bool(let value) = self {
            return value
        }
        return nil
    }

    package var intValue: Int64? {
        switch self {
        case .int(let value):
            return value
        case .double(let value):
            return Int64(exactly: value)
        default:
            return nil
        }
    }

    package var doubleValue: Double? {
        switch self {
        case .double(let value):
            return value
        case .int(let value):
            return Double(value)
        default:
            return nil
        }
    }

    package var arrayValue: [AgentBrokerValue]? {
        if case .array(let value) = self {
            return value
        }
        return nil
    }

    package var objectValue: [String: AgentBrokerValue]? {
        if case .object(let value) = self {
            return value
        }
        return nil
    }

    package static func from(_ value: String?) -> AgentBrokerValue {
        value.map(Self.string) ?? .null
    }

    package static func from(_ value: Bool?) -> AgentBrokerValue {
        value.map(Self.bool) ?? .null
    }

    package static func from(_ value: Int?) -> AgentBrokerValue {
        value.map { .int(Int64($0)) } ?? .null
    }

    package static func from(_ value: Int64?) -> AgentBrokerValue {
        value.map(Self.int) ?? .null
    }

    package static func from(_ value: UInt64?) -> AgentBrokerValue {
        value.map {
            if $0 > UInt64(Int64.max) {
                return .string(String($0))
            }
            return .int(Int64($0))
        } ?? .null
    }

    package static func from(_ value: Double?) -> AgentBrokerValue {
        value.map(Self.double) ?? .null
    }
}

package struct AgentBrokerRequest: Sendable, Codable, Equatable {
    package var id: String?
    package var command: String
    package var arguments: [String: AgentBrokerValue]

    package init(
        id: String? = nil,
        command: String,
        arguments: [String: AgentBrokerValue] = [:]
    ) {
        self.id = id
        self.command = command
        self.arguments = arguments
    }
}

package struct AgentBrokerResponse: Sendable, Equatable, Codable {
    package enum Outcome: Sendable, Equatable {
        case success(payload: AgentBrokerValue)
        case failure(payload: AgentBrokerValue?, message: String)
    }

    package var id: String?
    package var outcome: Outcome
    package var shouldExit: Bool

    package init(
        id: String? = nil,
        outcome: Outcome,
        shouldExit: Bool = false
    ) {
        self.id = id
        self.outcome = outcome
        self.shouldExit = shouldExit
    }

    package static func success(
        id: String? = nil,
        payload: AgentBrokerValue,
        shouldExit: Bool = false
    ) -> AgentBrokerResponse {
        AgentBrokerResponse(
            id: id,
            outcome: .success(payload: payload),
            shouldExit: shouldExit
        )
    }

    package static func failure(
        id: String? = nil,
        payload: AgentBrokerValue? = nil,
        message: String,
        shouldExit: Bool = false
    ) -> AgentBrokerResponse {
        AgentBrokerResponse(
            id: id,
            outcome: .failure(payload: payload, message: message),
            shouldExit: shouldExit
        )
    }

    package var ok: Bool {
        if case .success = outcome {
            return true
        }
        return false
    }

    /// Success payload (nil when it is `.null` or the response failed with no payload).
    package var payload: AgentBrokerValue? {
        switch outcome {
        case .success(let payload):
            return payload == .null ? nil : payload
        case .failure(let payload, _):
            return payload
        }
    }

    package var error: String? {
        if case .failure(_, let message) = outcome {
            return message
        }
        return nil
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decodeIfPresent(String.self, forKey: .id)
        let ok = try container.decode(Bool.self, forKey: .ok)
        let payload = try container.decodeIfPresent(AgentBrokerValue.self, forKey: .payload)
        let error = try container.decodeIfPresent(String.self, forKey: .error)
        let shouldExit = try container.decodeIfPresent(Bool.self, forKey: .shouldExit) ?? false
        self.id = id
        self.shouldExit = shouldExit
        if ok {
            self.outcome = .success(payload: payload ?? .null)
        } else {
            self.outcome = .failure(payload: payload, message: error ?? "Broker execution failed")
        }
    }

    package func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(id, forKey: .id)
        switch outcome {
        case .success(let payload):
            try container.encode(true, forKey: .ok)
            if payload == .null {
                try container.encodeNil(forKey: .payload)
            } else {
                try container.encode(payload, forKey: .payload)
            }
        case .failure(let payload, let message):
            try container.encode(false, forKey: .ok)
            try container.encodeIfPresent(payload, forKey: .payload)
            try container.encodeIfPresent(message, forKey: .error)
        }
        try container.encode(shouldExit, forKey: .shouldExit)
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case ok
        case payload
        case error
        case shouldExit
    }
}

package struct AgentBrokerConfiguration: Sendable, Equatable {
    package let brokerExecutablePath: String
    package let storePath: String
    package let sessionRootPath: String
    package let socketPath: String
    package let embedderChoice: String
    package let noEmbedder: Bool
    package let requireVector: Bool
    package let embedderTuning: CommandLineEmbedderRuntimeTuning
    /// The broker keeps the merge's order for recall instead of reranking it.
    package let noRerank: Bool
    /// The broker binary's identity (path, size, mtime) when the socket name was derived
    /// from it. When the binary on disk no longer matches, Wax was upgraded or reinstalled
    /// under this process, and the client follows it to the socket new clients use
    /// (``AgentBrokerClient/upgradedConfiguration(for:environment:)``). Nil for a
    /// configuration built by hand, which never follows.
    package let executableIdentity: String?
    /// The socket directory asked for before any short-path fallback, so a followed
    /// configuration lands in the same place a fresh client's would.
    package let socketRootPath: String?

    package init(
        brokerExecutablePath: String,
        storePath: String,
        sessionRootPath: String,
        socketPath: String,
        embedderChoice: String,
        noEmbedder: Bool,
        requireVector: Bool,
        embedderTuning: CommandLineEmbedderRuntimeTuning,
        noRerank: Bool = false,
        executableIdentity: String? = nil,
        socketRootPath: String? = nil
    ) {
        self.brokerExecutablePath = brokerExecutablePath
        self.storePath = storePath
        self.sessionRootPath = sessionRootPath
        self.socketPath = socketPath
        self.embedderChoice = embedderChoice
        self.noEmbedder = noEmbedder
        self.requireVector = requireVector
        self.embedderTuning = embedderTuning
        self.noRerank = noRerank
        self.executableIdentity = executableIdentity
        self.socketRootPath = socketRootPath
    }
}

package enum AgentBrokerPathing {
    package static let defaultStorePath = "~/.wax/memory.wax"
    package static let defaultSessionRootPath = "~/.local/share/waxmcp/sessions"
    private static let unixSocketPathByteLimit = 100

    /// Expands `~` and standardizes `raw`, giving the same result whether or not
    /// the path exists yet. Foundation drops a leading `/private` only when the
    /// shorter path exists, so a missing `/private/tmp/x/m.wax` would standardize
    /// to itself but to `/tmp/x/m.wax` once created. Standardizing the nearest
    /// existing ancestor instead yields the post-creation form in both cases, and
    /// leaves every existing path exactly as before.
    package static func expandPath(_ raw: String) -> String {
        let expanded = (raw as NSString).expandingTildeInPath
        let standardized = URL(fileURLWithPath: expanded).standardizedFileURL
        var ancestor = standardized
        var missingComponents: [String] = []
        while !FileManager.default.fileExists(atPath: ancestor.path) {
            let parent = ancestor.deletingLastPathComponent()
            guard parent.path != ancestor.path else { return standardized.path }
            missingComponents.insert(ancestor.lastPathComponent, at: 0)
            ancestor = parent
        }
        guard !missingComponents.isEmpty else { return standardized.path }
        return missingComponents
            .reduce(ancestor.standardizedFileURL) { $0.appendingPathComponent($1) }
            .path
    }

    package static func brokerSocketRoot(
        environment env: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let raw = env["WAX_BROKER_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            return URL(fileURLWithPath: expandPath(raw), isDirectory: true)
        }
        if let raw = env["WAX_CLI_DAEMON_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            return URL(fileURLWithPath: expandPath(raw), isDirectory: true)
        }

        #if os(iOS) || os(tvOS) || os(watchOS)
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return root
            .appendingPathComponent("waxmcp", isDirectory: true)
            .appendingPathComponent("broker", isDirectory: true)
        #else
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local", isDirectory: true)
            .appendingPathComponent("share", isDirectory: true)
            .appendingPathComponent("waxmcp", isDirectory: true)
            .appendingPathComponent("broker", isDirectory: true)
        #endif
    }

    package static func defaultSessionRoot() -> String {
        let env = ProcessInfo.processInfo.environment
        if let raw = env["WAX_SESSION_ROOT_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            return expandPath(raw)
        }
        if let raw = env["WAX_SESSION_ROOT"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            return expandPath(raw)
        }
        return expandPath(defaultSessionRootPath)
    }

    package static func resolveBrokerCLIPath(
        currentExecutablePath: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        if let executableURL = resolvedExecutableURL(for: currentExecutablePath, environment: environment) {
            let sibling = executableURL.deletingLastPathComponent().appendingPathComponent("wax-cli").path
            if FileManager.default.isExecutableFile(atPath: sibling) {
                return sibling
            }
        }

        if let resolvedOnPath = resolveExecutableOnPath("wax-cli", environment: environment) {
            return resolvedOnPath
        }
        return "wax-cli"
    }

    package static func resolveSessionRootPath(
        storePath: String,
        sessionRootPath: String = defaultSessionRootPath,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        if sessionRootPath != defaultSessionRootPath {
            return expandPath(sessionRootPath)
        }
        if let raw = environment["WAX_SESSION_ROOT_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            return expandPath(raw)
        }
        if let raw = environment["WAX_SESSION_ROOT"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            return expandPath(raw)
        }
        let expandedStore = expandPath(storePath)
        if expandedStore != expandPath(defaultStorePath) {
            let parent = URL(fileURLWithPath: expandedStore).deletingLastPathComponent()
            return parent.appendingPathComponent("sessions-\(stableHexHash(expandedStore))", isDirectory: true).path
        }
        return expandPath(defaultSessionRootPath)
    }

    package static func configuration(
        brokerExecutablePath: String,
        storePath: String,
        sessionRootPath: String = defaultSessionRootPath,
        socketRootPath: String? = nil,
        embedderChoice: String,
        noEmbedder: Bool,
        requireVector: Bool = false,
        embedderTuning: CommandLineEmbedderRuntimeTuning? = nil,
        noRerank: Bool = false,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> AgentBrokerConfiguration {
        // Default tuning comes from the same (possibly injected) environment as
        // every other setting here, not from the live process environment.
        let embedderTuning = embedderTuning ?? .fromEnvironment(environment)
        let expandedStore = expandPath(storePath)
        let expandedSessionRoot = resolveSessionRootPath(
            storePath: expandedStore,
            sessionRootPath: sessionRootPath,
            environment: environment
        )
        let binaryIdentity = executableIdentity(path: brokerExecutablePath)
        // A broker without reranking gets its own socket; the default key is unchanged.
        let key = "\(expandedStore)|\(expandedSessionRoot)|\(embedderChoice)|\(noEmbedder)|\(requireVector)|\(embedderTuning.brokerCacheKey)|\(binaryIdentity)"
            + (noRerank ? "|no-rerank" : "")
        let socketName = "\(stableHexHash(key)).sock"
        let preferredSocketRoot = socketRootPath.map { URL(fileURLWithPath: expandPath($0), isDirectory: true) } ?? brokerSocketRoot(environment: environment)
        let socketRoot = try usableSocketRoot(preferred: preferredSocketRoot, socketName: socketName)
        let socketPath = socketRoot.appendingPathComponent(socketName).path

        return AgentBrokerConfiguration(
            brokerExecutablePath: brokerExecutablePath,
            storePath: expandedStore,
            sessionRootPath: expandedSessionRoot,
            socketPath: socketPath,
            embedderChoice: embedderChoice,
            noEmbedder: noEmbedder,
            requireVector: requireVector,
            embedderTuning: embedderTuning,
            noRerank: noRerank,
            executableIdentity: binaryIdentity,
            socketRootPath: preferredSocketRoot.path
        )
    }

    private static func usableSocketRoot(preferred: URL, socketName: String) throws -> URL {
        let preferredPath = preferred.appendingPathComponent(socketName).path
        if preferredPath.utf8.count < unixSocketPathByteLimit {
            try ensurePrivateDirectory(preferred)
            return preferred
        }

        let privateRoot = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("wax-broker-\(currentUserID())", isDirectory: true)
        try ensurePrivateDirectory(privateRoot)

        let fallback = privateRoot
            .appendingPathComponent("wxb-\(stableHexHash(preferred.path))", isDirectory: true)
        let fallbackPath = fallback.appendingPathComponent(socketName).path
        guard fallbackPath.utf8.count < unixSocketPathByteLimit else {
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(ENAMETOOLONG),
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Broker socket path is too long even after private fallback: \(fallbackPath)",
                ]
            )
        }
        try ensurePrivateDirectory(fallback)
        return fallback
    }

    private static func ensurePrivateDirectory(_ url: URL) throws {
        let fileManager = FileManager.default
        if (try? fileManager.destinationOfSymbolicLink(atPath: url.path)) != nil {
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(ELOOP),
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Broker socket directory must not be a symlink: \(url.path)",
                ]
            )
        }

        try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        try fileManager.setAttributes(
            [.posixPermissions: NSNumber(value: Int16(0o700))],
            ofItemAtPath: url.path
        )

        let attributes = try fileManager.attributesOfItem(atPath: url.path)
        let owner = (attributes[.ownerAccountID] as? NSNumber)?.uint32Value
        let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue
        guard owner == currentUserID(), permissions.map({ ($0 & 0o777) == 0o700 }) == true else {
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(EACCES),
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Broker socket directory must be owned by the current user with 0700 permissions: \(url.path)",
                ]
            )
        }
    }

    private static func currentUserID() -> UInt32 {
        #if canImport(Glibc) || canImport(Musl) || canImport(Darwin)
        return UInt32(getuid())
        #else
        return 0
        #endif
    }

    private static func stableHexHash(_ text: String) -> String {
        var hash: UInt64 = 14695981039346656037
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return String(hash, radix: 16)
    }

    /// `path` with `~` expanded and symlinks resolved, so a broker and a client that
    /// reached one binary through different links agree on where it lives.
    package static func canonicalExecutablePath(_ path: String) -> String {
        URL(fileURLWithPath: expandPath(path)).resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// Path, size and mtime of the file at `path`. Changes when the file is replaced,
    /// which is how an upgrade under a running process is noticed.
    package static func executableIdentity(path: String) -> String {
        let expanded = expandPath(path)
        var parts = [expanded]
        if let attributes = try? FileManager.default.attributesOfItem(atPath: expanded) {
            if let size = attributes[.size] {
                parts.append("size=\(size)")
            }
            if let modified = attributes[.modificationDate] as? Date {
                parts.append("mtime=\(modified.timeIntervalSince1970)")
            }
        }
        return parts.joined(separator: "|")
    }

    private static func resolvedExecutableURL(
        for currentExecutablePath: String,
        environment: [String: String]
    ) -> URL? {
        let trimmed = currentExecutablePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let candidatePath: String
        if trimmed.contains("/") {
            candidatePath = expandPath(trimmed)
        } else if let resolvedOnPath = resolveExecutableOnPath(trimmed, environment: environment) {
            candidatePath = resolvedOnPath
        } else {
            return nil
        }

        return URL(fileURLWithPath: candidatePath)
            .resolvingSymlinksInPath()
            .standardizedFileURL
    }

    /// `which` answers at once; this only stops a wedged lookup.
    private static let executableLookupTimeoutSeconds: TimeInterval = 5

    private static func resolveExecutableOnPath(
        _ tool: String,
        environment: [String: String]
    ) -> String? {
        #if os(iOS) || os(tvOS) || os(watchOS)
        nil
        #else
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["which", tool]
        process.environment = environment

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        do {
            try process.run()
        } catch {
            return nil
        }
        // A broker client resolves its executable through this, so a wedged
        // lookup must not hang it.
        guard process.waitForExit(timeout: executableLookupTimeoutSeconds) == EXIT_SUCCESS else {
            return nil
        }

        let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let path = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let path, !path.isEmpty else { return nil }
        return path
        #endif
    }
}
