import Foundation

/// Something Wax promises, and a way to see whether it is true on this computer.
///
/// Every check works in a folder of its own, which is deleted afterwards.
public struct Check: Identifiable, Sendable {
    public let id: String
    public let title: String
    public let about: String
    let run: @Sendable (Bench) async throws -> Void

    public struct Report: Sendable {
        public let passed: Bool
        /// What was seen, and what was wrong.
        public let lines: [Line]
        public let seconds: Double
    }
    public struct Line: Hashable, Sendable {
        public let ok: Bool
        public let text: String
    }

    /// `helper` is the `wax-check` program, which some checks start and kill.
    public func run(helper: URL, progress: @escaping @Sendable (String) -> Void) async -> Report {
        let folder = FileManager.default.temporaryDirectory.appending(path: "wax-check-\(UUID().uuidString)")
        let bench = Bench(folder: folder, helper: helper, progress: progress)
        let clock = ContinuousClock()
        let start = clock.now
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try await run(bench)
        } catch {
            await bench.expect(false, "Stopped by an error: \(error)")
        }
        let seconds = (clock.now - start).seconds
        try? FileManager.default.removeItem(at: folder)
        let lines = await bench.lines
        return Report(passed: lines.allSatisfy(\.ok), lines: lines, seconds: seconds)
    }
}

/// Where one check does its work and writes down what it sees.
actor Bench {
    nonisolated let folder: URL
    nonisolated let helper: URL
    nonisolated let progress: @Sendable (String) -> Void
    private(set) var lines: [Check.Line] = []

    init(folder: URL, helper: URL, progress: @escaping @Sendable (String) -> Void) {
        self.folder = folder
        self.helper = helper
        self.progress = progress
    }

    nonisolated var store: URL { folder.appending(path: "check.wax") }

    func note(_ text: String) {
        lines.append(.init(ok: true, text: text))
        progress(text)
    }
    func expect(_ ok: Bool, _ text: String) {
        lines.append(.init(ok: ok, text: text))
        progress(ok ? text : "✗ \(text)")
    }
}

extension Duration {
    var seconds: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
