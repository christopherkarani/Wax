import Foundation
import Testing
@testable import Wax
import WaxCore

/// Three devices edit one memory while offline and sync in random order and pieces. Each run
/// uses real store files and compares every device with a model that knows only what the person
/// did, not how merging works.
///
/// `WAX_SYNC_ORDERS=10000` runs the full acceptance gate; the default is a quick sample.
@Suite struct SyncConvergenceTests {
    static let orders = ProcessInfo.processInfo.environment["WAX_SYNC_ORDERS"].flatMap(Int.init) ?? 60
    static let firstSeed = ProcessInfo.processInfo.environment["WAX_SYNC_SEED"].flatMap(UInt64.init) ?? 1

    @Test func offlineDevicesEndIdentical() async throws {
        try await run(.savesAndForgets)
    }

    @Test func offlineDevicesEndIdenticalWithFactsCorrectionsAndAnOlderStore() async throws {
        try await run(.everything)
    }

    /// A merge that stopped after its commit, before it deleted what a forget names.
    @Test func nextMergeFinishesAnInterruptedOne() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("wax-sync-\(UUID().uuidString).wax")
        defer { try? FileManager.default.removeItem(at: url) }
        var config = OrchestratorConfig.default
        config.enableVectorSearch = false
        let memory = try await MemoryOrchestrator(at: url, config: config)
        let forgotten = UUID(), closed = UUID(), kept = UUID()
        try await memory.mergeSyncRecords([forgotten, closed, kept].map {
            .entry(SyncEntry(id: $0, savedAtMs: 1, text: "memory \($0)"))
        })
        _ = try await memory.importDocumentsAdmitted([
            .init(
                text: "",
                metadata: [SyncFormat.targetKey: forgotten.uuidString],
                origin: .init(savedAtMs: 0, kind: SyncFormat.forgetKind, role: .system)
            ),
            .init(
                text: "",
                metadata: [SyncFormat.idKey: UUID().uuidString, SyncFormat.targetKey: closed.uuidString],
                origin: .init(savedAtMs: 2, kind: SyncFormat.closeKind, role: .system)
            ),
        ])
        try await memory.mergeSyncRecords([])
        let visible = await memory.wax.frameMetasIncludingPending().filter {
            SyncFormat.isEntry($0) && $0.status == .active && $0.supersededBy == nil
        }
        #expect(visible.map(SyncFormat.id(of:)) == [kept])
        try await memory.close()
    }

    /// An older Wax says that a memory was replaced only with a link on its frame. That frame goes
    /// when another device's copy with words cut takes its place, and the memory must stay closed.
    @Test func cutCopyFromAnotherDeviceKeepsAnOlderStoresCorrection() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("wax-sync-\(UUID().uuidString).wax")
        defer { try? FileManager.default.removeItem(at: url) }
        var config = OrchestratorConfig.default
        config.enableVectorSearch = false
        let memory = try await MemoryOrchestrator(at: url, config: config)
        // Which copy counts depends on their digests, so several cover both cases.
        let entries = (0..<12).map { SyncEntry(id: UUID(), savedAtMs: Int64($0), text: "memory \($0) secret") }
        try await memory.mergeSyncRecords(entries.map { .entry($0) })
        let replacement = try await memory.remember("replacement").frameId
        for frame in await memory.wax.frameMetasIncludingPending() where frame.id < replacement {
            try await memory.wax.supersede(supersededId: frame.id, supersedingId: replacement)
        }
        try await memory.flush()
        #expect(try await memory.currentSyncEntries().map(\.text) == ["replacement"])

        try await memory.mergeSyncRecords(entries.flatMap { entry -> [SyncRecord] in
            let cut = SyncRedaction(target: entry.id, range: 0..<6)
            var copy = entry
            copy.text = SyncRedaction.applying([cut.range], to: entry.text)
            return [.redact(cut), .entry(copy)]
        })
        #expect(try await memory.currentSyncEntries().map(\.text) == ["replacement"])
        try await memory.close()
    }

    /// The correction synced before the version it corrects. Forgetting it must reach that one too.
    @Test func forgettingACorrectionForgetsTheOldVersionThatHasNotArrived() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("wax-sync-\(UUID().uuidString).wax")
        defer { try? FileManager.default.removeItem(at: url) }
        var config = OrchestratorConfig.default
        config.enableVectorSearch = false
        let memory = try await MemoryOrchestrator(at: url, config: config)
        let old = SyncEntry(id: UUID(), savedAtMs: 1, text: "Lives at Secret street 1")
        let new = SyncEntry(
            id: UUID(),
            savedAtMs: 1,
            text: "Lives at Secret street 2",
            metadata: [EntryMetadata.replaces: SyncFormat.text(old.id)]
        )
        try await memory.mergeSyncRecords([.entry(new)])
        try await memory.perform(.forget(MemoryID(uuid: new.id), user: nil))
        try await memory.mergeSyncRecords([.entry(old)])
        #expect(try await memory.currentSyncEntries().isEmpty)
        #expect(try await memory.outgoingSyncRecords() == [
            SyncRecordName(kind: .forget, id: old.id), SyncRecordName(kind: .forget, id: new.id),
        ])
        try await memory.close()
    }


    /// Another device's correction is here and the close it came with is not. The person corrects
    /// the old version, which this device still lists.
    @Test func correctingAnOldVersionWhoseCloseHasNotArrivedLeavesOneVersion() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("wax-sync-\(UUID().uuidString).wax")
        defer { try? FileManager.default.removeItem(at: url) }
        var config = OrchestratorConfig.default
        config.enableVectorSearch = false
        let memory = try await MemoryOrchestrator(at: url, config: config)
        let old = SyncEntry(id: UUID(), savedAtMs: 1, text: "Lives in Lisbon")
        let new = SyncEntry(
            id: UUID(),
            savedAtMs: 1,
            text: "Lives in Porto",
            metadata: [EntryMetadata.replaces: SyncFormat.text(old.id)]
        )
        try await memory.mergeSyncRecords([.entry(old), .entry(new)])
        try await memory.perform(
            .correct(MemoryID(uuid: old.id), text: "Lives in Utrecht", user: nil, resolvesRelativeDates: false)
        )
        #expect(try await memory.currentSyncEntries().map(\.text) == ["Lives in Utrecht"])
        try await memory.mergeSyncRecords([.close(SyncClose(id: UUID(), target: old.id, closedAtMs: 2))])
        #expect(try await memory.currentSyncEntries().map(\.text) == ["Lives in Utrecht"])
        try await memory.close()
    }

    /// One device forgot a memory while another corrected it and learned a fact from the
    /// correction. Forgetting the fact's other source must not count the correction as gone.
    @Test func factStaysWhenOnlyAnOlderVersionOfItsSourceIsForgotten() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).wax")
        defer { try? FileManager.default.removeItem(at: url) }
        var config = OrchestratorConfig.default
        config.enableVectorSearch = false
        let memory = try await MemoryOrchestrator(at: url, config: config)
        let other = UUID(), old = UUID(), corrected = UUID(), fact = UUID()
        try await memory.mergeSyncRecords([
            .entry(SyncEntry(id: other, savedAtMs: 0, text: "Works at a bakery")),
            .entry(SyncEntry(
                id: corrected,
                savedAtMs: 1,
                text: "Lives in Porto",
                metadata: [EntryMetadata.replaces: SyncFormat.text(old)]
            )),
            .forget(old),
            .entry(SyncEntry(
                id: fact,
                savedAtMs: 2,
                kind: SyncFormat.factKind,
                text: "Is a baker in Porto",
                metadata: [SyncEntry.sourcesKey: "\(other):0-5\n\(corrected):0-5"]
            )),
        ])
        try await memory.perform(.forget(MemoryID(uuid: other), user: nil))
        #expect(try await Set(memory.currentSyncEntries().map(\.id)) == [corrected, fact])
        try await memory.perform(.forget(MemoryID(uuid: corrected), user: nil))
        #expect(try await memory.currentSyncEntries().isEmpty)
        try await memory.close()
    }

    private func run(_ kind: SyncSimulation.Edits) async throws {
        let workers = max(1, ProcessInfo.processInfo.activeProcessorCount)
        let totals = try await withThrowingTaskGroup(of: SyncSimulation.Tally.self) { group in
            for worker in 0..<workers {
                group.addTask {
                    var tally = SyncSimulation.Tally()
                    for order in stride(from: worker, to: Self.orders, by: workers) {
                        let seed = Self.firstSeed + UInt64(order)
                        do {
                            var simulation = SyncSimulation(seed: seed, edits: kind)
                            tally += try await simulation.run()
                        } catch {
                            throw SyncSimulation.Failure(seed: seed, edits: kind, reason: "\(error)")
                        }
                    }
                    return tally
                }
            }
            var totals = SyncSimulation.Tally()
            for try await tally in group { totals += tally }
            return totals
        }
        print("sync simulation (\(kind)): \(totals)")
        #expect(totals.orders == Self.orders)
        // A run in which nothing was forgotten or kept proves little.
        #expect(totals.forgets > 0)
        #expect(totals.kept > 0)
    }
}

