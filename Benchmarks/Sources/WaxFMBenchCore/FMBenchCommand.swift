import Foundation

/// Entry point shared by the Mac command and the iPhone app.
public enum FMBenchCommand {
    /// Runs one command, such as `["answer", "--data", ...]`. The README lists them.
    public static func run(arguments: [String]) async throws {
        #if canImport(FoundationModels) && compiler(>=6.4)
        guard #available(macOS 27.0, iOS 27.0, *) else {
            throw BenchError("needs macOS 27 or iOS 27")
        }
        try await FMBench(arguments: arguments).run()
        #else
        throw BenchError("needs Xcode 27")
        #endif
    }
}

struct BenchError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
