import Foundation
import Testing
@testable import Wax
import WaxCore

/// A server that fails the way CloudKit does: it refuses a save that did not start from the
/// current version, loses replies, and lists changes since a token.
private actor FlakyServer {
    struct Row { var bytes: Data?; var tag: Int }
    enum SaveResult { case saved(tag: Int), conflict(bytes: Data, tag: Int) }

    private(set) var rows: [String: Row] = [:]
    private var tag = 0

    func save(_ name: String, _ bytes: Data, from base: Int?) -> SaveResult {
        if let row = rows[name], let current = row.bytes, row.tag != base {
            return .conflict(bytes: current, tag: row.tag)
        }
        tag += 1
        rows[name] = Row(bytes: bytes, tag: tag)
        return .saved(tag: tag)
    }

    func delete(_ name: String) {
        tag += 1
        rows[name] = Row(bytes: nil, tag: tag)
    }

    func changes(since token: Int, limit: Int) -> (rows: [(name: String, row: Row)], token: Int) {
        let page = rows.filter { $0.value.tag > token }.sorted { $0.value.tag < $1.value.tag }.prefix(limit)
        return (page.map { ($0.key, $0.value) }, page.last?.value.tag ?? token)
    }

    var stored: [String: Data] { rows.compactMapValues(\.bytes) }
}

private struct Device {
    let folder: URL
    let memory: MemoryOrchestrator
    let sync: RemoteSync

    init(folder: URL) async throws {
        self.folder = folder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var config = OrchestratorConfig.default
        config.enableVectorSearch = false
        memory = try await MemoryOrchestrator(at: folder.appendingPathComponent("memory.wax"), config: config)
        sync = RemoteSync(
            lease: StoreLease(pinned: memory),
            progressURL: folder.appendingPathComponent("memory.wax.sync"),
            fileProtection: .completeUntilFirstUserAuthentication
        )
        try await sync.load()
    }

    /// One pass as the CloudKit transport makes it. `losesReplies` drops every confirmation.
    func pass(_ server: FlakyServer, losesReplies: Bool = false) async throws {
        let token = await sync.progress.transportState.flatMap { Int(String(decoding: $0, as: UTF8.self)) } ?? 0
        let (rows, newToken) = await server.changes(since: token, limit: 5)
        try await sync.receive(rows.compactMap { name, row in row.bytes.map { (name: name, bytes: $0) } })
        try await sync.confirm(deleted: rows.filter { $0.row.bytes == nil }.map(\.name))
        try await sync.setTransportState(Data(String(newToken).utf8))

        let changes = try await sync.changes()
        for payload in try await sync.payloads(for: changes.saves) {
            var result = await server.save(payload.name.rawValue, payload.bytes, from: nil)
            var sent = payload
            if case .conflict(let bytes, let tag) = result {
                try await sync.receive([(name: payload.name.rawValue, bytes: bytes)])
                guard try await sync.changes().saves.contains(payload.name),
                      let merged = try await sync.payloads(for: [payload.name]).first else { continue }
                sent = merged
                result = await server.save(merged.name.rawValue, merged.bytes, from: tag)
            }
            if case .saved = result, !losesReplies { try await sync.confirm(saved: [sent]) }
        }
        for name in changes.deletes {
            await server.delete(name.rawValue)
            if !losesReplies { try await sync.confirm(deleted: [name.rawValue]) }
        }
    }

    func texts() async throws -> [UUID: String] {
        Dictionary(uniqueKeysWithValues: try await memory.currentSyncEntries().map { ($0.id, $0.text) })
    }
}

private func withFolder(_ body: (URL) async throws -> Void) async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("wax-remote-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    try await body(folder)
}

private func settle(_ devices: [Device], _ server: FlakyServer) async throws {
    for _ in 0..<30 {
        for device in devices { try await device.pass(server) }
        let latest = await server.changes(since: 0, limit: .max).token
        var isQuiet = true
        for device in devices {
            let token = await device.sync.progress.transportState.map { String(decoding: $0, as: UTF8.self) }
            isQuiet = try await device.sync.changes().isEmpty && token == String(latest) && isQuiet
        }
        if isQuiet { return }
    }
    Issue.record("devices are still exchanging records after 30 rounds")
}

