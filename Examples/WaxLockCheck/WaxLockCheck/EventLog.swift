import Foundation

/// One JSON object per line, synced after each. Unprotected, so it stays writable while locked.
final class EventLog: @unchecked Sendable {
    static let shared = EventLog()

    private let lock = NSLock()
    private let handle: FileHandle?

    private init() {
        let url = URL.documentsDirectory.appending(path: "log.jsonl")
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(
                atPath: url.path,
                contents: nil,
                attributes: [.protectionKey: FileProtectionType.none]
            )
        }
        handle = try? FileHandle(forWritingTo: url)
        _ = try? handle?.seekToEnd()
    }

    func write(_ event: String, _ fields: [String: String] = [:]) {
        var line = fields
        line["event"] = event
        line["time"] = Date.now.ISO8601Format(.iso8601(timeZone: .gmt, includingFractionalSeconds: true))
        line["pid"] = "\(ProcessInfo.processInfo.processIdentifier)"
        guard var data = try? JSONSerialization.data(withJSONObject: line, options: .sortedKeys) else { return }
        data.append(0x0A)
        lock.withLock {
            try? handle?.write(contentsOf: data)
            try? handle?.synchronize()
        }
    }
}