struct SyncSimulation {
    enum Edits: Sendable { case savesAndForgets, everything }

    struct Failure: Error, CustomStringConvertible {
        var seed: UInt64
        var edits: Edits
        var reason: String
        var description: String { "WAX_SYNC_SEED=\(seed) (\(edits)): \(reason)" }
    }

    struct Tally: CustomStringConvertible {
        var orders = 0, saves = 0, facts = 0, corrections = 0, cuts = 0, forgets = 0, kept = 0, syncs = 0, reopens = 0, upgrades = 0

        static func += (lhs: inout Tally, rhs: Tally) {
            lhs.orders += rhs.orders
            lhs.saves += rhs.saves
            lhs.facts += rhs.facts
            lhs.corrections += rhs.corrections
            lhs.cuts += rhs.cuts
            lhs.forgets += rhs.forgets
            lhs.kept += rhs.kept
            lhs.syncs += rhs.syncs
            lhs.reopens += rhs.reopens
            lhs.upgrades += rhs.upgrades
        }

        var description: String {
            "\(orders) orders, \(saves) saves, \(facts) facts, \(corrections) corrections, \(cuts) cuts, \(forgets) forgets, "
                + "\(kept) entries kept, \(syncs) partial syncs, \(reopens) reopens, \(upgrades) upgrades"
        }
    }

