import Foundation
import Wax

/// The settings that decide whether two brokers on one store are interchangeable.
///
/// A broker's socket name hashes these plus the broker binary's identity, so two
/// clients with equal settings share a broker only while they run the same binary.
package struct BrokerSettings: Sendable, Equatable {
    package var storePath: String
    package var sessionRootPath: String
    package var embedderChoice: String
    package var noEmbedder: Bool
    package var requireVector: Bool
    package var embedderTuningKey: String
    package var noRerank: Bool

    package init(
        storePath: String,
        sessionRootPath: String,
        embedderChoice: String,
        noEmbedder: Bool,
        requireVector: Bool,
        embedderTuningKey: String,
        noRerank: Bool
    ) {
        self.storePath = Self.canonicalStorePath(storePath)
        self.sessionRootPath = AgentBrokerPathing.expandPath(sessionRootPath)
        self.embedderChoice = embedderChoice.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.noEmbedder = noEmbedder
        self.requireVector = requireVector
        self.embedderTuningKey = embedderTuningKey
        self.noRerank = noRerank
    }

    package init(configuration: AgentBrokerConfiguration) {
        self.init(
            storePath: configuration.storePath,
            sessionRootPath: configuration.sessionRootPath,
            embedderChoice: configuration.embedderChoice,
            noEmbedder: configuration.noEmbedder,
            requireVector: configuration.requireVector,
            embedderTuningKey: configuration.embedderTuning.brokerCacheKey,
            noRerank: configuration.noRerank
        )
    }

    /// One store reached through different spellings or links is still one store.
    package static func canonicalStorePath(_ path: String) -> String {
        URL(fileURLWithPath: AgentBrokerPathing.expandPath(path)).resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// Each setting that differs, as "name: mine vs theirs", for an error message.
    package func differences(from other: BrokerSettings) -> [String] {
        var result: [String] = []
        func compare(_ name: String, _ mine: String, _ theirs: String) {
            if mine != theirs { result.append("\(name) \(mine) here vs \(theirs) in the running broker") }
        }
        compare("store", storePath, other.storePath)
        compare("session root", sessionRootPath, other.sessionRootPath)
        compare("embedder", embedderChoice, other.embedderChoice)
        compare("no-embedder", String(noEmbedder), String(other.noEmbedder))
        compare("require-vector", String(requireVector), String(other.requireVector))
        compare("embedder tuning", embedderTuningKey, other.embedderTuningKey)
        compare("no-rerank", String(noRerank), String(other.noRerank))
        return result
    }

    var brokerValue: AgentBrokerValue {
        .object([
            "storePath": .string(storePath),
            "sessionRootPath": .string(sessionRootPath),
            "embedder": .string(embedderChoice),
            "noEmbedder": .bool(noEmbedder),
            "requireVector": .bool(requireVector),
            "embedderTuning": .string(embedderTuningKey),
            "noRerank": .bool(noRerank),
        ])
    }

    init?(brokerValue: AgentBrokerValue) {
        guard let object = brokerValue.objectValue,
              let storePath = object["storePath"]?.stringValue,
              let sessionRootPath = object["sessionRootPath"]?.stringValue,
              let embedder = object["embedder"]?.stringValue,
              let noEmbedder = object["noEmbedder"]?.boolValue,
              let requireVector = object["requireVector"]?.boolValue,
              let tuning = object["embedderTuning"]?.stringValue,
              let noRerank = object["noRerank"]?.boolValue
        else {
            return nil
        }
        self.init(
            storePath: storePath,
            sessionRootPath: sessionRootPath,
            embedderChoice: embedder,
            noEmbedder: noEmbedder,
            requireVector: requireVector,
            embedderTuningKey: tuning,
            noRerank: noRerank
        )
    }
}

/// Who a running broker is: what it reports in its `ping` reply so a newer client
/// can tell whether to take the store over from it. Brokers before Wax 0.1.54
/// report none.
package struct BrokerIdentity: Sendable, Equatable {
    package static let payloadKey = "broker"

    package var version: String
    package var pid: Int32
    /// Symlinks resolved.
    package var executablePath: String
    /// ``AgentBrokerPathing/executableIdentity(path:)`` of `executablePath` when the
    /// broker started. A different value on disk now means the broker runs a binary
    /// that has since been upgraded or replaced.
    package var executableIdentity: String
    package var socketPath: String?
    package var settings: BrokerSettings

    package init(
        version: String = WaxReleaseInfo.version,
        pid: Int32 = ProcessInfo.processInfo.processIdentifier,
        executablePath: String,
        executableIdentity: String? = nil,
        socketPath: String?,
        settings: BrokerSettings
    ) {
        let canonical = AgentBrokerPathing.canonicalExecutablePath(executablePath)
        self.version = version
        self.pid = pid
        self.executablePath = canonical
        self.executableIdentity = executableIdentity ?? AgentBrokerPathing.executableIdentity(path: canonical)
        self.socketPath = socketPath
        self.settings = settings
    }

    package var brokerValue: AgentBrokerValue {
        .object([
            "version": .string(version),
            "pid": .int(Int64(pid)),
            "executablePath": .string(executablePath),
            "executableIdentity": .string(executableIdentity),
            "socketPath": .from(socketPath),
            "settings": settings.brokerValue,
        ])
    }

    package init?(brokerValue: AgentBrokerValue) {
        guard let object = brokerValue.objectValue,
              let version = object["version"]?.stringValue,
              let pid = object["pid"]?.intValue,
              let executablePath = object["executablePath"]?.stringValue,
              let executableIdentity = object["executableIdentity"]?.stringValue,
              let settingsValue = object["settings"],
              let settings = BrokerSettings(brokerValue: settingsValue)
        else {
            return nil
        }
        self.version = version
        self.pid = Int32(truncatingIfNeeded: pid)
        self.executablePath = executablePath
        self.executableIdentity = executableIdentity
        self.socketPath = object["socketPath"]?.stringValue
        self.settings = settings
    }
}

/// Orders Wax release versions such as `0.1.53` numerically. A component's
/// trailing text (`54-dev`) is ignored, and missing components count as zero.
package enum WaxVersionOrder {
    package static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let left = components(lhs)
        let right = components(rhs)
        for index in 0..<max(left.count, right.count) {
            let l = index < left.count ? left[index] : 0
            let r = index < right.count ? right[index] : 0
            if l < r { return .orderedAscending }
            if l > r { return .orderedDescending }
        }
        return .orderedSame
    }

    private static func components(_ version: String) -> [Int] {
        var trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("v") { trimmed.removeFirst() }
        return trimmed.split(separator: ".").map { part in
            Int(part.prefix { $0.isNumber }) ?? 0
        }
    }
}
