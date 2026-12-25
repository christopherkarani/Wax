import Foundation
import Observation
import Wax

@MainActor @Observable
final class MemoryModel {
    let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Sample"
    private(set) var facts: [Memory.Fact] = []
    private(set) var claims: [Memory.SharedFact] = []
    private(set) var sharing: Memory.SharingOverview?
    private(set) var found: [Found] = []
    private(set) var error: String?

    struct Found: Identifiable {
        let id: Int
        let text: String
        let isClaim: Bool
    }

    private var memory: Memory?

    func refresh() async {
        await run { _ in }
    }

    func learn(_ text: String) async {
        await run { try await $0.learn(text) }
    }

    func join(_ folder: URL) async {
        let name = appName
        await run { try await $0.startSharing(in: folder, as: name) }
    }

    func leave() async {
        await run { try await $0.stopSharing() }
    }

    func setShared(_ isShared: Bool, _ id: MemoryID) async {
        await run {
            if isShared {
                try await $0.share(id)
            } else {
                try await $0.stopSharing(id)
            }
        }
    }

    func forget(_ id: MemoryID) async {
        await run { try await $0.forget(id) }
    }

    func search(_ query: String) async {
        do {
            let items = try await opened().recall(query).items
            found = items.enumerated().map { Found(id: $0.offset, text: $0.element.text, isClaim: $0.element.sharedBy != nil) }
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Makes one change, then shows what is true now.
    private func run(_ change: @Sendable (Memory) async throws -> Void) async {
        do {
            let memory = try await opened()
            try await change(memory)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
        do {
            let memory = try await opened()
            sharing = try await memory.sharingOverview()
            facts = try await memory.facts()
            claims = try await memory.sharedFacts()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func opened() async throws -> Memory {
        if let memory { return memory }
        let directory = URL.applicationSupportDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let opened = try await Memory(at: directory.appending(path: "memory.wax"))
        // Another call may have opened it while this one waited.
        if let memory {
            try await opened.close()
            return memory
        }
        memory = opened
        return opened
    }
}
