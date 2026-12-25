import Foundation
import WaxCore

/// Sharing chosen memories with other apps, through a folder the person picks.
extension Memory {
    /// A memory or fact that another app shared. It is that app's claim, not the user's words:
    /// say where it came from when you show it, and do not save it as something the user said.
    public struct SharedFact: Identifiable, Hashable, Sendable {
        /// Pass it to ``Memory/forget(_:)`` to forget it in every app that shares the folder.
        public let id: MemoryID
        /// One line of at most 500 characters, as the other app wrote it.
        public let text: String
        /// What it is about, such as "home city", when the app says so.
        public let key: String?
        /// The name the app gave itself. Any app can use any name.
        public let appName: String
        /// The app's ``SharingApp/id``.
        public let appID: String
        public let validFrom: Date
    }

    /// Another app in the shared folder.
    public struct SharingApp: Identifiable, Hashable, Sendable {
        public enum State: Hashable, Sendable {
            case current
            /// Its file is still arriving or is damaged, so nothing in it is used for now.
            case incomplete
            /// The file is signed with another key than before, or is an older copy. Nothing
            /// in it is used.
            case untrusted
            /// The file is too large, or in a format this version of Wax cannot read.
            case unreadable
            /// Turned off with ``Memory/setIgnored(_:app:)``.
            case ignored
        }

        /// Its file in the folder.
        public let id: String
        public let name: String
        public let state: State
        public let factCount: Int
    }

    /// What this app shares, and with whom.
    public struct SharingOverview: Hashable, Sendable {
        /// `nil` when the folder cannot be found.
        public let folder: URL?
        /// The name other apps show for this one.
        public let appName: String
        /// The memories and facts the person chose to share.
        public let sharedIDs: [MemoryID]
        public let apps: [SharingApp]
        /// Why the folder could not be read or written. Wax tries again with the next call.
        public let problem: String?
    }

    public enum SharingError: Swift.Error, Equatable, LocalizedError {
        /// Call ``Memory/startSharing(in:as:)`` first.
        case off
        case folderUnavailable
        case emptyAppName
        /// It was saved with `keepOnDevice`, or learned from something that was.
        case keptOnDevice(MemoryID)
        /// It looks like it contains a password or key, or text marked `<private>`.
        case containsSecret(MemoryID)
        /// Longer than 500 characters. Share a fact learned from it instead.
        case tooLong(MemoryID)
        /// It repeats what another app shared, so it is not this app's to pass on. From
        /// ``Memory/learn(_:key:from:since:)``: a model wrote it, and it may do so.
        case fromAnotherApp(MemoryID)
        /// Only the default person's memories can be shared, not those of ``Memory/user(_:)``.
        case unavailableForUsers
        /// The choice is saved, but the folder could not be written yet.
        case notWritten(String)

        public var errorDescription: String? {
            switch self {
            case .off: "Sharing is off. Call startSharing(in:as:) with a folder the person picked."
            case .folderUnavailable: "The shared folder cannot be opened. Ask the person to pick it again."
            case .emptyAppName: "The app name is empty."
            case .keptOnDevice(let id): "Memory \(id) must stay on this device."
            case .containsSecret(let id): "Memory \(id) looks like it contains a password or other private text."
            case .tooLong(let id): "Memory \(id) is too long to share. Share a fact learned from it."
            case .fromAnotherApp(let id): "Memory \(id) may come from another app."
            case .unavailableForUsers: "Only memories saved without a user can be shared."
            case .notWritten(let reason): "The shared folder could not be updated yet: \(reason)"
            }
        }
    }

    // MARK: Turning it on and off