private func entry(_ id: UUID, _ text: String, _ metadata: [String: String] = [:]) -> SyncRecord {
    .entry(SyncEntry(id: id, savedAtMs: 1_000, text: text, metadata: metadata))
}

@Suite struct RemoteSyncTests {
    @Test func memoriesReachTheOtherDeviceAndForgettingRemovesThemFromTheServer() async throws {
        try await withFolder { folder in
            let server = FlakyServer()
            let phone = try await Device(folder: folder.appendingPathComponent("phone"))
            let pad = try await Device(folder: folder.appendingPathComponent("pad"))
            let kept = UUID(), forgotten = UUID()
            try await phone.memory.mergeSyncRecords([entry(kept, "Lives in Utrecht"), entry(forgotten, "Secret plan")])
            try await phone.pass(server, losesReplies: true)
            try await settle([phone, pad], server)
            #expect(try await pad.texts() == [kept: "Lives in Utrecht", forgotten: "Secret plan"])

            try await pad.memory.mergeSyncRecords([.forget(forgotten)])
            try await pad.pass(server, losesReplies: true)
            try await settle([phone, pad], server)
            #expect(try await phone.texts() == [kept: "Lives in Utrecht"])
            let stored = await server.stored
            #expect(!stored.keys.contains("entry-\(MemoryID(uuid: forgotten))"))
            #expect(!stored.values.contains { $0.range(of: Data("Secret".utf8)) != nil })
        }
    }

