import Foundation
import Wax

enum AppMemory {
    /// The app's one open store, opened on first use.
    static let shared = Task {
        let folder = URL.applicationSupportDirectory
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try await Memory(at: folder.appending(path: "memory.wax"))
    }
}
