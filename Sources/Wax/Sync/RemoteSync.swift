import Foundation
import WaxCore

/// Decides what to send to and delete from a remote record store, and takes in what it sends.
///
/// Knows nothing about the service behind it. It remembers which version of each record the
/// server has and compares that with the store's own records, so a lost reply, a crash or a
/// restored backup only costs a repeated send or fetch.
actor RemoteSync {
    /// Kept in a file beside the store. Losing it is safe: everything is compared again.
    struct Progress: Codable, Equatable {
        /// The version of each record on the server, by name.
        var onServer: [String: Data] = [:]
        /// Records only a newer Wax can read. Fetched again once this one can.
        var unreadable: Set<String> = []
        var codecVersion = SyncRecord.codecVersion
        /// The account the server's records belong to.
        var account: String?
        /// The person deleted the server's records, so nothing is sent until they say so.
        var isStoppedByDeletion: Bool?
        /// The transport's own state, such as how far it has fetched.
        var transportState: Data?
    }

    struct Changes: Equatable {
        var saves: Set<SyncRecordName> = []
        var deletes: Set<SyncRecordName> = []

        var isEmpty: Bool { saves.isEmpty && deletes.isEmpty }
    }

    struct Payload: Equatable {
        var name: SyncRecordName
        var version: Data
        var bytes: Data
    }

    private let lease: StoreLease
    private let progressURL: URL
    private let fileProtection: StoreFileProtection
    private(set) var progress = Progress()

    init(lease: StoreLease, progressURL: URL, fileProtection: StoreFileProtection) {
        self.lease = lease
        self.progressURL = progressURL
        self.fileProtection = fileProtection
    }

    /// Reads the saved progress, and drops it when it claims more than the store holds: the
    /// store was restored from an older copy, so what it is missing must be fetched again.
    func load() async throws {
        guard let data = try? Data(contentsOf: progressURL),
              let saved = try? JSONDecoder().decode(Progress.self, from: data) else {
            progress = Progress()
            return
        }
        progress = saved
        let ledger = try await ledger()
        let isMissingRecords = saved.onServer.keys.contains { name in
            SyncRecordName(rawValue: name).map { !ledger.contains($0) } ?? false
        }
        let canReadMore = !saved.unreadable.isEmpty && saved.codecVersion < SyncRecord.codecVersion
        if isMissingRecords || canReadMore {
            try restart(stoppedByDeletion: saved.isStoppedByDeletion == true)
        }
    }

    /// Forgets what the server has, so everything is fetched and compared again.
    func restart(stoppedByDeletion: Bool = false) throws {
        progress = Progress(account: progress.account, isStoppedByDeletion: stoppedByDeletion ? true : nil)
        try persist()
    }

    /// Binds the progress to an account. What another account's server had says nothing here.
    func adopt(account: String) throws {
        if progress.account != account {
            progress = Progress(account: account)
        }
        try persist()
    }

    func setTransportState(_ state: Data) throws {
        progress.transportState = state
        try persist()
    }

    /// What the server lacks or should no longer have.
    func changes() async throws -> Changes {
        let ledger = try await ledger()
        var changes = Changes()
        for (name, version) in ledger.outgoing where progress.onServer[name.rawValue] != version {
            changes.saves.insert(name)
        }
        for id in ledger.state.forgotten {
            let entry = SyncRecordName(kind: .entry, id: id)
            if progress.onServer[entry.rawValue] != nil { changes.deletes.insert(entry) }
        }
        return changes
    }

    /// The bytes to send now. Leaves out names the store no longer sends.
    func payloads(for names: some Sequence<SyncRecordName> & Sendable) async throws -> [Payload] {
        let records = try await lease.use { try await $0.syncRecords(named: names) }
        return try records.map {
            Payload(name: $0.name, version: try $0.version(), bytes: try $0.encoded())
        }
    }

    /// Takes in fetched records. Call ``changes()`` afterwards: a record that lost to this
    /// store's version, or an entry already forgotten here, has to be replaced or deleted.
    func receive(_ fetched: [(name: String, bytes: Data)]) async throws {
        var records: [SyncRecord] = []
        var versions: [String: Data] = [:]
        var unreadable: Set<String> = []
        for (name, bytes) in fetched {
            // The name is only a label. A record counts under the name its content gives it.
            guard let record = try? SyncRecord(encoded: bytes), record.name.rawValue == name else {
                unreadable.insert(name)
                continue
            }
            records.append(record)
            versions[name] = try record.version()
        }
        let merging = records
        if !merging.isEmpty {
            try await lease.use { try await $0.mergeSyncRecords(merging) }
        }
        // Only after the merge is committed: a crash before it must fetch these again.
        progress.onServer.merge(versions) { _, new in new }
        progress.unreadable.subtract(versions.keys)
        progress.unreadable.formUnion(unreadable)
        progress.codecVersion = SyncRecord.codecVersion
        try persist()
    }

    /// Records the server confirmed or reported as deleted.
    func confirm(saved: [Payload] = [], deleted: [String] = []) throws {
        for payload in saved { progress.onServer[payload.name.rawValue] = payload.version }
        for name in deleted {
            progress.onServer[name] = nil
            progress.unreadable.remove(name)
        }
        try persist()
    }

    private func ledger() async throws -> SyncLedger {
        try await lease.use { try await $0.syncLedger() }
    }

    private func persist() throws {
        try JSONEncoder().encode(progress).write(to: progressURL, options: .atomic)
        try fileProtection.apply(to: progressURL)
    }
}

extension SyncRecord {
    /// Tells versions of a record apart, as ``SyncLedger/outgoing`` does.
    fileprivate func version() throws -> Data {
        guard case .entry(let entry) = self else { return Data() }
        return try entry.digest()
    }
}
