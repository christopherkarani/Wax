import Foundation
import WaxCore

/// Shares chosen entries of one store with other apps, through a folder the person picked.
///
/// Each app writes one file of its own and only reads the others', so no two apps ever edit
/// the same file. What other apps say is read from the folder each time and never saved in this
/// store: when an app stops sharing a fact, or forgets it, it is gone here too.
///
/// A forget travels as the entry's ID in the file of the app where it happened. The app that
/// shared the entry forgets it from its own store the next time it runs; until then every app
/// that reads the folder already leaves it out.
package actor MemorySharing {
    package struct App: Sendable, Equatable {
        package enum State: Sendable, Equatable {
            case current
            /// Its file is still arriving, or is damaged. Nothing in it is used.
            case incomplete
            /// Its file was signed by someone else before, or an older copy was put back.
            case untrusted
            /// It is too large, or in a format this version cannot read.
            case unreadable
            case ignored
        }

        package var id: String
        package var name: String
        package var state: State
        package var claimCount: Int
    }

    package struct Overview: Sendable, Equatable {
        package var folder: URL?
        package var appName: String
        package var sharedIDs: [MemoryID]
        package var apps: [App]
        /// Why this app's own file could not be written, or the folder read.
        package var problem: String?
    }

    /// Read once per change of the file.
    private struct Reading {
        var fingerprint: [String: SharedFolder.FileStamp]
        var contents: PortableBundle.Contents?
        var state: App.State
    }

    private let stateURL: URL
    private let protection: StoreFileProtection
    private let mutex = AsyncMutex()
    private var folder: (bookmark: Data, folder: SharedFolder)?
    private var readings: [String: Reading] = [:]
    private var ownFingerprint: [String: SharedFolder.FileStamp]?
    private var claims: [SharedClaim] = []
    private var apps: [App] = []
    private var problem: String?
    /// Set when this store changed and its file has not been compared with it since.
    private var needsPublishing = true

    package init(storeURL: URL, protection: StoreFileProtection) {
        self.stateURL = storeURL.appendingPathExtension("sharing")
        self.protection = protection
    }

    // MARK: Turning it on and off

    package func start(in url: URL, appName: String, store: MemoryOrchestrator) async throws {
        try await mutex.withLock { [self] in
            let name = SharedClaim.name(appName)
            guard name != "unnamed app" else { throw Memory.SharingError.emptyAppName }
            let picked = SharedFolder(url: url)
            guard picked.isAvailable else { throw Memory.SharingError.folderUnavailable }
            let bookmark = try SharedFolder.bookmark(of: url)
            if var state = try loadState(), await isSameFolder(state.folder, as: url) {
                state.isOn = true
                state.folder = bookmark
                state.appName = name
                try save(state)
            } else {
                // A new folder means new readers, so what was chosen for the old one stays behind.
                if var old = try loadState(), old.isOn {
                    old.shared = []
                    try save(old)
                    try await update(store: store, force: true)
                }
                let file = name.map { $0.isLetter || $0.isNumber ? String($0) : "-" }.joined()
                try save(SharingState(
                    folder: bookmark,
                    appName: name,
                    fileName: "\(file)-\(UUID().uuidString.prefix(8).lowercased()).\(PortableBundle.fileExtension)",
                    signingKey: DetachedSignature.makeKey()
                ))
            }
            await reset(to: picked, bookmark: bookmark)
            try await update(store: store, force: true)
            if let problem = await problem { throw Memory.SharingError.notWritten(problem) }
        }
    }

    /// Takes everything this app shared out of the folder. What was forgotten stays listed
    /// there, by ID, so that apps which have not run since still learn of it.
    package func stop(store: MemoryOrchestrator) async throws {
        try await mutex.withLock { [self] in
            guard var state = try loadState(), state.isOn else { return }
            state.shared = []
            try save(state)
            try await update(store: store, force: true)
            if let problem = await problem { throw Memory.SharingError.notWritten(problem) }
            state = try loadState() ?? state
            state.isOn = false
            try save(state)
            await clear()
        }
    }

    // MARK: Choosing what is shared

    /// - Parameter replaced: A shared entry that this one corrects, in stores where a correction is
    ///   an entry of its own. A forget of either then reaches both.
    package func share(_ id: MemoryID, replacing replaced: MemoryID? = nil, store: MemoryOrchestrator) async throws {
        try await mutex.withLock { [self] in
            guard var state = try loadState(), state.isOn else { throw Memory.SharingError.off }
            let entry = try await store.shareableEntry(id)
            guard entry.state == .current else { throw Memory.EntryError.notFound(id) }
            guard !entry.isKeptOnDevice else { throw Memory.SharingError.keptOnDevice(id) }
            guard !entry.repeatsClaim else { throw Memory.SharingError.fromAnotherApp(id) }
            for fact in entry.facts {
                guard fact.text.count <= SharedClaim.maxTextLength else { throw Memory.SharingError.tooLong(id) }
                guard Self.isSafeToShare(fact.text) else { throw Memory.SharingError.containsSecret(id) }
            }
            if !state.shared.contains(where: { entry.versionIDs.contains($0.id) }) {
                var shared = SharingState.SharedEntry(id: id)
                if let replaced, let index = state.shared.firstIndex(where: { $0.id == replaced }) {
                    shared.writtenIDs = state.shared.remove(at: index).writtenIDs.union([replaced])
                }
                state.shared.append(shared)
                try save(state)
            }
            try await update(store: store, force: true)
            if let problem = await problem { throw Memory.SharingError.notWritten(problem) }
        }
    }

    package func isShared(_ id: MemoryID) throws -> Bool {
        guard let state = try loadState(), state.isOn else { return false }
        return state.shared.contains { $0.id == id }
    }

    package func unshare(_ id: MemoryID, store: MemoryOrchestrator) async throws {
        try await mutex.withLock { [self] in
            guard var state = try loadState(), state.isOn else { return }
            let versions = try await store.shareableEntry(id).versionIDs
            state.shared.removeAll { $0.writtenIDs.contains(id) || versions.contains($0.id) }
            try save(state)
            try await update(store: store, force: true)
            if let problem = await problem { throw Memory.SharingError.notWritten(problem) }
        }
    }

    package func setIgnored(_ isIgnored: Bool, app id: String, store: MemoryOrchestrator) async throws {
        try await mutex.withLock { [self] in
            guard var state = try loadState(), state.isOn else { throw Memory.SharingError.off }
            state.apps[id, default: .init(signer: nil, writtenAt: .distantPast)].isIgnored = isIgnored
            try save(state)
            try await update(store: store, force: true)
        }
    }

    // MARK: Reading

    package func overview(store: MemoryOrchestrator) async throws -> Overview? {
        try await mutex.withLock { [self] in
            try await update(store: store, force: false)
            guard let state = try loadState(), state.isOn else { return nil }
            return await Overview(
                folder: folder?.folder.url,
                appName: state.appName,
                sharedIDs: state.shared.map(\.id),
                apps: apps,
                problem: problem
            )
        }
    }

    package func allClaims(store: MemoryOrchestrator) async throws -> [SharedClaim] {
        try await mutex.withLock { [self] in
            try await update(store: store, force: false)
            return await claims
        }
    }

    /// Claims that have to do with `query`, best first. None on a subject this store has a
    /// current fact about: what this app knows itself comes first.
    package func claims(
        matching query: String,
        limit: Int,
        byMeaning: Bool,
        store: MemoryOrchestrator
    ) async throws -> [SharedClaim] {
        var candidates = try await allClaims(store: store)
        guard !candidates.isEmpty, limit > 0 else { return [] }
        if candidates.contains(where: { $0.key != nil }) {
            let known = try await store.currentFactKeys()
            candidates.removeAll { $0.key.map(EntryMetadata.comparableKey).map(known.contains) == true }
        }
        let wanted = SharedClaim.words(in: query)
        let shared = candidates.map {
            wanted.intersection(SharedClaim.words(in: $0.text + " " + ($0.key ?? ""))).count
        }
        // The closest in words are compared by meaning; there are rarely more.
        let order = candidates.indices.sorted { (shared[$0], $1) > (shared[$1], $0) }.prefix(64)
        let similarities = byMeaning
            ? await store.similarities(of: order.map { candidates[$0].text }, to: query)
            : nil
        var ranked: [(index: Int, score: Float)] = []
        for (position, index) in order.enumerated() {
            if let similarities {
                ranked.append((index, similarities[position] + 0.1 * Float(min(shared[index], 3))))
            } else if shared[index] > 0 {
                ranked.append((index, Float(shared[index])))
            }
        }
        // Something is always closest in meaning. Without a word in common, one is enough.
        var isWordlessTaken = false
        return ranked.sorted { ($0.score, $1.index) > ($1.score, $0.index) }
            .filter { candidate in
                guard shared[candidate.index] == 0 else { return true }
                defer { isWordlessTaken = true }
                return !isWordlessTaken
            }
            .prefix(limit).map { candidates[$0.index] }
    }

    /// How long a conversation that has read a claim can go on after the last claim is gone.
    private static let conversationLifetime: TimeInterval = 30 * 24 * 60 * 60

    /// The mark for a text that a model wrote, or `nil` where it cannot have read another app's
    /// claim. Nothing here tells one conversation from another, so it does not try.
    package func mark(
        forModelText text: String,
        bySentence: Bool = false,
        store: MemoryOrchestrator
    ) async -> SharedClaim.Mark? {
        do {
            if let name = try await source(ofClaimRepeatedIn: text, bySentence: bySentence, store: store) {
                return .repeats(appName: name)
            }
            guard let lastClaimAt = try loadState()?.lastClaimAt else { return nil }
            return !claims.isEmpty || Date().timeIntervalSince(lastClaimAt) < Self.conversationLifetime ? .possible : nil
        } catch {
            WaxDiagnostics.logSwallowed(
                error,
                context: "comparing a new memory with facts from other apps",
                fallback: "it is saved as one that may repeat them"
            )
            return .possible
        }
    }

    /// The app whose claim `text` says again, going by its words.
    ///
    /// - Parameter bySentence: For notes about many things, which can use a claim's words here and
    ///   there without saying it. A text much longer than a claim repeats it only when one of
    ///   its sentences does.
    private func source(
        ofClaimRepeatedIn text: String,
        bySentence: Bool = false,
        store: MemoryOrchestrator
    ) async throws -> String? {
        let words = SharedClaim.words(in: text)
        let sentences = bySentence
            ? text.split(whereSeparator: { ".!?;\n".contains($0) }).map { SharedClaim.words(in: String($0)) }
            : []
        return try await allClaims(store: store).first {
            let said = SharedClaim.words(in: $0.text)
            guard !said.isEmpty, said.isSubset(of: words) else { return false }
            guard bySentence, words.count > 3 * said.count else { return true }
            return sentences.contains(where: said.isSubset(of:))
        }?.appName
    }

    // MARK: Forgetting

    /// Forgets another app's claim: hides it from every app now, and from the store of the app
    /// that shared it when that app next runs. `false` when the folder has no such claim.
    package func forgetClaim(_ id: MemoryID, store: MemoryOrchestrator) async throws -> Bool {
        try await mutex.withLock { [self] in
            try await update(store: store, force: false)
            let named = await claims.filter { $0.id == id }
            guard !named.isEmpty, var state = try loadState(), state.isOn else { return false }
            for folderID in named.flatMap(\.folderIDs) { state.forgotten[folderID] = Date() }
            try save(state)
            try await update(store: store, force: true)
            if let problem = await problem { throw Memory.SharingError.notWritten(problem) }
            return true
        }
    }

    /// Forgets here what was forgotten in another app since the last call. Before anything is read
    /// from the store, so that a forget elsewhere is in effect as soon as its file has arrived.
    package func catchUp(_ store: MemoryOrchestrator) async {
        do {
            try await mutex.withLock { [self] in try await update(store: store, force: false) }
        } catch {
            WaxDiagnostics.logSwallowed(
                error,
                context: "reading the shared folder",
                fallback: "it is read again with the next call"
            )
        }
    }

    /// Brings the folder up to date after this store changed. The change itself is saved
    /// already, so a folder that cannot be reached now is tried again later.
    package func storeDidChange(_ store: MemoryOrchestrator) async {
        do {
            try await mutex.withLock { [self] in
                await markForPublishing()
                try await update(store: store, force: false)
            }
        } catch {
            needsPublishing = true
            WaxDiagnostics.logSwallowed(
                error,
                context: "updating the shared folder",
                fallback: "it is updated with the next call"
            )
        }
    }

    // MARK: The folder and the store, compared

    /// Reads what changed in the folder, forgets here what was forgotten elsewhere, and writes
    /// this app's file when it no longer says what it should. Runs under ``mutex``.
    ///
    /// Every step can be repeated: stopping anywhere leaves work for the next call and nothing
    /// half done.
    private func update(store: MemoryOrchestrator, force: Bool) async throws {
        guard var state = try loadState(), state.isOn else {
            clear()
            return
        }
        let folder: SharedFolder
        let names: [String]
        do {
            folder = try openFolder(&state)
            guard folder.isAvailable else { throw Memory.SharingError.folderUnavailable }
            names = try folder.bundleNames()
        } catch {
            // Without the folder nobody can say whether a claim still stands.
            clear()
            problem = Self.describe(error)
            needsPublishing = true
            return
        }
        let before = state
        if !claims.isEmpty, Date().timeIntervalSince(state.lastClaimAt ?? .distantPast) > 24 * 60 * 60 {
            state.lastClaimAt = Date()
        }
        let didRead = readChanges(in: folder, names: names, state: &state)
        let ownFileChanged = folder.fingerprint(of: state.fileName) != ownFingerprint
        guard force || didRead || needsPublishing || ownFileChanged || problem != nil else {
            if state != before { try save(state) }
            return
        }

        // First on disk, so that a forget seen once is carried out even if this stops here.
        if state != before { try save(state) }
        try await carryOutForgets(state: &state, store: store)
        do {
            try await publish(to: folder, state: &state, store: store)
            ownFingerprint = folder.fingerprint(of: state.fileName)
            needsPublishing = false
            problem = nil
        } catch {
            needsPublishing = true
            problem = Self.describe(error)
        }
        await collectClaims(state: state, store: store)
        if !claims.isEmpty {
            // Before anyone gets to read them.
            state.lastClaimAt = Date()
            do {
                try save(state)
            } catch {
                claims = []
                throw error
            }
        }
    }

    /// - Returns: Whether any app's file is new, changed or gone.
    private func readChanges(in folder: SharedFolder, names: [String], state: inout SharingState) -> Bool {
        var didChange = false
        let others = names.filter { $0 != state.fileName }.prefix(64)
        for name in readings.keys where !others.contains(name) {
            readings[name] = nil
            didChange = true
        }
        for name in others {
            let fingerprint = folder.fingerprint(of: name)
            if let known = readings[name], known.fingerprint == fingerprint { continue }
            didChange = true
            var reading = Reading(fingerprint: fingerprint, contents: nil, state: .incomplete)
            do {
                let contents = try folder.read(name)
                reading.contents = contents
                reading.state = Self.isTrusted(contents, as: state.apps[name]) ? .current : .untrusted
            } catch PortableBundle.ReadError.tooLarge {
                reading.state = .unreadable
            } catch PortableBundle.ReadError.unsupportedFormat {
                reading.state = .unreadable
            } catch {
                reading.state = .incomplete
            }
            if reading.state == .current, let contents = reading.contents {
                state.apps[name, default: .init(signer: contents.signer, writtenAt: contents.writtenAt)].writtenAt
                    = contents.writtenAt
                if state.apps[name]?.signer == nil { state.apps[name]?.signer = contents.signer }
                if state.apps[name]?.isIgnored != true {
                    state.forgottenElsewhere.formUnion(contents.bundle.tombstones.map(\.targetID))
                }
            }
            readings[name] = reading
        }
        return didChange
    }

    private static func isTrusted(_ contents: PortableBundle.Contents, as known: SharingState.KnownApp?) -> Bool {
        guard let known else { return true }
        if let signer = known.signer, signer != contents.signer { return false }
        return contents.writtenAt >= known.writtenAt
    }

    /// Only entries this app has shared: another app cannot name anything else and have it go.
    private func carryOutForgets(state: inout SharingState, store: MemoryOrchestrator) async throws {
        let forgotten = state.forgottenElsewhere.union(state.forgotten.keys)
        for shared in state.shared
        where !shared.writtenIDs.map(\.description).allSatisfy({ !forgotten.contains($0) }) {
            for id in [shared.id] + shared.writtenIDs.subtracting([shared.id]) {
                do {
                    try await store.perform(.forget(id, user: nil))
                } catch Memory.EntryError.notFound {
                    // Gone already, or went with another version.
                }
            }
        }
    }

    private func publish(to folder: SharedFolder, state: inout SharingState, store: MemoryOrchestrator) async throws {
        var bundle = PortableBundle(appName: state.appName, facts: [], tombstones: [])
        var remaining: [SharingState.SharedEntry] = []
        for var shared in state.shared {
            let entry = try await store.shareableEntry(shared.id)
            switch entry.state {
            case .forgotten:
                for id in shared.writtenIDs.union(entry.versionIDs) where state.forgotten[id.description] == nil {
                    state.forgotten[id.description] = Date()
                }
                continue
            case .unknown:
                continue
            case .outdated:
                break
            case .current:
                // A correction may say what the person would not have shared.
                let facts = entry.facts.filter {
                    !entry.isKeptOnDevice && $0.text.count <= SharedClaim.maxTextLength && Self.isSafeToShare($0.text)
                }
                if !facts.isEmpty {
                    let earlier = shared.writtenIDs.subtracting(entry.versionIDs).map(\.description)
                    bundle.facts += facts.map { fact in
                        var fact = fact
                        fact.earlierIDs += earlier
                        return fact
                    }
                    shared.writtenIDs.formUnion(entry.versionIDs)
                }
            }
            remaining.append(shared)
        }
        state.shared = remaining
        bundle.tombstones = state.forgotten.map { .init(targetID: $0.key, deletedAt: $0.value) }
        // Before the file: an entry in the folder that this app does not know it shared could
        // not be forgotten from another app.
        try save(state)

        let publicKey = try DetachedSignature.publicKey(of: state.signingKey)
        if let written = try? folder.read(state.fileName), written.signer == publicKey,
           written.files == bundle.recordFiles(), written.bundle.appName == state.appName {
            state.lastWrittenAt = max(state.lastWrittenAt ?? .distantPast, written.writtenAt)
            return
        }
        // Never earlier than the last one, even if the clock was set back: readers refuse
        // older copies. Times in the file have whole seconds.
        let writtenAt = max(Date(), (state.lastWrittenAt ?? .distantPast).addingTimeInterval(1))
        state.lastWrittenAt = writtenAt
        try save(state)
        try folder.write(try bundle.files(writtenAt: writtenAt, key: state.signingKey), to: state.fileName)
    }

    private func collectClaims(state: SharingState, store: MemoryOrchestrator) async {
        let forgotten = state.forgottenElsewhere.union(state.forgotten.keys)
        var found: [SharedClaim] = []
        var listed: [App] = []
        var names: Set<String> = [state.appName.lowercased()]
        for (file, reading) in readings.sorted(by: { $0.key < $1.key }) {
            // The name is whatever the file says. Two that look the same are told apart.
            var name = SharedClaim.name(reading.contents?.bundle.appName ?? Self.name(fromFile: file))
            if !names.insert(name.lowercased()).inserted {
                name += " \(file.dropLast(PortableBundle.fileExtension.count + 1).suffix(8))"
                names.insert(name.lowercased())
            }
            let isIgnored = state.apps[file]?.isIgnored == true
            var count = 0
            if reading.state == .current, !isIgnored, let contents = reading.contents {
                for fact in contents.bundle.facts {
                    let folderIDs = [fact.id] + fact.earlierIDs
                    guard !folderIDs.contains(where: forgotten.contains) else { continue }
                    let id = MemoryID(fact.id) ?? MemoryID(uuid: UUID(hashing: Data("\(file)\n\(fact.id)".utf8)))
                    // This store's own, from another device of the same person or from an app
                    // that copies IDs. Forgetting such a claim must not reach the real one.
                    guard await store.entryFrame(id) == nil else { continue }
                    let text = SharedClaim.oneLine(fact.text, maxLength: SharedClaim.maxTextLength)
                    guard !text.isEmpty else { continue }
                    found.append(SharedClaim(
                        id: id,
                        folderIDs: folderIDs,
                        text: text,
                        key: fact.key.map { SharedClaim.oneLine($0, maxLength: SharedClaim.maxNameLength) },
                        appName: name,
                        appID: file,
                        validFrom: fact.validFrom
                    ))
                    count += 1
                }
            }
            listed.append(App(id: file, name: name, state: isIgnored ? .ignored : reading.state, claimCount: count))
        }
        claims = found
        apps = listed
    }

    private static func name(fromFile file: String) -> String {
        String(file.dropLast(PortableBundle.fileExtension.count + 1))
    }

    private static func isSafeToShare(_ text: String) -> Bool {
        PrivateContentFilter.scrub(text) == text
    }

    private static func describe(_ error: any Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    // MARK: State

    private nonisolated func loadState() throws -> SharingState? { try SharingState.load(from: stateURL) }

    private nonisolated func save(_ state: SharingState) throws { try state.save(to: stateURL, protection: protection) }

    private func openFolder(_ state: inout SharingState) throws -> SharedFolder {
        // Looked up again when it is not where it was: a bookmark follows a folder that moved.
        if let folder, folder.bookmark == state.folder, folder.folder.isAvailable { return folder.folder }
        let resolved = try SharedFolder.resolve(state.folder)
        if let renewed = resolved.renewed { state.folder = renewed }
        folder = (state.folder, resolved.folder)
        return resolved.folder
    }

    private func isSameFolder(_ bookmark: Data, as url: URL) -> Bool {
        guard let known = try? SharedFolder.resolve(bookmark).folder.url else { return false }
        return known.resolvingSymlinksInPath().standardizedFileURL.path
            == url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    private func reset(to picked: SharedFolder, bookmark: Data) {
        clear()
        folder = (bookmark, picked)
    }

    private func clear() {
        folder = nil
        readings = [:]
        ownFingerprint = nil
        claims = []
        apps = []
        problem = nil
        needsPublishing = true
    }

    private func markForPublishing() { needsPublishing = true }
}
