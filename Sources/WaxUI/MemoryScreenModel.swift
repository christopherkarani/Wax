import Foundation
import Wax
#if canImport(SwiftUI)
import Observation
#endif

/// What ``MemoryScreen`` shows, and the changes a person makes there.
// Only the screen observes it. On Linux it just runs its tests, and Swift 6.2.1 can't link
// Observation there.
#if canImport(SwiftUI)
@Observable
#endif
@MainActor
final class MemoryScreenModel {
    /// A row: a fact, or a memory in the words it was saved in.
    struct Item: Identifiable, Hashable, Sendable {
        let id: MemoryID
        let text: String
        let date: Date
        /// What a fact is about, such as "home city".
        let topic: String?

        init(_ fact: Memory.Fact) {
            id = fact.id
            text = fact.text
            date = fact.validFrom
            topic = fact.key
        }

        init(_ entry: Memory.Entry) {
            id = entry.id
            text = entry.text
            date = entry.savedAt
            topic = nil
        }
    }

    private(set) var facts: [Item] = []
    /// Newest first.
    private(set) var entries: [Item] = []
    private(set) var hasLoaded = false
    private(set) var hasMoreEntries = false
    /// The last failure, in words for the person. The screen clears it when they dismiss it.
    var errorMessage: String?

    private let memory: Memory
    private let pageSize: Int
    private var isLoadingMore = false

    init(memory: Memory, pageSize: Int = 50) {
        self.memory = memory
        self.pageSize = pageSize
    }

    var isEmpty: Bool { facts.isEmpty && entries.isEmpty }

    /// Loads the lists again, keeping as many entries as were shown.
    func reload() async {
        await reporting {
            let limit = max(pageSize, entries.count)
            // One more than is shown tells whether there are older ones.
            let loaded = try await memory.entries(limit: limit + 1)
            facts = try await memory.facts().reversed().map(Item.init)
            entries = loaded.prefix(limit).map(Item.init)
            hasMoreEntries = loaded.count > limit
            hasLoaded = true
        }
    }

    func loadMoreEntries() async {
        guard hasMoreEntries, !isLoadingMore, let last = entries.last else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        await reporting {
            let loaded = try await memory.entries(limit: pageSize + 1, before: last.id)
            // A reload may have finished meanwhile.
            guard entries.last?.id == last.id else { return }
            entries += loaded.prefix(pageSize).map(Item.init)
            hasMoreEntries = loaded.count > pageSize
        }
    }

    /// Returns whether the text was saved.
    func correct(_ item: Item, to text: String) async -> Bool {
        let saved = await reporting {
            try await memory.correct(item.id, to: text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        await reload()
        return saved
    }

    func forget(_ item: Item) async {
        // The row leaves at once, as the swipe that deletes it expects.
        facts.removeAll { $0.id == item.id }
        entries.removeAll { $0.id == item.id }
        await reporting { try await memory.forget(item.id) }
        // Forgetting a memory can take facts with it, and a fact can cut words from a memory.
        await reload()
    }

    func forgetEverything() async {
        await reporting { try await memory.forgetEverything() }
        await reload()
    }

    @discardableResult
    private func reporting(_ work: () async throws -> Void) async -> Bool {
        do {
            try await work()
            return true
        } catch is CancellationError {
            // The screen went away.
            return false
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }
}
