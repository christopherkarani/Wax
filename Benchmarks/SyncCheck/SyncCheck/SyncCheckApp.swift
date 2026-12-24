import CloudKit
import CryptoKit
import SwiftUI
import Wax

/// Checks sync on two real devices. Each launch runs the steps given as launch arguments, such
/// as `seed settle report`; `offline` first opens the store with sync off. `report` prints
/// what the device and iCloud hold, for `check.py`. Without arguments, the steps are buttons.
@main
struct SyncCheckApp: App {
    @State private var model = CheckModel()

    var body: some Scene {
        WindowGroup {
            ContentView(model: model)
                .task { await model.start(arguments: Array(CommandLine.arguments.dropFirst())) }
        }
    }
}

struct ContentView: View {
    let model: CheckModel

    var body: some View {
        List {
            Section("Status") { Text(model.status) }
            Section("Steps") {
                ForEach(CheckModel.Step.allCases, id: \.self) { step in
                    Button(step.rawValue) { Task { await model.run(step) } }
                }
            }
            Section("Memories (\(model.texts.count))") {
                ForEach(model.texts, id: \.self) { Text($0) }
            }
            Section("Log") { ForEach(model.log, id: \.self) { Text($0).font(.caption.monospaced()) } }
        }
        .disabled(model.isRunning)
    }
}

@MainActor @Observable
final class CheckModel {
    enum Step: String, CaseIterable {
        /// Saves 20 memories, a fact, and two memories that must stay here.
        case seed
        /// Corrects one memory and forgets another. Run it on both devices with `offline`.
        case edit
        /// Syncs until nothing has changed for a while.
        case settle
        /// Prints what this device and its iCloud zone hold.
        case report
    }

    struct Report: Codable {
        var device: String
        /// Tells whether both devices use one iCloud account, without naming it.
        var account: String
        var status: String
        var entries: [String]
        var facts: [String]
        /// IDs that must stay on this device, forgotten ones included.
        var keptIDs: [String]
        var cloudRecordNames: [String]
        /// Records that hold the words of a memory kept on a device. Must be empty.
        var cloudRecordsWithSecrets: [String]
        /// Records that hold the words of an ordinary memory: proof that the search above works.
        var cloudRecordsWithOrdinaryText: Int
        var log: [String]
    }

    nonisolated static let zone = "wax-sync-check"
    static let secret = "KEEPHERE"

    private(set) var status = "opening"
    private(set) var texts: [String] = []
    private(set) var log: [String] = []
    private(set) var isRunning = false
    private var memory: Memory?
    private let keptIDsURL = URL.documentsDirectory.appending(path: "kept-ids.json")

    #if os(macOS)
    private let device = "mac"
    #else
    private let device = "iphone"
    #endif

    func start(arguments: [String]) async {
        guard memory == nil else { return }
        let isOffline = arguments.contains("offline")
        do {
            let url = URL.documentsDirectory.appending(path: "sync-check.wax")
            let memory = try await Memory(at: url) { config in
                config.enableVectorSearch = false
                if !isOffline { config.sync = .iCloud(name: Self.zone) }
            }
            self.memory = memory
            Task {
                for await status in await memory.syncStatusUpdates() {
                    self.status = "\(status)"
                    note("status \(status)")
                }
            }
            await refresh()
        } catch {
            status = "failed to open"
            note("open failed: \(error)")
        }
        for step in arguments.compactMap(Step.init) { await run(step) }
        guard arguments.contains(where: { Step(rawValue: $0) != nil }) else { return }
        try? await memory?.close()
        note("DONE")
        exit(0)
    }

    func run(_ step: Step) async {
        guard let memory else { return }
        isRunning = true
        defer { isRunning = false }
        note("begin \(step.rawValue)")
        do {
            switch step {
            case .seed: try await seed(memory)
            case .edit: try await edit(memory)
            case .settle: try await settle(memory)
            case .report: try await report(memory)
            }
            note("end \(step.rawValue)")
        } catch {
            note("\(step.rawValue) failed: \(error)")
        }
        await refresh()
    }

