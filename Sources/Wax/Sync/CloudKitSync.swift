#if canImport(CloudKit)
import CloudKit
import Foundation
import WaxCore

/// Moves a store's sync records through the person's own iCloud, in their private database.
///
/// `CKSyncEngine` schedules the work, retries, and listens for pushes; ``RemoteSync`` decides
/// what to send. Record contents are encrypted fields, so they are end-to-end encrypted for
/// people who turn on Advanced Data Protection.
actor CloudKitSync: CKSyncEngineDelegate {
    private static let recordType = "WaxRecord"
    private static let bytesField = "bytes"
    private static let assetField = "asset"
    /// CloudKit refuses a record above 1 MB, assets excluded.
    private static let maxInlineBytes = 700_000
    /// CloudKit takes 250 records and about 2 MB in one request.
    private static let maxBatchRecords = 200
    private static let maxBatchBytes = 1_500_000

    private let container: CKContainer
    private let zoneID: CKRecordZone.ID
    private let remote: RemoteSync
    private var engine: CKSyncEngine?
    private(set) var status = Memory.SyncStatus.starting
    private var statusObservers: [UUID: AsyncStream<Memory.SyncStatus>.Continuation] = [:]
    /// The server's copy of a record a save must start from, after CloudKit refused one that
    /// did not.
    private var serverCopies: [CKRecord.ID: CKRecord] = [:]
    /// What the batch being sent holds, to know which version CloudKit confirms.
    private var inFlight: [CKRecord.ID: RemoteSync.Payload] = [:]
    private var assetFiles: [CKRecord.ID: URL] = [:]
    private var watcher: Task<Void, Never>?
    private var accountWatcher: Task<Void, Never>?
    private var retry: Task<Void, Never>?
    private var isStopped = false

    init(containerIdentifier: String?, zoneName: String, remote: RemoteSync) {
        container = containerIdentifier.map(CKContainer.init(identifier:)) ?? .default()
        zoneID = CKRecordZone.ID(zoneName: zoneName)
        self.remote = remote
    }

    // MARK: - Control

    /// Connects, then compares the store with the server after each element of `writes`.
    nonisolated func start(writes: AsyncStream<Void>) {
        Task { await watch(writes) }
    }

    private func watch(_ writes: AsyncStream<Void>) {
        guard !isStopped, watcher == nil else { return }
        watcher = Task { [weak self] in
            await self?.open()
            for await _ in writes {
                // A run of saves is compared once.
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { return }
                await self.storeDidChange()
            }
        }
        accountWatcher = Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(named: .CKAccountChanged).map({ _ in }) {
                await self?.accountDidChange()
            }
        }
    }

    /// Someone signed in while nothing was syncing. A running engine reports this itself.
    private func accountDidChange() async {
        guard engine == nil else { return }
        do {
            try await connect(adoptingAccount: false)
        } catch {
            set(Self.status(for: error))
        }
    }

    /// Connects again in a minute, for a failure that passes without a change to the store.
    private func retryLater() {
        retry?.cancel()
        retry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(60))
            guard !Task.isCancelled else { return }
            await self?.storeDidChange()
        }
    }

    private func open() async {
        do {
            try await remote.load()
            try await connect(adoptingAccount: false)
        } catch {
            set(Self.status(for: error))
            retryLater()
        }
    }

    func stop() {
        isStopped = true
        for task in [watcher, accountWatcher, retry] { task?.cancel() }
        watcher = nil
        accountWatcher = nil
        retry = nil
        engine = nil
        removeAssetFiles(for: Array(assetFiles.keys))
        for observer in statusObservers.values { observer.finish() }
        statusObservers = [:]
    }

    /// Fetches and sends now instead of when the system finds it convenient.
    func syncNow() async throws {
        if self.engine == nil { try await connect(adoptingAccount: false) }
        guard let engine else { return }
        try await engine.fetchChanges()
        try await queueChanges()
        try await engine.sendChanges()
    }

    /// Starts sending this store to the iCloud account that is signed in now, after the person
    /// changed accounts or removed the app's iCloud data.
    func useCurrentAccount() async throws {
        engine = nil
        try await remote.restart()
        try await connect(adoptingAccount: true)
    }

    func statusUpdates() -> AsyncStream<Memory.SyncStatus> {
        AsyncStream { continuation in
            let id = UUID()
            continuation.yield(status)
            guard !isStopped else { return continuation.finish() }
            statusObservers[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeObserver(id) }
            }
        }
    }

    private func removeObserver(_ id: UUID) {
        statusObservers[id] = nil
    }

    private func storeDidChange() async {
        do {
            if engine != nil {
                try await queueChanges()
            } else if status.isTemporary {
                // Not after a sign-out or an account change: nobody has confirmed the account.
                try await connect(adoptingAccount: false)
            }
        } catch {
            set(Self.status(for: error))
        }
    }

    private func connect(adoptingAccount: Bool) async throws {
        guard !isStopped else { return }
        guard await remote.progress.isStoppedByDeletion != true else { return set(.removedFromICloud) }
        switch try await container.accountStatus() {
        case .available:
            break
        case .noAccount, .restricted:
            return set(.signedOut)
        default:
            set(.waiting(reason: "iCloud is temporarily unavailable"))
            return retryLater()
        }
        let account = try await container.userRecordID().recordName
        let known = await remote.progress.account
        // Another person's memories must not move into this account on their own.
        guard known == nil || known == account || adoptingAccount else { return set(.accountChanged) }
        try await remote.adopt(account: account)

        let state = await remote.progress.transportState.flatMap {
            try? PropertyListDecoder().decode(CKSyncEngine.State.Serialization.self, from: $0)
        }
        // Another call may have connected while this one waited.
        guard !isStopped, self.engine == nil else { return }
        serverCopies = [:]
        inFlight = [:]
        let engine = CKSyncEngine(CKSyncEngine.Configuration(
            database: container.privateCloudDatabase,
            stateSerialization: state,
            delegate: self
        ))
        self.engine = engine
        if state == nil {
            engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: zoneID))])
        }
        set(.syncing)
        try await queueChanges()
    }

    /// Tells the engine about everything the server lacks. It keeps no duplicates.
    private func queueChanges() async throws {
        guard let engine else { return }
        let changes = try await remote.changes()
        guard !changes.isEmpty else {
            if engine.state.pendingRecordZoneChanges.isEmpty { set(.upToDate) }
            return
        }
        set(.syncing)
        engine.state.add(
            pendingRecordZoneChanges: changes.saves.map { .saveRecord(recordID($0)) }
                + changes.deletes.map { .deleteRecord(recordID($0)) }
        )
    }

    // MARK: - CKSyncEngineDelegate

    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        // An engine replaced by an account change can still deliver its last events.
        guard syncEngine === engine else { return }
        do {
            switch event {
            case .stateUpdate(let update):
                try await remote.setTransportState(PropertyListEncoder().encode(update.stateSerialization))
            case .accountChange(let change):
                handle(change)
            case .fetchedDatabaseChanges(let changes):
                try await handle(changes)
            case .fetchedRecordZoneChanges(let changes):
                try await handle(changes)
            case .sentRecordZoneChanges(let changes):
                try await handle(changes, engine: syncEngine)
            case .sentDatabaseChanges(let changes):
                if let failure = changes.failedZoneSaves.first { throw failure.error }
            case .didFetchChanges:
                try await queueChanges()
            case .didSendChanges:
                // Only looks. Queueing here would resend a record CloudKit keeps refusing in a
                // tight loop; the next change or fetch queues it again.
                if syncEngine.state.pendingRecordZoneChanges.isEmpty, try await remote.changes().isEmpty {
                    set(.upToDate)
                }
            default:
                break
            }
        } catch {
            WaxDiagnostics.logSwallowed(
                error,
                context: "iCloud sync event",
                fallback: "the store is compared with iCloud again on the next change or open"
            )
            set(Self.status(for: error))
            if case .fetchedRecordZoneChanges = event {
                // The engine considers these fetched. Start over so they come again.
                await refetch()
            }
        }
    }

    func nextRecordZoneChangeBatch(
        _ context: CKSyncEngine.SendChangesContext,
        syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.RecordZoneChangeBatch? {
        guard syncEngine === engine else { return nil }
        let scope = context.options.scope
        let pending = Array(
            syncEngine.state.pendingRecordZoneChanges.filter { scope.contains($0) }.prefix(Self.maxBatchRecords)
        )
        guard !pending.isEmpty else { return nil }
        var records: [CKRecord.ID: CKRecord] = [:]
        var tooMany: Set<CKRecord.ID> = []
        do {
            let names = pending.compactMap { change -> SyncRecordName? in
                guard case .saveRecord(let id) = change else { return nil }
                return SyncRecordName(rawValue: id.recordName)
            }
            var byteCount = 0
            for payload in try await remote.payloads(for: names) {
                let id = recordID(payload.name)
                // Assets are uploaded apart from the request.
                let size = payload.bytes.count > Self.maxInlineBytes ? 0 : payload.bytes.count
                guard byteCount + size <= Self.maxBatchBytes else {
                    tooMany.insert(id)
                    continue
                }
                byteCount += size
                records[id] = try record(for: payload, id: id)
                inFlight[id] = payload
            }
        } catch {
            WaxDiagnostics.logSwallowed(
                error,
                context: "iCloud sync batch",
                fallback: "the records stay queued and are sent with a later batch"
            )
            set(Self.status(for: error))
            return nil
        }
        let ready = records
        let batch = pending.filter { change in
            guard case .saveRecord(let id) = change else { return true }
            return !tooMany.contains(id)
        }
        return await CKSyncEngine.RecordZoneChangeBatch(pendingChanges: batch) { id in
            if let record = ready[id] { return record }
            // Forgotten since it was queued.
            syncEngine.state.remove(pendingRecordZoneChanges: [.saveRecord(id)])
            return nil
        }
    }

    // MARK: - Events

    private func handle(_ change: CKSyncEngine.Event.AccountChange) {
        switch change.changeType {
        case .signIn:
            break
        case .signOut:
            engine = nil
            set(.signedOut)
        case .switchAccounts:
            engine = nil
            set(.accountChanged)
        @unknown default:
            engine = nil
            set(.accountChanged)
        }
    }

    private func handle(_ changes: CKSyncEngine.Event.FetchedDatabaseChanges) async throws {
        guard let deletion = changes.deletions.first(where: { $0.zoneID == zoneID }) else { return }
        switch deletion.reason {
        case .encryptedDataReset:
            // The person lost their iCloud keys, not their memories: this device has them.
            engine = nil
            try await remote.restart()
            try await connect(adoptingAccount: false)
        default:
            // Someone removed the app's data from iCloud. Sending it back would undo that.
            engine = nil
            try await remote.restart(stoppedByDeletion: true)
            set(.removedFromICloud)
        }
    }

    private func handle(_ changes: CKSyncEngine.Event.FetchedRecordZoneChanges) async throws {
        let records = changes.modifications.map(\.record).filter { $0.recordID.zoneID == zoneID }
        if !records.isEmpty { try await receive(records) }
        let deleted = changes.deletions.filter { $0.recordID.zoneID == zoneID }.map(\.recordID)
        if !deleted.isEmpty {
            for id in deleted { serverCopies[id] = nil }
            try await remote.confirm(deleted: deleted.map(\.recordName))
        }
    }

    private func handle(_ changes: CKSyncEngine.Event.SentRecordZoneChanges, engine: CKSyncEngine) async throws {
        let saved = changes.savedRecords.compactMap { inFlight[$0.recordID] }
        for record in changes.savedRecords { serverCopies[record.recordID] = nil }
        var gone = changes.deletedRecordIDs.map(\.recordName)
        var conflicts: [CKRecord] = []
        var failure: CKError?
        for failed in changes.failedRecordSaves {
            let id = failed.record.recordID
            switch failed.error.code {
            case .serverRecordChanged:
                if let serverRecord = failed.error.serverRecord {
                    serverCopies[id] = serverRecord
                    conflicts.append(serverRecord)
                }
            case .zoneNotFound:
                engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: zoneID))])
                engine.state.add(pendingRecordZoneChanges: [.saveRecord(id)])
            case .unknownItem:
                // The copy this save started from has been deleted.
                serverCopies[id] = nil
                gone.append(id.recordName)
            default:
                // The engine retries what can be retried, such as a lost connection.
                failure = failure ?? failed.error
            }
        }
        for (id, error) in changes.failedRecordDeletes {
            if error.code == .unknownItem || error.code == .zoneNotFound {
                gone.append(id.recordName)
            } else {
                failure = failure ?? error
            }
        }
        let finished = changes.savedRecords.map(\.recordID) + changes.failedRecordSaves.map(\.record.recordID)
        for id in finished { inFlight[id] = nil }
        removeAssetFiles(for: finished)
        try await remote.confirm(saved: saved, deleted: gone)
        if !conflicts.isEmpty { try await receive(conflicts) }
        if let failure {
            set(Self.status(for: failure))
        } else if !conflicts.isEmpty || !gone.isEmpty {
            try await queueChanges()
        }
    }

    private func receive(_ records: [CKRecord]) async throws {
        try await remote.receive(try records.map { record in
            (name: record.recordID.recordName, bytes: try Self.bytes(in: record))
        })
    }

    /// Fetches everything again with a new engine, after a fetched change could not be stored.
    private func refetch() async {
        engine = nil
        do {
            try await remote.restart()
            set(.waiting(reason: "A change from iCloud could not be saved; fetching it again"))
            retryLater()
        } catch {
            set(Self.status(for: error))
        }
    }

    // MARK: - Records

    private func recordID(_ name: SyncRecordName) -> CKRecord.ID {
        CKRecord.ID(recordName: name.rawValue, zoneID: zoneID)
    }

    private func record(for payload: RemoteSync.Payload, id: CKRecord.ID) throws -> CKRecord {
        let record = serverCopies[id] ?? CKRecord(recordType: Self.recordType, recordID: id)
        guard payload.bytes.count > Self.maxInlineBytes else {
            record.encryptedValues[Self.bytesField] = payload.bytes
            record[Self.assetField] = nil
            return record
        }
        // CloudKit encrypts assets as it does encrypted fields.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("wax-sync-\(UUID().uuidString)")
        try payload.bytes.write(to: file, options: .atomic)
        removeAssetFiles(for: [id])
        assetFiles[id] = file
        record.encryptedValues[Self.bytesField] = nil as Data?
        record[Self.assetField] = CKAsset(fileURL: file)
        return record
    }

    private static func bytes(in record: CKRecord) throws -> Data {
        if let bytes = record.encryptedValues[bytesField] as Data? { return bytes }
        if let asset = record[assetField] as? CKAsset, let url = asset.fileURL { return try Data(contentsOf: url) }
        // Not a record this version can read; kept aside under its name.
        return Data()
    }

    private func removeAssetFiles(for ids: [CKRecord.ID]) {
        for id in ids {
            guard let file = assetFiles.removeValue(forKey: id) else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }

    // MARK: - Status

    private func set(_ newStatus: Memory.SyncStatus) {
        guard newStatus != status else { return }
        status = newStatus
        for observer in statusObservers.values { observer.yield(newStatus) }
    }

    private static func status(for error: any Error) -> Memory.SyncStatus {
        guard let error = error as? CKError else { return .waiting(reason: error.localizedDescription) }
        return switch error.code {
        case .quotaExceeded: .iCloudFull
        case .notAuthenticated: .signedOut
        default: .waiting(reason: error.localizedDescription)
        }
    }
}
#endif