    /// What the person did, whatever device they did it on.
    private struct Model {
        var texts: [UUID: String] = [:]
        var sources: [UUID: [UUID]] = [:]
        var forgotten: Set<UUID> = []
        var closed: Set<UUID> = []
        var deviceOnly: [UUID: Int] = [:]

        /// A fact goes when every memory it was read from has gone.
        func isGone(_ id: UUID) -> Bool {
            if forgotten.contains(id) { return true }
            guard let sources = sources[id], !sources.isEmpty else { return false }
            return sources.allSatisfy(isGone)
        }

        func current(on device: Int) -> [UUID: String] {
            texts.filter { id, _ in
                !isGone(id) && !closed.contains(id) && (deviceOnly[id] ?? device) == device
            }
        }
    }

    /// Records as a cloud database keeps them: by name, unordered, entry gone once forgotten.
    private struct Cloud {
        var records: [SyncRecordName: Data] = [:]

        mutating func save(_ record: SyncRecord) throws {
            records[record.name] = try record.encoded()
            if case .forget(let id) = record { records[SyncRecordName(kind: .entry, id: id)] = nil }
        }
    }

    private final class Device {
        let index: Int
        let url: URL
        var memory: MemoryOrchestrator
        /// Runs a Wax from before sync: it writes no IDs, closes or forgets, and cannot sync.
        var isOld = false
        /// The version of each record it last received.
        var received: [SyncRecordName: Data] = [:]