    @Test func cutsMadeOnBothDevicesWhileOfflineReachTheServerCombined() async throws {
        try await withFolder { folder in
            let server = FlakyServer()
            let phone = try await Device(folder: folder.appendingPathComponent("phone"))
            let pad = try await Device(folder: folder.appendingPathComponent("pad"))
            let id = UUID()
            try await phone.memory.mergeSyncRecords([entry(id, "Priya met Nadia")])
            try await settle([phone, pad], server)
            try await phone.memory.mergeSyncRecords([.redact(SyncRedaction(target: id, range: 0..<5))])
            try await pad.memory.mergeSyncRecords([.redact(SyncRedaction(target: id, range: 10..<15))])
            try await settle([pad, phone], server)
            for device in [phone, pad] { #expect(try await device.texts() == [id: "      met      "]) }
            for bytes in await server.stored.values {
                #expect(bytes.range(of: Data("Priya".utf8)) == nil && bytes.range(of: Data("Nadia".utf8)) == nil)
            }
        }
    }

    @Test func deviceOnlyMemoriesNeverReachTheServer() async throws {
        try await withFolder { folder in
            let server = FlakyServer()
            let phone = try await Device(folder: folder.appendingPathComponent("phone"))
            let secret = UUID(), shared = UUID(), fact = UUID(), factOfFact = UUID(), closed = UUID()
            let deviceOnly = [SyncFormat.deviceOnlyKey: "true"]
            try await phone.memory.mergeSyncRecords([
                entry(secret, "PRIVATE diagnosis", deviceOnly),
                entry(closed, "PRIVATE old", deviceOnly),
                entry(shared, "Likes tea"),
                // Neither fact is marked: what it was read from decides.
                entry(fact, "PRIVATE fact", [SyncEntry.sourcesKey: "\(shared):0-3\n\(secret):0-7"]),
                entry(factOfFact, "PRIVATE again", [SyncEntry.sourcesKey: "\(fact):0-7"]),
                .close(SyncClose(id: UUID(), target: closed, closedAtMs: 5)),
                .redact(SyncRedaction(target: secret, range: 0..<2)),
            ])
            try await phone.pass(server)
            // Forgetting must not send even the ID.
            try await phone.memory.mergeSyncRecords([.forget(secret), .forget(fact)])
            try await settle([phone], server)
            #expect(await Set(server.rows.keys) == ["entry-\(MemoryID(uuid: shared))"])

            let compacted = folder.appendingPathComponent("compacted")
            try FileManager.default.createDirectory(at: compacted, withIntermediateDirectories: true)
            _ = try await phone.memory.rewriteLiveSet(to: compacted.appendingPathComponent("memory.wax"), options: .init())
            try await settle([Device(folder: compacted)], server)
            #expect(await Set(server.rows.keys) == ["entry-\(MemoryID(uuid: shared))"])
        }
    }

    /// Through the calls apps make, with every kind of change to a memory kept on the device.
    @Test func keepOnDeviceHoldsForFactsCorrectionsAndForgetting() async throws {
        try await withFolder { folder in
            let server = FlakyServer()
            let phone = try await Device(folder: folder.appendingPathComponent("phone"))
            let memory = Memory(orchestrator: phone.memory)
            let shared = try await memory.remember("Lives in Utrecht")
            let diagnosis = try await memory.remember("Secret: allergic to penicillin", keepOnDevice: true)
            let appointment = try await memory.remember("Secret: dentist on Monday", keepOnDevice: true)
            try await settle([phone], server)
            let fact = try await memory.learn("Secret allergy", key: "allergy", from: [Memory.Source(diagnosis)])
            try await settle([phone], server)
            _ = try await memory.correct(diagnosis, to: "Secret: allergic to amoxicillin")
            _ = try await memory.learn("Secret allergy to amoxicillin", key: "allergy", from: [Memory.Source(diagnosis)])
            try await memory.forget(appointment)
            try await settle([phone], server)

            let rows = await server.rows
            #expect(rows.compactMap { $0.value.bytes == nil ? nil : $0.key } == ["entry-\(shared)"])
            for (name, row) in rows {
                for id in [diagnosis, appointment, fact] { #expect(!name.contains(id.description)) }
                #expect(row.bytes.map { String(decoding: $0, as: UTF8.self).contains("Secret") } != true)
            }
        }
    }

    @Test func recordsDeletedByThePersonStayDeletedAfterAReopen() async throws {
        try await withFolder { folder in
            let phone = try await Device(folder: folder.appendingPathComponent("phone"))
            try await phone.sync.adopt(account: "one")
            try await phone.sync.restart(stoppedByDeletion: true)
            try await phone.sync.load()
            #expect(await phone.sync.progress.isStoppedByDeletion == true)
            #expect(await phone.sync.progress.account == "one")
            try await phone.sync.restart()
            try await phone.sync.load()
            #expect(await phone.sync.progress.isStoppedByDeletion == nil)
        }
    }

    @Test func aStoreRestoredFromAnOlderCopyFetchesWhatItLost() async throws {
        try await withFolder { folder in
            let server = FlakyServer()
            let home = folder.appendingPathComponent("phone")
            let store = home.appendingPathComponent("memory.wax"), copy = folder.appendingPathComponent("copy.wax")
            let first = UUID(), second = UUID()
            var phone = try await Device(folder: home)
            try await phone.memory.mergeSyncRecords([entry(first, "First")])
            try await settle([phone], server)
            try await phone.memory.close()
            try FileManager.default.copyItem(at: store, to: copy)

            phone = try await Device(folder: home)
            try await phone.memory.mergeSyncRecords([entry(second, "Second")])
            try await settle([phone], server)
            try await phone.memory.close()
            try FileManager.default.removeItem(at: store)
            try FileManager.default.moveItem(at: copy, to: store)

            phone = try await Device(folder: home)
            try await settle([phone], server)
            #expect(try await phone.texts() == [first: "First", second: "Second"])
        }
    }

    @Test func recordsFromANewerWaxAreKeptAsideAndNotOverwritten() async throws {
        try await withFolder { folder in
            let server = FlakyServer()
            _ = await server.save("future-1", Data([9, 9, 9]), from: nil)
            let phone = try await Device(folder: folder.appendingPathComponent("phone"))
            try await phone.memory.mergeSyncRecords([entry(UUID(), "Mine")])
            try await settle([phone], server)
            #expect(await phone.sync.progress.unreadable == ["future-1"])
            #expect(await server.stored["future-1"] == Data([9, 9, 9]))
        }
    }

    @Test func anotherAccountStartsFromNothing() async throws {
        try await withFolder { folder in
            let server = FlakyServer()
            let phone = try await Device(folder: folder.appendingPathComponent("phone"))
            try await phone.sync.adopt(account: "one")
            try await phone.memory.mergeSyncRecords([entry(UUID(), "Mine")])
            try await settle([phone], server)
            try await phone.sync.adopt(account: "two")
            #expect(try await phone.sync.changes().saves.count == 1)
            #expect(await phone.sync.progress.transportState == nil)
        }
    }
}