    /// Joins the folder that the person picked. Nothing is shared until ``share(_:)``.
    ///
    /// Sharing is off until this is called, and stays on after a relaunch until
    /// ``stopSharing()``. From then on ``recall(_:options:)`` adds matching facts from the
    /// other apps in the folder, each labeled as a claim of the app it came from. Picking another
    /// folder starts again with nothing shared.
    ///
    /// Any app that the person gives the folder can read all of it. Call this in the app and
    /// not in its widgets or extensions. Do not offer to share data from HealthKit.
    ///
    /// - Parameters:
    ///   - folder: From a folder picker (`fileImporter` with `.folder`).
    ///   - appName: What other apps show as the source of this app's facts.
    public func startSharing(in folder: URL, as appName: String) async throws {
        let sharing = try checkedSharing()
        try await lease.use { try await sharing.start(in: folder, appName: appName, store: $0) }
    }

    /// Takes everything this app shared out of the folder, and stops reading it.
    ///
    /// Other apps no longer see those facts. IDs of what was forgotten stay in this app's
    /// file, without any text, so that the other apps still learn of it.
    public func stopSharing() async throws {
        let sharing = try checkedSharing()
        try await lease.use { try await sharing.stop(store: $0) }
    }

    // MARK: Choosing

    /// Lets the other apps in the folder read this memory or fact, and later corrections of it.
    /// Call it for what the person chose. The message a fact came from is not shared with it.
    public func share(_ id: MemoryID) async throws {
        let sharing = try checkedSharing()
        try await lease.use { try await sharing.share(id, store: $0) }
    }

    /// Takes a memory or fact out of the folder again, and keeps it here.
    public func stopSharing(_ id: MemoryID) async throws {
        let sharing = try checkedSharing()
        try await lease.use { try await sharing.unshare(id, store: $0) }
    }

    /// Leaves out what an app shares, and what it says was forgotten, or takes it in again.
    public func setIgnored(_ isIgnored: Bool, app id: SharingApp.ID) async throws {
        let sharing = try checkedSharing()
        try await lease.use { try await sharing.setIgnored(isIgnored, app: id, store: $0) }
    }

    // MARK: Reading

    /// What this app shares and which apps are in the folder, or `nil` when sharing is off.
    ///
    /// Also forgets here what was forgotten in another app, as every read does. Call it when the
    /// app comes to the front, so that this does not wait for the next one.
    public func sharingOverview() async throws -> SharingOverview? {
        guard let sharing, userID == nil else { return nil }
        return try await lease.use { try await sharing.overview(store: $0) }.map { overview in
            SharingOverview(
                folder: overview.folder,
                appName: overview.appName,
                sharedIDs: overview.sharedIDs,
                apps: overview.apps.map { app in
                    let state: SharingApp.State = switch app.state {
                    case .current: .current
                    case .incomplete: .incomplete
                    case .untrusted: .untrusted
                    case .unreadable: .unreadable
                    case .ignored: .ignored
                    }
                    return SharingApp(id: app.id, name: app.name, state: state, factCount: app.claimCount)
                },
                problem: overview.problem
            )
        }
    }

    /// Everything the other apps in the folder share. ``facts(key:includeOutdated:)`` and
    /// ``entries(limit:before:)`` never include these.
    public func sharedFacts() async throws -> [SharedFact] {
        guard let sharing, userID == nil else { return [] }
        return try await lease.use { try await sharing.allClaims(store: $0) }.map {
            SharedFact(
                id: $0.id,
                text: $0.text,
                key: $0.key,
                appName: $0.appName,
                appID: $0.appID,
                validFrom: $0.validFrom
            )
        }
    }

    // MARK: Saving what a model wrote

