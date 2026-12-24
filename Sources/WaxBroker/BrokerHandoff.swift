import Foundation
import Wax
import WaxCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// A broker found holding a store's lock, as far as its socket tells.
package struct BrokerHolder: Sendable, Equatable {
    package var socketPath: String
    /// What the broker reports in its `ping` reply. Nil for a broker from before
    /// Wax 0.1.54, which reports nothing about itself.
    package var identity: BrokerIdentity?
    package var pid: Int32?

    package init(socketPath: String, identity: BrokerIdentity?, pid: Int32?) {
        self.socketPath = socketPath
        self.identity = identity
        self.pid = pid ?? identity?.pid
    }

    /// "Wax broker 0.1.53 (pid 123, /path/wax-cli)" or the legacy form.
    package var summary: String {
        let pidText = pid.map { "pid \($0)" }
        guard let identity else {
            return "a Wax broker from 0.1.53 or earlier" + (pidText.map { " (\($0))" } ?? "")
        }
        let details = [pidText, identity.executablePath].compactMap { $0 }.joined(separator: ", ")
        return "Wax broker \(identity.version) (\(details))"
    }
}

/// What a client does about a broker holding the store it needs.
package enum BrokerHandoffDecision: Sendable, Equatable {
    /// The holder is outdated: ask it to shut down gracefully, then start ours.
    case replace(reason: String)
    /// The holder runs a newer Wax than this client.
    case clientIsOlder
    /// Same version, different settings. Both are current, so neither replaces the other.
    case settingsDiffer([String])
    /// Same version and settings, from another install of Wax.
    case otherInstall
}

