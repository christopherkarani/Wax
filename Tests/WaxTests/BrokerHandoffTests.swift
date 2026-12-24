import Foundation
import Testing
@testable import Wax
@testable import WaxBroker
import WaxCore

/// A newer client that finds the store locked by another broker decides from that
/// broker's identity whether to take the store over or say what to do.
@Suite struct BrokerHandoffTests {
    private static let settings = BrokerSettings(
        storePath: "/tmp/handoff-store/memory.wax",
        sessionRootPath: "/tmp/handoff-store/sessions",
        embedderChoice: "auto",
        noEmbedder: false,
        requireVector: false,
        embedderTuningKey: CommandLineEmbedderRuntimeTuning().brokerCacheKey,
        noRerank: false
    )
    private static let executable = "/opt/wax/runtime/wax-cli"

    private static func holder(
        version: String = "0.1.54",
        executablePath: String = executable,
        executableIdentity: String = "id-at-start",
        settings: BrokerSettings = settings
    ) -> BrokerHolder {
        BrokerHolder(
            socketPath: "/tmp/handoff-store/old.sock",
            identity: BrokerIdentity(
                version: version,
                pid: 4242,
                executablePath: executablePath,
                executableIdentity: executableIdentity,
                socketPath: "/tmp/handoff-store/old.sock",
                settings: settings
            ),
            pid: nil
        )
    }

    private static func decide(
        _ holder: BrokerHolder,
        clientVersion: String = "0.1.54",
        clientExecutablePath: String = executable,
        clientSettings: BrokerSettings = settings,
        identityOnDisk: String = "id-at-start"
    ) -> BrokerHandoffDecision {
        BrokerHandoff.decide(
            holder: holder,
            clientVersion: clientVersion,
            clientExecutablePath: clientExecutablePath,
            clientSettings: clientSettings,
            currentExecutableIdentity: { _ in identityOnDisk }
        )
    }

    private static func isReplace(_ decision: BrokerHandoffDecision) -> Bool {
        if case .replace = decision { return true }
        return false
    }

    @Test func versionsOrderNumerically() {
        #expect(WaxVersionOrder.compare("0.1.53", "0.1.54") == .orderedAscending)
        #expect(WaxVersionOrder.compare("0.1.100", "0.1.54") == .orderedDescending)
        #expect(WaxVersionOrder.compare("0.2", "0.1.99") == .orderedDescending)
        #expect(WaxVersionOrder.compare("0.1.54", "v0.1.54") == .orderedSame)
        #expect(WaxVersionOrder.compare("0.1.54-dev", "0.1.54") == .orderedSame)
        #expect(WaxVersionOrder.compare("1.0", "1.0.0") == .orderedSame)
    }

    /// Brokers from 0.1.53 and earlier report nothing about themselves; any client
    /// that can ask is newer than them.
    @Test func aBrokerThatReportsNoIdentityIsReplaced() {
        let legacy = BrokerHolder(socketPath: "/tmp/handoff-store/old.sock", identity: nil, pid: 7)
        #expect(Self.isReplace(Self.decide(legacy)))
        #expect(legacy.summary.contains("0.1.53 or earlier"))
        #expect(legacy.summary.contains("pid 7"))
    }

    @Test func anOlderBrokerIsReplaced() {
        #expect(Self.isReplace(Self.decide(Self.holder(version: "0.1.54"), clientVersion: "0.1.55")))
    }

    /// The upgrade replaced the binary the broker runs: it is outdated whatever it reports.
    @Test func aBrokerWhoseBinaryChangedOnDiskIsReplaced() {
        let decision = Self.decide(Self.holder(), clientVersion: "0.1.54", identityOnDisk: "id-after-upgrade")
        #expect(Self.isReplace(decision))
    }

    /// An outdated client must never take the store from a newer broker, or two
    /// clients would take it from each other in turn.
    @Test func aNewerBrokerIsLeftAloneAndTheClientIsToldToRestart() {
        let holder = Self.holder(version: "0.1.55")
        let decision = Self.decide(holder, clientVersion: "0.1.54")
        #expect(decision == .clientIsOlder)
        let message = BrokerHandoff.message(
            for: decision,
            holder: holder,
            storePath: Self.settings.storePath,
            clientExecutablePath: Self.executable,
            clientVersion: "0.1.54"
        )
        #expect(message.contains("0.1.55"))
        #expect(message.contains("older Wax 0.1.54"))
        #expect(message.contains("Restart the app or session"))
    }

    /// Both are current: replacing either would let them take the store from each
    /// other in turn, so the user is told how to settle it.
    @Test func aCurrentBrokerWithOtherSettingsIsLeftAlone() {
        var other = Self.settings
        other.embedderChoice = "minilm"
        let holder = Self.holder(settings: other)
        let decision = Self.decide(holder)
        guard case .settingsDiffer(let differences) = decision else {
            Issue.record("expected settingsDiffer, got \(decision)")
            return
        }
        #expect(differences == ["embedder auto here vs minilm in the running broker"])
        let message = BrokerHandoff.message(
            for: decision,
            holder: holder,
            storePath: Self.settings.storePath,
            clientExecutablePath: Self.executable
        )
        #expect(message.contains("kill 4242"))
        #expect(message.contains("same settings"))
    }

    @Test func theSameVersionFromAnotherInstallIsLeftAlone() {
        let decision = Self.decide(Self.holder(executablePath: "/opt/homebrew/Cellar/waxmcp/0.1.54/bin/wax-cli"))
        #expect(decision == .otherInstall)
    }