        init(index: Int, url: URL) async throws {
            self.index = index
            self.url = url
            memory = try await Self.open(url)
        }

        func reopen() async throws {
            try await memory.close()
            memory = try await Self.open(url)
        }

        static func open(_ url: URL) async throws -> MemoryOrchestrator {
            var config = OrchestratorConfig.default
            config.enableVectorSearch = false
            return try await MemoryOrchestrator(at: url, config: config, waxOptions: WaxOptions())
        }

        func frame(of id: UUID) async -> FrameMeta? {
            await memory.wax.frameMetasIncludingPending().last {
                SyncFormat.isEntry($0) && $0.status == .active && SyncFormat.id(of: $0) == id
            }
        }
    }

    private var random: SplitMix64
    private let edits: Edits
    private var model = Model()
    private var cloud = Cloud()
    private var tally = Tally()
    private var clock: Int64 = 1_700_000_000_000
    private var saveCount = 0
    /// The number in each unique text, which a search can look for unless it was cut. The z ends
    /// it, so cutting number11z cannot leave another memory's number1z.
    private var numbers: [UUID: Int] = [:]
    private let seed: UInt64

    init(seed: UInt64, edits: Edits) {
        self.seed = seed
        self.edits = edits
        random = SplitMix64(state: seed)
    }

