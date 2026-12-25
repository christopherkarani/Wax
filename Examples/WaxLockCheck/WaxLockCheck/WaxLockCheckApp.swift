import SwiftUI
import UIKit
import Wax

/// Runs one check, chosen by launch arguments, and writes what happened to `Documents/log.jsonl`:
/// - `--locked`: saves and searches every 5 seconds while the phone is locked.
/// - `--suspend automatic|whileOpen [--busy]`: uses an app group store, then lets iOS suspend it.
@main
struct WaxLockCheckApp: App {
    @Environment(\.scenePhase) private var phase

    init() {
        let arguments = ProcessInfo.processInfo.arguments
        EventLog.shared.write("launch", ["arguments": arguments.dropFirst().joined(separator: " ")])
        Task { await Checks.run(arguments) }
    }

    var body: some Scene {
        WindowGroup {
            Text("Wax lock check\n\(ProcessInfo.processInfo.arguments.dropFirst().joined(separator: " "))")
                .multilineTextAlignment(.center)
        }
        .onChange(of: phase) { _, phase in
            EventLog.shared.write("phase", ["phase": "\(phase)"])
        }
    }
}

enum Checks {
    static func run(_ arguments: [String]) async {
        do {
            if arguments.contains("--locked") {
                try await locked()
            } else if let index = arguments.firstIndex(of: "--suspend"), index + 1 < arguments.count {
                let locking: Memory.FileLocking = arguments[index + 1] == "whileOpen" ? .whileOpen : .automatic
                try await suspended(locking: locking, busy: arguments.contains("--busy"))
            }
        } catch {
            EventLog.shared.write("fatal", ["error": "\(error)"])
        }
    }

    // MARK: Locked phone

    private struct Subject {
        let name: String
        let memory: Memory
    }

    private static func locked() async throws {
        // Without audio the app would be suspended soon after the screen locks.
        let audio = try SilentAudio()
        defer { audio.stop() }

        let own = try newFolder(in: .documentsDirectory)
        let group = try newFolder(in: groupContainer())
        let subjects = [
            Subject(name: "own-default", memory: try await Memory(at: own.appending(path: "default.wax"))),
            Subject(name: "group-default", memory: try await Memory(at: group.appending(path: "default.wax"))),
            // The control: it must fail once the phone is really locked.
            Subject(name: "own-complete", memory: try await Memory(at: own.appending(path: "sealed.wax")) {
                $0.fileProtection = .complete
            }),
        ]
        let reopened = own.appending(path: "reopened.wax")
        EventLog.shared.write("ready")

        for round in 0..<240 {
            for subject in subjects {
                await saveAndRecall(subject.name, round: round) { subject.memory }
            }
            // Opens the store from scratch, as an app woken in the background would.
            await saveAndRecall("own-reopened", round: round, closes: true) { try await Memory(at: reopened) }
            try await Task.sleep(for: .seconds(5))
        }
        EventLog.shared.write("done")
    }

    private static func saveAndRecall(
        _ store: String,
        round: Int,
        closes: Bool = false,
        open: () async throws -> Memory
    ) async {
        let unlockedBefore = await UIApplication.shared.isProtectedDataAvailable
        let start = ContinuousClock.now
        var fields: [String: String] = ["store": store, "round": "\(round)"]
        do {
            let memory = try await open()
            let code = UUID().uuidString.prefix(8)
            try await memory.save("The locker code for round \(round) is \(code).")
            try await memory.flush()
            let results = try await memory.search("locker code for round \(round)")
            fields["recalled"] = "\(results.items.contains { $0.text.contains(code) })"
            fields["mode"] = results.diagnostics.map { "\($0.effectiveMode)" } ?? "unknown"
            if closes { try await memory.close() }
        } catch {
            fields["error"] = "\(error)"
        }
        let unlockedAfter = await UIApplication.shared.isProtectedDataAvailable
        fields["ms"] = "\((ContinuousClock.now - start) / .milliseconds(1))"
        // "changed" rounds straddle the lock or unlock, so they prove nothing.
        fields["protectedData"] = unlockedBefore == unlockedAfter
            ? (unlockedAfter ? "available" : "sealed")
            : "changed"
        EventLog.shared.write("round", fields)
    }

    // MARK: Suspension

    private static func suspended(locking: Memory.FileLocking, busy: Bool) async throws {
        let store = try newFolder(in: groupContainer()).appending(path: "suspend.wax")
        let memory = try await Memory(at: store) { $0.fileLocking = locking }
        try await memory.save("The spare key is under the blue pot.")
        try await memory.flush()
        EventLog.shared.write("ready")

        var saved = 0
        while true {
            if busy {
                // Never idle for long, so iOS suspends the app in the middle of its work.
                do {
                    try await memory.save("Busy note \(saved) about topic \(saved % 17).")
                    saved += 1
                } catch {
                    EventLog.shared.write("save-failed", ["error": "\(error)"])
                }
                if saved % 20 == 0 { EventLog.shared.write("alive", ["saved": "\(saved)"]) }
                try await Task.sleep(for: .milliseconds(100))
            } else {
                EventLog.shared.write("alive")
                try await Task.sleep(for: .seconds(1))
            }
        }
    }

    // MARK: Files

    private static func groupContainer() throws -> URL {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "WaxAppGroup") as? String,
              let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
        else { throw CocoaError(.fileNoSuchFile) }
        return url
    }

    private static func newFolder(in parent: URL) throws -> URL {
        let folder = parent.appending(path: "run-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
}