/// Recovers when a client cannot start its broker because another broker holds the store.
///
/// A broker's socket name hashes its settings and the broker binary's identity, so
/// after an upgrade new clients look for a broker at a new socket while the old broker
/// still holds the store's lock under the old one. The client finds that holder by
/// asking the brokers in its socket directories which store they serve, then:
///
/// - replaces it when it is outdated: it predates this handoff, runs an older Wax,
///   runs a binary that has since been replaced on disk, or runs this same build
///   under a socket left from before an upgrade. Replacing means sending `shutdown`,
///   which drains admitted requests and closes the store, so no committed write is lost;
/// - attaches to it when it is current: a holder of this same version with other
///   settings or from another install serves this client's requests, so a session
///   started with other flags shares the one broker instead of failing on the lock;
/// - otherwise leaves it running and says what to do: a newer holder means this
///   client is the outdated one, and a text-only holder cannot serve a client that
///   requires vector search.
///
/// An outdated client never replaces a newer broker, so two clients cannot take the
/// store from each other in turn.
package enum BrokerHandoff {
    package static let timeoutEnvKey = "WAX_BROKER_HANDOFF_TIMEOUT_SECS"

    /// How long a replaced broker gets to finish running work and release the store.
    /// Closing waits for a command already holding the store, such as a long remember.
    package static func timeoutSeconds(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> TimeInterval {
        AgentBrokerClient.configuredSeconds(envKey: timeoutEnvKey, defaultValue: 15, environment: environment)
    }

    package static let restartAdvice =
        "Restart the app or session that runs it (a Claude Code session, the Claude desktop app, or the HTTP server with `launchctl kickstart -k gui/$(id -u)/ai.wax.mcp-http`)."

    // MARK: - Decision

    package static func decide(
        holder: BrokerHolder,
        clientVersion: String,
        clientExecutablePath: String,
        clientSettings: BrokerSettings,
        currentExecutableIdentity: (String) -> String = { AgentBrokerPathing.executableIdentity(path: $0) }
    ) -> BrokerHandoffDecision {
        guard let identity = holder.identity else {
            return .replace(reason: "it is from Wax 0.1.53 or earlier")
        }
        if currentExecutableIdentity(identity.executablePath) != identity.executableIdentity {
            return .replace(reason: "its binary \(identity.executablePath) was upgraded or replaced after it started")
        }
        switch WaxVersionOrder.compare(identity.version, clientVersion) {
        case .orderedAscending:
            return .replace(reason: "it runs Wax \(identity.version), older than this client's \(clientVersion)")
        case .orderedDescending:
            return .clientIsOlder
        case .orderedSame:
            let differences = clientSettings.differences(from: identity.settings)
            if !differences.isEmpty {
                return .settingsDiffer(differences)
            }
            if AgentBrokerPathing.canonicalExecutablePath(clientExecutablePath) != identity.executablePath {
                return .otherInstall
            }
            return .replace(reason: "it runs this build under a socket left from before an upgrade")
        }
    }

    // MARK: - Recovery

    /// What a client does next after ``resolveContention(configuration:startFailure:environment:)``.
    package enum Resolution: Sendable, Equatable {
        /// An outdated holder released the store: start this client's broker again.
        case startAgain
        /// A current broker of the same Wax version holds the store with other
        /// settings or from another install. Send requests to it instead of failing:
        /// one store has one broker, whichever client started it.
        case attach(BrokerHolder)
    }

    /// Whether a client may send its requests to `holder` instead of starting its own
    /// broker. Only a holder this client would leave running anyway (same version,
    /// other settings or another install), and never a text-only broker for a client
    /// that requires vector search.
    package static func canAttach(
        decision: BrokerHandoffDecision,
        holder: BrokerHolder,
        clientSettings: BrokerSettings
    ) -> Bool {
        switch decision {
        case .settingsDiffer, .otherInstall:
            guard let theirs = holder.identity?.settings else { return false }
            if clientSettings.requireVector, theirs.noEmbedder { return false }
            return true
        case .replace, .clientIsOlder:
            return false
        }
    }

    /// Called after starting a broker failed because the store is locked. Returns
    /// ``Resolution/startAgain`` once an outdated holder has released the store,
    /// ``Resolution/attach(_:)`` when a current broker that can serve this client holds
    /// it, and throws a message saying what to do otherwise.
    package static func resolveContention(
        configuration: AgentBrokerConfiguration,
        startFailure: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async throws -> Resolution {
        guard let holder = await findHolder(
            storePath: configuration.storePath,
            directories: socketDirectories(for: configuration, environment: environment),
            excludingSocket: configuration.socketPath
        ) else {
            throw BrokerClientError(startFailure + " " + noHolderMessage(storePath: configuration.storePath))
        }
        let clientSettings = BrokerSettings(configuration: configuration)
        let decision = decide(
            holder: holder,
            clientVersion: WaxReleaseInfo.version,
            clientExecutablePath: configuration.brokerExecutablePath,
            clientSettings: clientSettings
        )
        if canAttach(decision: decision, holder: holder, clientSettings: clientSettings) {
            writeNotice(
                "wax: \(configuration.storePath) is served by \(holder.summary) at \(holder.socketPath)\(attachNoticeDetail(decision)); using that broker instead of starting a second one"
            )
            return .attach(holder)
        }
        switch decision {
        case .replace(let reason):
            writeNotice(
                "wax: taking over \(configuration.storePath) from \(holder.summary) at \(holder.socketPath) because \(reason)"
            )
            try await handOff(
                holder,
                storePath: configuration.storePath,
                timeoutSeconds: timeoutSeconds(environment: environment)
            )
            return .startAgain
        case .clientIsOlder, .settingsDiffer, .otherInstall:
            throw BrokerClientError(message(
                for: decision,
                holder: holder,
                storePath: configuration.storePath,
                clientExecutablePath: configuration.brokerExecutablePath
            ))
        }
    }

    /// Asks `holder` to shut down and waits until its socket is gone and the store is unlocked.
    package static func handOff(
        _ holder: BrokerHolder,
        storePath: String,
        timeoutSeconds: TimeInterval
    ) async throws {
        // Any reply, or none, is fine: what counts is the store coming free below.
        _ = try? await AgentBrokerClient.sendOffPool(
            AgentBrokerRequest(id: "__handoff__", command: "shutdown"),
            socketPath: holder.socketPath,
            timeoutSeconds: min(5, timeoutSeconds),
            treatTimeoutAsUnavailable: true
        )
        let deadline = ContinuousClock.Instant.deadline(afterSeconds: timeoutSeconds)
        while ContinuousClock.now < deadline {
            if try await AgentBrokerClient.brokerShutdownCompletedOffPool(
                socketPath: holder.socketPath,
                storePath: storePath
            ) {
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw BrokerClientError(
            "Asked \(holder.summary) to hand \(storePath) over, but it is still finishing running work after \(Int(timeoutSeconds))s. It exits once that work completes; retry in a moment."
        )
    }

    // MARK: - Messages

    package static func message(
        for decision: BrokerHandoffDecision,
        holder: BrokerHolder,
        storePath: String,
        clientExecutablePath: String,
        clientVersion: String = WaxReleaseInfo.version
    ) -> String {
        let lead = "The Wax memory store \(storePath) is in use by \(holder.summary)."
        let stop = holder.pid.map {
            "stop that broker with `kill \($0)` (it finishes running work and closes the store) and retry"
        } ?? "stop that broker and retry"
        switch decision {
        case .replace(let reason):
            return "\(lead) It is outdated because \(reason); Wax hands the store over to the current version."
        case .clientIsOlder:
            return "\(lead) This process runs the older Wax \(clientVersion) (\(clientExecutablePath)), so it leaves the newer broker alone. \(restartAdvice) If two Wax installs are present, point every client at the newer one."
        case .settingsDiffer(let differences):
            return "\(lead) It was started with different settings (\(differences.joined(separator: "; "))). Both are current, so Wax will not stop it. Give every client the same settings so they share one broker, share a single HTTP server (http://127.0.0.1:3000/mcp) across clients, or \(stop)."
        case .otherInstall:
            return "\(lead) It is the same Wax version from another install; this process uses \(clientExecutablePath). Point every client at one Wax install, or \(stop)."
        }
    }

    /// For a daemon that could not lock the store: who holds it, and what to do.
    package static func daemonLockMessage(
        lockError: String,
        storePath: String,
        socketPath: String?,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async -> String {
        var directories = [AgentBrokerPathing.brokerSocketRoot(environment: environment)]
        if let socketPath {
            directories.insert(URL(fileURLWithPath: socketPath).deletingLastPathComponent(), at: 0)
        }
        directories += fallbackSocketDirectories()
        // The launching client waits for this daemon to exit before it reads the
        // message, and gives up at its start timeout, so the search is kept short.
        guard let holder = await findHolder(
            storePath: storePath,
            directories: directories,
            excludingSocket: socketPath,
            budgetSeconds: 2
        ) else {
            return lockError
        }
        return "\(lockError) The store is held by \(holder.summary) at \(holder.socketPath). If an app or session was left open across a Wax upgrade, it is running the old setup: \(restartAdvice)"
    }

    static func noHolderMessage(storePath: String) -> String {
        "Another Wax server holds this store with a different configuration. Use identical server settings so both attach to one broker daemon, or share a single HTTP server (http://127.0.0.1:3000/mcp) across clients. No Wax broker in this user's socket directories reported serving \(storePath); `lsof \(storePath)` shows which process has it open."
    }

    private static func attachNoticeDetail(_ decision: BrokerHandoffDecision) -> String {
        switch decision {
        case .settingsDiffer(let differences):
            return " with other settings (\(differences.joined(separator: "; ")))"
        case .otherInstall:
            return " from another install of the same version"
        case .replace, .clientIsOlder:
            return ""
        }
    }

    private static func writeNotice(_ text: String) {
        FileHandle.standardError.write(Data((text + "\n").utf8))
    }

    // MARK: - Discovery

    /// Where brokers for this user listen: this configuration's socket directory, the
    /// default root, and the short-path fallbacks under /tmp.
    package static func socketDirectories(
        for configuration: AgentBrokerConfiguration,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [URL] {
        var directories = [URL(fileURLWithPath: configuration.socketPath).deletingLastPathComponent()]
        if let root = configuration.socketRootPath {
            directories.append(URL(fileURLWithPath: root, isDirectory: true))
        }
        directories.append(AgentBrokerPathing.brokerSocketRoot(environment: environment))
        directories += fallbackSocketDirectories()
        var seen = Set<String>()
        return directories.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }

    private static func fallbackSocketDirectories() -> [URL] {
        let root = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("wax-broker-\(getuid())", isDirectory: true)
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return entries.sorted().map { root.appendingPathComponent($0, isDirectory: true) }
    }

    /// The broker serving `storePath` among the live sockets in `directories`, if any.
    /// `budgetSeconds` bounds the whole search: each probe gets at most what is left.
    package static func findHolder(
        storePath: String,
        directories: [URL],
        excludingSocket: String?,
        budgetSeconds: TimeInterval = 10
    ) async -> BrokerHolder? {
        let deadline = ContinuousClock.Instant.deadline(afterSeconds: budgetSeconds)
        let wanted = BrokerSettings.canonicalStorePath(storePath)
        let excluded = excludingSocket.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
        var seen = Set<String>()
        for directory in directories {
            let entries = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            for entry in entries.sorted() where entry.hasSuffix(".sock") {
                let socketPath = directory.appendingPathComponent(entry).standardizedFileURL.path
                guard socketPath != excluded, seen.insert(socketPath).inserted else { continue }
                guard deadline.secondsRemaining > 0.05 else { return nil }
                if let holder = await holder(at: socketPath, servingStore: wanted, deadline: deadline) {
                    return holder
                }
            }
        }
        return nil
    }

    /// The broker at `socketPath` when it serves `canonicalStore`. A current broker
    /// says so in its `ping` reply; an older one is asked for `stats`, which names
    /// its store but waits behind running commands.
    static func holder(
        at socketPath: String,
        servingStore canonicalStore: String,
        deadline: ContinuousClock.Instant
    ) async -> BrokerHolder? {
        guard await AgentBrokerClient.isSocketLiveOffPool(socketPath: socketPath) else { return nil }
        guard let ping = try? await AgentBrokerClient.sendOffPool(
            AgentBrokerRequest(id: "__handoff__", command: "ping"),
            socketPath: socketPath,
            timeoutSeconds: min(1.5, deadline.secondsRemaining),
            treatTimeoutAsUnavailable: true
        ) else {
            return nil
        }
        if ping.ok,
           // Older brokers answer `ping` with a bare status.
           let value = ping.payload?.objectValue?[BrokerIdentity.payloadKey],
           let identity = BrokerIdentity(brokerValue: value) {
            guard identity.settings.storePath == canonicalStore else { return nil }
            return BrokerHolder(socketPath: socketPath, identity: identity, pid: identity.pid)
        }
        guard deadline.secondsRemaining > 0.05 else { return nil }
        guard let stats = try? await AgentBrokerClient.sendOffPool(
            AgentBrokerRequest(id: "__handoff__", command: "stats"),
            socketPath: socketPath,
            timeoutSeconds: min(3, deadline.secondsRemaining),
            treatTimeoutAsUnavailable: true
        ), stats.ok,
            let served = stats.payload?.objectValue?["storePath"]?.stringValue,
            BrokerSettings.canonicalStorePath(served) == canonicalStore
        else {
            return nil
        }
        return BrokerHolder(socketPath: socketPath, identity: nil, pid: peerPID(socketPath: socketPath))
    }

    private static func peerPID(socketPath: String) -> Int32? {
        #if canImport(Darwin)
        return AgentBrokerClient.peerPID(socketPath: socketPath)
        #else
        return nil
        #endif
    }
}