    /// Saves a reply, a note or a summary that a model wrote.
    ///
    /// Use it instead of ``remember(_:metadata:keepOnDevice:)`` for everything the person did not
    /// write. Where the app can read other apps' facts, a model may repeat one in words of its
    /// own, and it would pass for something the person said. The saved text then starts by saying
    /// that it is not the person's, and ``learn(_:key:from:since:)`` refuses it as a source.
    /// Elsewhere this is the same as `remember`. Wax's Foundation Models sessions and tools use it.
    @discardableResult
    public func rememberModelText(_ text: String, metadata: [String: String] = [:]) async throws -> MemoryID {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw EntryError.emptyText }
        let marked = await modelText(text, metadata)
        return try await remember(marked.text, metadata: marked.metadata)
    }

    // MARK: Support

    private func checkedSharing() throws -> MemorySharing {
        guard userID == nil, let sharing else { throw SharingError.unavailableForUsers }
        return sharing
    }

    /// Runs a call that can change shared entries, then updates the folder.
    func updatingSharedFolder<T: Sendable>(
        _ body: @Sendable (MemoryOrchestrator) async throws -> T
    ) async throws -> T {
        let sharing = userID == nil ? self.sharing : nil
        return try await lease.use { store in
            let result = try await body(store)
            await sharing?.storeDidChange(store)
            return result
        }
    }

    /// Runs a call that reads entries, once what was forgotten in other apps is gone here too.
    func afterReadingSharedFolder<T: Sendable>(
        _ body: @Sendable (MemoryOrchestrator) async throws -> T
    ) async throws -> T {
        let sharing = userID == nil ? self.sharing : nil
        return try await lease.use { store in
            await sharing?.catchUp(store)
            return try await body(store)
        }
    }

    /// A text that a model wrote, as it is saved. See ``rememberModelText(_:metadata:)``.
    func modelText(_ text: String, _ metadata: [String: String]) async -> (text: String, metadata: [String: String]) {
        guard let sharing, userID == nil else { return (text, metadata) }
        let mark: SharedClaim.Mark?
        do {
            mark = try await lease.use { await sharing.mark(forModelText: text, store: $0) }
        } catch {
            // The save that follows meets the same error.
            mark = .possible
        }
        guard let mark else { return (text, metadata) }
        var metadata = metadata
        metadata[SharedClaim.sourceKey] = mark.metadataValue
        return (mark.labeling(text), metadata)
    }

    /// The label is saved with the text, but a search can return a later part of it.
    static func labelModelText(in context: inout RAGContext) {
        for index in context.items.indices {
            guard let mark = SharedClaim.Mark(metadata: context.items[index].metadata) else { continue }
            if case .repeats(let name) = mark { context.items[index].sharedBy = name }
            context.items[index].text = mark.labeling(context.items[index].text)
        }
    }

    /// What other apps say about `query`, with the tokens it takes. At most a quarter of the
    /// budget and a third of the results, so this app's own memories keep most of both.
    static func claims(
        for query: String,
        mode: SearchModeRequest,
        limit: Int,
        budget: Int,
        sharing: MemorySharing?,
        store: MemoryOrchestrator
    ) async -> (items: [RAGContext.Item], tokens: Int) {
        guard let sharing, limit > 1 else { return ([], 0) }
        do {
            let byMeaning = if case .textOnly = mode { false } else { true }
            let claims = try await sharing.claims(matching: query, limit: min(3, max(1, limit / 3)), byMeaning: byMeaning, store: store)
            guard !claims.isEmpty else { return ([], 0) }
            let counter = try await TokenCounter.shared()
            var items: [RAGContext.Item] = []
            var tokens = 0
            for claim in claims {
                let cost = await counter.count(claim.labeledText)
                guard tokens + cost <= budget / 4 else { continue }
                tokens += cost
                items.append(RAGContext.Item(
                    kind: .snippet,
                    frameId: RAGContext.Item.sharedFrameID,
                    score: 0,
                    sources: [.unknown],
                    text: claim.labeledText,
                    explanations: ["shared by another app"],
                    memoryID: claim.id,
                    sharedBy: claim.appName
                ))
            }
            return (items, tokens)
        } catch {
            WaxDiagnostics.logSwallowed(
                error,
                context: "reading facts from other apps",
                fallback: "the search returns only this app's memories"
            )
            return ([], 0)
        }
    }
}