    private func seed(_ memory: Memory) async throws {
        var first: MemoryID?
        for number in 1...20 {
            let id = try await memory.remember("\(device) memory \(number)")
            if number == 1 { first = id }
        }
        if let first { _ = try await memory.learn("\(device) fact from memory 1", from: [Memory.Source(first)]) }
        let kept = try await memory.remember("\(Self.secret) \(device) private note", keepOnDevice: true)
        let keptFact = try await memory.learn("\(Self.secret) \(device) fact from the private note", from: [Memory.Source(kept)])
        let forgotten = try await memory.remember("\(Self.secret) \(device) private and forgotten", keepOnDevice: true)
        try await memory.forget(forgotten)
        try JSONEncoder().encode([kept, keptFact, forgotten].map(\.description)).write(to: keptIDsURL)
    }

    private func edit(_ memory: Memory) async throws {
        let entries = try await memory.entries(limit: 500)
        // Both devices correct the same memory, and each forgets one that the other made.
        let other = device == "mac" ? "iphone" : "mac"
        if let shared = entries.first(where: { $0.text == "mac memory 2" }) {
            _ = try await memory.correct(shared.id, to: "mac memory 2 corrected on \(device)")
        }
        if let theirs = entries.first(where: { $0.text == "\(other) memory 3" }) {
            try await memory.forget(theirs.id)
        }
        _ = try await memory.remember("\(device) memory saved offline")
    }

    private func settle(_ memory: Memory) async throws {
        var unchanged = 0
        var last: [String] = []
        for _ in 0..<40 where unchanged < 5 {
            do { try await memory.syncNow() } catch { note("sync: \(error)") }
            try await Task.sleep(for: .seconds(3))
            let now = try await sharedTexts(memory)
            let isCurrent = await memory.syncStatus == .upToDate
            unchanged = now == last && isCurrent ? unchanged + 1 : 0
            last = now
        }
        if unchanged < 5 { note("did not settle within the limit") }
    }

    private func report(_ memory: Memory) async throws {
        let cloud = try await cloudRecords()
        let report = Report(
            device: device,
            account: try await accountDigest(),
            status: "\(await memory.syncStatus)",
            entries: try await memory.entries(limit: 500).map { "\($0.id) \($0.text)" }.sorted(),
            facts: try await memory.facts().map { "\($0.id) \($0.text)" }.sorted(),
            keptIDs: (try? JSONDecoder().decode([String].self, from: Data(contentsOf: keptIDsURL))) ?? [],
            cloudRecordNames: cloud.map(\.name).sorted(),
            cloudRecordsWithSecrets: cloud.filter { $0.bytes.range(of: Data(Self.secret.utf8)) != nil }.map(\.name),
            cloudRecordsWithOrdinaryText: cloud.count { $0.bytes.range(of: Data(" memory ".utf8)) != nil },
            log: log
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        print("BEGIN REPORT")
        print(String(decoding: try encoder.encode(report), as: UTF8.self))
        print("END REPORT")
    }

    private func accountDigest() async throws -> String {
        let user = try await CKContainer.default().userRecordID().recordName
        return SHA256.hash(data: Data(user.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    /// Reads the zone directly, past Wax, so the check does not trust the code it checks.
    private func cloudRecords() async throws -> [(name: String, bytes: Data)] {
        let database = CKContainer.default().privateCloudDatabase
        let zone = CKRecordZone.ID(zoneName: Self.zone)
        var found: [(name: String, bytes: Data)] = []
        var token: CKServerChangeToken?
        var isMore = true
        while isMore {
            let page = try await database.recordZoneChanges(inZoneWith: zone, since: token)
            for result in page.modificationResultsByID.values {
                let record = try result.get().record
                var bytes = record.encryptedValues["bytes"] as Data? ?? Data()
                if let url = (record["asset"] as? CKAsset)?.fileURL { bytes += try Data(contentsOf: url) }
                found.append((record.recordID.recordName, bytes))
            }
            token = page.changeToken
            isMore = page.moreComing
        }
        return found
    }

    private func sharedTexts(_ memory: Memory) async throws -> [String] {
        try await memory.entries(limit: 500).filter { !$0.isKeptOnDevice }.map { "\($0.id) \($0.text)" }.sorted()
    }

    private func refresh() async {
        texts = (try? await memory?.entries(limit: 500).map(\.text)) ?? []
    }

    private func note(_ line: String) {
        let line = "\(Date.now.ISO8601Format()) \(line)"
        log.append(line)
        print(line)
    }
}