    mutating func run() async throws -> Tally {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("wax-sync-\(seed)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let devices = try await makeDevices(in: folder)
        for _ in 0..<Int.random(in: 12...24, using: &random) {
            let device = devices[Int.random(in: 0..<devices.count, using: &random)]
            try await edit(on: device)
            if Bool.random(using: &random) {
                try await partialSync(devices[Int.random(in: 0..<devices.count, using: &random)])
            }
        }
        try await syncUntilQuiet(devices)
        let shared = try await sharedRecords(of: devices[0])
        for device in devices {
            guard try await sharedRecords(of: device) == shared else {
                throw Mismatch("devices 0 and \(device.index) hold different records")
            }
            try await check(device)
            try await device.reopen()
            try await check(device)
            try await device.memory.close()
        }
        tally.orders = 1
        tally.kept = model.current(on: 0).count
        return tally
    }

    private mutating func makeDevices(in folder: URL) async throws -> [Device] {
        let urls = (0..<3).map { folder.appendingPathComponent("device\($0).wax") }
        guard edits == .everything else {
            var devices: [Device] = []
            for (index, url) in urls.enumerated() { devices.append(try await Device(index: index, url: url)) }
            return devices
        }
        // One old store, with a correction and a deletion in it, is on two devices already:
        // the third is new. One of the two keeps running the old Wax for a while.
        let first = try await Device(index: 0, url: urls[0])
        first.isOld = true
        for _ in 0..<4 { try await save(on: first) }
        try await correct(on: first)
        try await forget(on: first)
        try await first.memory.close()
        try FileManager.default.copyItem(at: urls[0], to: urls[1])
        var devices: [Device] = []
        for (index, url) in urls.enumerated() { devices.append(try await Device(index: index, url: url)) }
        devices[1].isOld = true
        return devices
    }

    private mutating func edit(on device: Device) async throws {
        switch Int.random(in: 0..<100, using: &random) {
        case 0..<40: try await save(on: device)
        case 40..<65: try await forget(on: device)
        case 65..<75:
            try await device.reopen()
            tally.reopens += 1
        case 75..<81 where edits == .everything && !device.isOld:
            try await cutWords(on: device)
        case 75..<87:
            if edits == .everything { try await correct(on: device) } else { try await save(on: device) }
        default:
            if edits == .savesAndForgets {
                try await save(on: device)
            } else if device.isOld {
                device.isOld = false
                tally.upgrades += 1
            } else {
                try await writeFact(on: device)
            }
        }
    }

    /// Texts repeat, so equal memories saved on different devices, and a text saved again after
    /// it was forgotten, both come up.
    private mutating func nextText() -> String {
        saveCount += 1
        return Int.random(in: 0..<5, using: &random) == 0
            ? "The person likes repeated thing\(Int.random(in: 0..<3, using: &random))"
            : "Memory number\(saveCount)z of order \(seed)"
    }

    @discardableResult
    private mutating func save(on device: Device, metadata: [String: String] = [:]) async throws -> UUID {
        let text = nextText()
        let number = saveCount
        tally.saves += 1
        clock += 1
        if device.isOld {
            let result = try await device.memory.remember(text, metadata: metadata)
            let frame = await device.memory.wax.frameMetasIncludingPending()[Int(result.frameId)]
            let id = SyncFormat.id(of: frame)
            // Saving a stored text again returns the stored memory, which another device may have
            // cut or forgotten meanwhile. That still counts.
            if model.texts[id] == nil { model.texts[id] = text }
            numbers[id] = number
            return id
        }
        let id = nextID()
        var metadata = metadata
        if edits == .everything, Int.random(in: 0..<8, using: &random) == 0 {
            metadata[SyncFormat.deviceOnlyKey] = "true"
            model.deviceOnly[id] = device.index
        }
        try await device.memory.mergeSyncRecords([
            .entry(SyncEntry(id: id, savedAtMs: clock, text: text, metadata: metadata)),
        ])
        model.texts[id] = text
        numbers[id] = number
        return id
    }

    private mutating func forget(on device: Device) async throws {
        guard let entry = try await anyEntry(on: device) else { return }
        tally.forgets += 1
        if device.isOld {
            guard let frame = await device.frame(of: entry.id) else { return }
            try await device.memory.delete(frameId: frame.id)
        } else if edits == .everything, entry.kind != SyncFormat.factKind, Bool.random(using: &random) {
            // As apps do it: every version of the memory that this device has heard of goes.
            let id = MemoryID(uuid: entry.id)
            let versions = await device.memory.currentEntryIndex().versions(of: id).map(\.uuid)
            guard versions.contains(entry.id) else { throw Mismatch("a current memory is not among its versions") }
            try await device.memory.perform(.forget(id, user: nil))
            model.forgotten.formUnion(versions)
        } else {
            try await device.memory.mergeSyncRecords([.forget(entry.id)])
        }
        model.forgotten.insert(entry.id)
    }

    private mutating func correct(on device: Device) async throws {
        guard let old = try await anyEntry(on: device) else { return }
        tally.corrections += 1
        if device.isOld {
            guard let oldFrame = await device.frame(of: old.id) else { return }
            let new = try await save(on: device, metadata: ["corrects": "\(oldFrame.id)-\(saveCount)"])
            guard let newFrame = await device.frame(of: new) else { throw Mismatch("a saved correction has no frame") }
            try await device.memory.wax.supersede(supersededId: oldFrame.id, supersedingId: newFrame.id)
            try await device.memory.flush()
        } else if Bool.random(using: &random) {
            // As apps do it, with the new version linked to the old one.
            saveCount += 1
            let text = "Memory number\(saveCount)z of order \(seed)"
            let outcomes = try await device.memory.perform(
                .correct(MemoryID(uuid: old.id), text: text, user: nil, resolvesRelativeDates: false)
            )
            guard case .written(let id)? = outcomes.first else { throw Mismatch("a correction was not written") }
            // Another device's correction of this memory may be here while its close is not. Then
            // that newer version is the one corrected.
            let versions = await device.memory.currentEntryIndex().versions(of: MemoryID(uuid: old.id))
            guard let frame = await device.frame(of: id.uuid),
                  let corrected = frame.entry(EntryMetadata.replaces).flatMap(MemoryID.init),
                  versions.contains(corrected),
                  // Nothing else on this device replaces it already, or it was not the newest.
                  await device.memory.entryVersions(of: corrected).allSatisfy({
                      $0.id == frame.id || $0.entry(EntryMetadata.replaces) != corrected.description
                  }),
                  corrected.uuid == old.id || model.closed.contains(old.id)
            else { throw Mismatch("a correction does not replace the memory it corrects") }
            model.texts[id.uuid] = text
            model.sources[id.uuid] = model.sources[corrected.uuid]
            model.deviceOnly[id.uuid] = model.deviceOnly[corrected.uuid]
            numbers[id.uuid] = saveCount
            model.closed.insert(corrected.uuid)
            return
        } else {
            try await save(on: device)
            try await device.memory.mergeSyncRecords([
                .close(SyncClose(id: nextID(), target: old.id, closedAtMs: clock)),
            ])
        }
        model.closed.insert(old.id)
    }

    private mutating func writeFact(on device: Device) async throws {
        var sources: [UUID] = []
        for _ in 0..<Int.random(in: 1...2, using: &random) {
            if let source = try await anyEntry(on: device), !sources.contains(source.id) { sources.append(source.id) }
        }
        guard !sources.isEmpty else { return }
        tally.facts += 1
        clock += 1
        let text = "Fact \(tally.facts) of order \(seed)"
        let id: UUID
        if Bool.random(using: &random) {
            let outcomes = try await device.memory.perform(.learn(FactDraft(
                statement: text,
                sources: sources.map { .init(id: MemoryID(uuid: $0)) },
                writer: EntryMetadata.appWriter
            )))
            guard case .written(let written)? = outcomes.first else { throw Mismatch("a fact was not written") }
            id = written.uuid
        } else {
            id = nextID()
            try await device.memory.mergeSyncRecords([.entry(SyncEntry(
                id: id,
                savedAtMs: clock,
                kind: SyncFormat.factKind,
                text: text,
                metadata: [SyncEntry.sourcesKey: sources.map { "\($0.uuidString):0-5" }.joined(separator: "\n")]
            ))])
        }
        model.texts[id] = text
        model.sources[id] = sources
        // A fact read from a memory that stays on this device stays here too.
        if sources.contains(where: { model.deviceOnly[$0] != nil }) { model.deviceOnly[id] = device.index }
    }

    /// Forgetting part of a longer message: some of its bytes go, and a fact may go with them.
    private mutating func cutWords(on device: Device) async throws {
        guard let entry = try await anyEntry(on: device), !entry.text.isEmpty else { return }
        tally.cuts += 1
        let length = entry.text.utf8.count
        let start = Int.random(in: 0..<length, using: &random)
        let range = start..<min(length, start + Int.random(in: 1...12, using: &random))
        try await device.memory.mergeSyncRecords([.redact(SyncRedaction(target: entry.id, range: range))])
        // Every text here is ASCII, so a byte is a character.
        var characters = Array(model.texts[entry.id] ?? "")
        for index in range { characters[index] = " " }
        model.texts[entry.id] = String(characters)
    }

    private mutating func anyEntry(on device: Device) async throws -> SyncEntry? {
        try await device.memory.currentSyncEntries()
            .sorted { $0.id.uuidString < $1.id.uuidString }
            .randomElement(using: &random)
    }

    private mutating func nextID() -> UUID {
        var value = (random.next(), random.next())
        return withUnsafeBytes(of: &value) { UUID(bytes: Data($0))! }
    }

    /// Sends some of what the device has and receives some of what the cloud has, in random
    /// order, sometimes twice.
    private mutating func partialSync(_ device: Device) async throws {
        guard !device.isOld else { return }
        tally.syncs += 1
        let outgoing = try await device.memory.outgoingSyncRecords().sorted { $0.rawValue < $1.rawValue }
        try await send(outgoing.filter { _ in Bool.random(using: &random) }, from: device)

        var names = cloud.records.keys.sorted { $0.rawValue < $1.rawValue }
        names = names.filter { _ in Bool.random(using: &random) }
        if let again = device.received.keys.sorted(by: { $0.rawValue < $1.rawValue }).randomElement(using: &random) {
            names.append(again)
        }
        names.shuffle(using: &random)
        try await receive(names, on: device)
    }

    private mutating func syncUntilQuiet(_ devices: [Device]) async throws {
        for device in devices { device.isOld = false }
        for _ in 0..<10 {
            let before = cloud.records
            var changed = false
            for device in devices {
                let had = try await device.memory.outgoingSyncRecords()
                try await send(Array(had), from: device)
                // Only what is new to it, as a real server does: a record that a device dropped when
                // it came too early is not offered again.
                try await receive(
                    cloud.records.filter { device.received[$0.key] != $0.value }.map(\.key),
                    on: device
                )
                changed = try await device.memory.outgoingSyncRecords() != had || changed
            }
            if !changed, cloud.records == before { return }
        }
        throw Mismatch("devices still exchange records after 10 full rounds")
    }

    private mutating func send(_ names: [SyncRecordName], from device: Device) async throws {
        for record in try await device.memory.syncRecords(named: names) {
            let subject = switch record {
            case .entry(let entry): entry.id
            case .close(let close): close.target
            case .redact(let redaction): redaction.target
            case .forget(let id): id
            }
            guard model.deviceOnly[subject] == nil else { throw Mismatch("a record about a device-only entry was sent") }
            try cloud.save(record)
        }
    }

    private func receive(_ names: [SyncRecordName], on device: Device) async throws {
        try await device.memory.mergeSyncRecords(names.compactMap { cloud.records[$0] }.map(SyncRecord.init(encoded:)))
        for name in names { device.received[name] = cloud.records[name] }
    }

    /// Everything a device shares, byte for byte: closed entries, closes and forgets too.
    private func sharedRecords(of device: Device) async throws -> [SyncRecordName: Data] {
        let names = try await device.memory.outgoingSyncRecords()
        let records = try await device.memory.syncRecords(named: names)
        guard records.count == names.count else { throw Mismatch("device \(device.index) lost the text of a record") }
        return try Dictionary(uniqueKeysWithValues: records.map { ($0.name, try $0.encoded()) })
    }

    private func check(_ device: Device) async throws {
        let expected = model.current(on: device.index)
        let entries = try await device.memory.currentSyncEntries()
        let actual = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0.text) })
        if actual != expected {
            let lost = expected.keys.filter { actual[$0] == nil }
            let returned = actual.keys.filter { expected[$0] == nil }
            let details = (lost + returned).map { id in
                "\(id) \(model.texts[id] ?? "never saved") closed: \(model.closed.contains(id)) gone: \(model.isGone(id)) "
                    + "device: \(model.deviceOnly[id] ?? -1)"
            }
            let changed = expected.filter { actual[$0.key] != nil && actual[$0.key] != $0.value }
                .map { "\($0.key) expected '\($0.value)', got '\(actual[$0.key] ?? "")'" }
            throw Mismatch(
                "device \(device.index): lost \(lost), wrongly present \(returned); \(details); changed \(changed)"
            )
        }
        // The same through the frames that search reads.
        let visible = await device.memory.wax.frameMetasIncludingPending().filter {
            SyncFormat.isEntry($0) && $0.status == .active && $0.supersededBy == nil
        }
        guard Set(visible.map(SyncFormat.id(of:))) == Set(expected.keys) else {
            throw Mismatch("device \(device.index): searchable frames differ from the current entries")
        }
        for (key, text) in model.texts {
            guard let word = text.split(separator: " ").map(String.init).first(where: {
                $0 == "number\(numbers[key] ?? 0)z"
            }) else { continue }
            let found = try await device.memory.recall(query: word).items.contains { $0.text.contains(word + " ") }
            guard found == (expected[key] != nil) else {
                throw Mismatch("device \(device.index): searching \(word) found it: \(found), expected \(!found)")
            }
        }
    }

    private struct Mismatch: Error, CustomStringConvertible {
        var description: String
        init(_ description: String) { self.description = description }
    }
}

private struct SplitMix64: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