    /// A current broker left running is attached to, so a client with other flags or
    /// from another install shares it instead of failing on the store lock.
    @Test func aCurrentBrokerLeftRunningIsAttachedTo() {
        var other = Self.settings
        other.embedderChoice = "minilm"
        let otherSettings = Self.holder(settings: other)
        #expect(BrokerHandoff.canAttach(
            decision: Self.decide(otherSettings),
            holder: otherSettings,
            clientSettings: Self.settings
        ))
        let otherInstall = Self.holder(executablePath: "/opt/homebrew/Cellar/waxmcp/0.1.54/bin/wax-cli")
        #expect(BrokerHandoff.canAttach(
            decision: Self.decide(otherInstall),
            holder: otherInstall,
            clientSettings: Self.settings
        ))
    }

    /// A newer broker, an outdated one, or a text-only one for a client that requires
    /// vector search is never attached to.
    @Test func attachingIsLimitedToBrokersThatCanServeTheClient() {
        let newer = Self.holder(version: "0.1.55")
        #expect(!BrokerHandoff.canAttach(decision: Self.decide(newer), holder: newer, clientSettings: Self.settings))

        let older = Self.holder(version: "0.1.53")
        #expect(!BrokerHandoff.canAttach(decision: Self.decide(older), holder: older, clientSettings: Self.settings))

        var textOnly = Self.settings
        textOnly.noEmbedder = true
        var needsVectors = Self.settings
        needsVectors.requireVector = true
        let holder = Self.holder(settings: textOnly)
        let decision = Self.decide(holder, clientSettings: needsVectors)
        #expect(!BrokerHandoff.canAttach(decision: decision, holder: holder, clientSettings: needsVectors))
    }

    /// The upgrade bug itself: a client left open across an upgrade started the new
    /// binary under the socket it had derived from the old one, so this build holds
    /// the store where current clients never look.
    @Test func thisBuildUnderAnotherSocketIsReplaced() {
        #expect(Self.isReplace(Self.decide(Self.holder())))
    }

    @Test func identityRoundTripsThroughThePingReply() throws {
        let identity = try #require(Self.holder().identity)
        let encoded = try JSONEncoder().encode(identity.brokerValue)
        let decoded = try JSONDecoder().decode(AgentBrokerValue.self, from: encoded)
        #expect(BrokerIdentity(brokerValue: decoded) == identity)
        // A bare status, as older brokers send, is no identity.
        #expect(BrokerIdentity(brokerValue: .object(["status": .string("ok")])) == nil)
    }

    @Test func settingsFromAConfigurationMatchTheDaemonsOwn() throws {
        let socketRoot = "/tmp/wxhs-\(UUID().uuidString.prefix(8))"
        defer { try? FileManager.default.removeItem(atPath: socketRoot) }
        let configuration = try AgentBrokerPathing.configuration(
            brokerExecutablePath: "/usr/bin/true",
            storePath: Self.settings.storePath,
            sessionRootPath: Self.settings.sessionRootPath,
            socketRootPath: socketRoot,
            embedderChoice: "Auto",
            noEmbedder: false,
            embedderTuning: CommandLineEmbedderRuntimeTuning(),
            environment: [:]
        )
        #expect(BrokerSettings(configuration: configuration) == Self.settings)
    }
}

/// A process left open across an upgrade follows the new binary to the socket
/// current clients use, instead of starting a broker from its old configuration.
@Suite struct BrokerUpgradeFollowTests {
    @Test func aConfigurationFollowsItsBinaryWhenItChangesOnDisk() throws {
        let root = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("wxup-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let binary = root.appendingPathComponent("wax-cli")
        try "#!/bin/sh\nexit 0\n".write(to: binary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)

        let original = try AgentBrokerPathing.configuration(
            brokerExecutablePath: binary.path,
            storePath: root.appendingPathComponent("memory.wax").path,
            sessionRootPath: root.appendingPathComponent("sessions").path,
            socketRootPath: root.appendingPathComponent("sockets").path,
            embedderChoice: "auto",
            noEmbedder: true,
            environment: [:]
        )
        #expect(try AgentBrokerClient.upgradedConfiguration(for: original, environment: [:]) == nil)

        // The upgrade: a different binary at the same path.
        try "#!/bin/sh\n# upgraded\nexit 0\n".write(to: binary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)

        let followed = try #require(try AgentBrokerClient.upgradedConfiguration(for: original, environment: [:]))
        let fresh = try AgentBrokerPathing.configuration(
            brokerExecutablePath: binary.path,
            storePath: root.appendingPathComponent("memory.wax").path,
            sessionRootPath: root.appendingPathComponent("sessions").path,
            socketRootPath: root.appendingPathComponent("sockets").path,
            embedderChoice: "auto",
            noEmbedder: true,
            environment: [:]
        )
        #expect(followed.socketPath != original.socketPath)
        #expect(followed == fresh, "a followed configuration must find the broker a fresh client starts")

        // An uninstall leaves nothing to follow: the user is told to restart.
        try FileManager.default.removeItem(at: binary)
        #expect(throws: (any Error).self) {
            _ = try AgentBrokerClient.upgradedConfiguration(for: original, environment: [:])
        }
    }

    /// Hand-built configurations, such as tests', carry no binary identity and never follow.
    @Test func aHandBuiltConfigurationNeverFollows() throws {
        let configuration = AgentBrokerConfiguration(
            brokerExecutablePath: "/usr/bin/true",
            storePath: "/tmp/m.wax",
            sessionRootPath: "/tmp/sessions",
            socketPath: "/tmp/never.sock",
            embedderChoice: "auto",
            noEmbedder: true,
            requireVector: false,
            embedderTuning: CommandLineEmbedderRuntimeTuning()
        )
        #expect(try AgentBrokerClient.upgradedConfiguration(for: configuration, environment: [:]) == nil)
        #expect(AgentBrokerClient.resolvedConfiguration(configuration) == configuration)
    }
}
