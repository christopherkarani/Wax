---
sidebar_position: 3
title: "Memory API"
sidebar_label: "Memory API"
---

`Memory` is the public facade for text memory in app targets. Everything below assumes `import Wax` and the package from [Get started](./getting-started).

## Create a store

```swift
import Foundation
import Wax

func openMemoryStores(storeURL: URL) async throws -> (Memory, Memory) {
    // Default: automatic e5 on iOS 18+ with the default E5Embeddings trait
    let memory = try await Memory(at: storeURL)

    // Or configure inline
    let memory2 = try await Memory(at: storeURL) { config in
        config.enableTextSearch = true
        config.enableVectorSearch = true
        config.ingestConcurrency = 2
        config.ingestBatchSize = 32
    }

    return (memory, memory2)
}
```

### Embeddings

```swift
import Foundation
import Wax

func openWithEmbeddingChoices(storeURL: URL, custom: MyEmbedder) async throws {
    // Fail if the built-in provider cannot load
    let withE5 = try await Memory(at: storeURL) { config in
        config.embedding = .builtIn(.e5)
    }
    try await withE5.close()

    // Bring your own model
    let withCustom = try await Memory(at: storeURL) { config in
        config.embedding = .custom(custom)
    }
    try await withCustom.close()

    // Full-text only: no embedder loads, and recall needs no `mode`
    let textOnly = try await Memory(at: storeURL) { config in
        config.enableVectorSearch = false
    }
    try await textOnly.close()
}
```

`EmbeddingSource.automatic` (the default) wires e5 on supported OS + trait builds. Otherwise the store stays usable with text search; check `recall` diagnostics or `stats()` if you need to know which lane ran.

## Remember

```swift
import Foundation
import Wax

func rememberExamples(memory: Memory) async throws {
    try await memory.remember("Had coffee with Alice. She mentioned the Q4 roadmap.")
    try await memory.remember(
        "Team standup notes",
        metadata: ["source": "standup", "day": "2026-08-15"]
    )
    try await memory.flush() // optional; close() flushes too
}
```

Behind the scenes Wax chunks text, embeds when a provider is present, indexes BM25, and appends frames through the WAL.

`remember` returns the memory's `MemoryID`, which `correct` and `forget` take. Remembering the same text and metadata again returns the ID it already has.

To import many texts, `remember(contentsOf:)` embeds and writes them in batches. It returns one ID per text, in order. It is not atomic: if it throws, earlier texts may already be saved. For a large corpus, `remember(importing:)` is faster and writes everything as one atomic commit.

```swift
import Foundation
import Wax

func importNotes(memory: Memory, notes: [String]) async throws -> [MemoryID] {
    let ids = try await memory.remember(contentsOf: notes, metadata: ["source": "import"])
    let tagged = try await memory.remember(contentsOf: [
        (text: "Sprint review notes", metadata: ["day": "2026-08-15"]),
        (text: "Retro action items", metadata: ["day": "2026-08-16"]),
    ])
    return ids + tagged
}
```

## Recall

```swift
import Foundation
import Wax

func recallExamples(memory: Memory) async throws {
    let results = try await memory.recall("What did Alice say about the roadmap?")

    for item in results.items {
        print("[\(item.kind)] \(item.text)")
    }
    print("tokens:", results.totalTokens)
}
```

### Retrieval modes

```swift
import Foundation
import Wax

func retrievalModeExamples(memory: Memory) async throws {
    let lexical = try await memory.recall(
        "sprint velocity",
        options: .init(mode: .textOnly)
    )
    print("lexical hits:", lexical.items.count)

    // Prefer textOnly/hybrid in copy-paste demos. vectorOnly throws when no embedder
    // can serve the query — wrap it if you need that mode:
    do {
        let semantic = try await memory.recall(
            "roadmap discussion",
            options: .init(mode: .vectorOnly)
        )
        print("semantic hits:", semantic.items.count)
    } catch {
        print("vectorOnly unavailable:", error)
    }

    let hybrid = try await memory.recall(
        "Alice roadmap",
        options: .init(limit: 12, mode: .hybrid(alpha: 0.7))
    )
    print("hybrid hits:", hybrid.items.count)
}
```

Default mode is hybrid. Hybrid degrades to text when the vector lane is unavailable.

### Diagnostics

```swift
import Foundation
import Wax

func diagnosticsExample(memory: Memory) async throws {
    let results = try await memory.recall("roadmap")
    if let d = results.diagnostics {
        print(d.requestedMode, d.effectiveMode, d.queryEmbeddingState)
    }

    let stats = await memory.stats()
    print(stats.vectorSearchEnabled, stats.queryEmbedderConfigured, stats.embeddingStatus)
}
```

### Context budget and time phrases

```swift
import Foundation
import Wax

func budgetExample(memory: Memory) async throws {
    // A large limit needs a larger token budget to return every hit.
    let wide = try await memory.recall("offsite") { options in
        options.limit = 20
        options.maxContextTokens = 8_000
        options.inferTimeRange = false // search all time even for "last week" queries
    }
    print("items:", wide.items.count, "inferred:", String(describing: wide.diagnostics?.inferredTimeRange))
}
```

`maxContextTokens` defaults to the store budget (1,500 tokens) and is clamped to `Memory.RecallOptions.maxContextTokensRange`. Past-looking phrases such as "last week" filter by save time unless `inferTimeRange` is `false`; future phrases such as "tomorrow" never filter.

## Correct and forget

```swift
import Foundation
import Wax

func correctAndForgetExample(memory: Memory) async throws {
    let id = try await memory.remember("The API listens on port 8080")

    // Recall finds only the new text from here on.
    try await memory.correct(id, to: "The API listens on port 9090")

    // Every result carries the ID that correct and forget take.
    let found = try await memory.recall("API port", limit: 1)
    if let id = found.items.first?.memoryID {
        try await memory.forget(id)
    }
}
```

`forget` removes the whole memory, however long, with its earlier versions.

## Lifecycle

```swift
import Foundation
import Wax

func lifecycleExample(storeURL: URL) async throws {
    let memory = try await Memory(at: storeURL) { config in
        config.enableVectorSearch = false
    }
    try await memory.remember("Durable note")
    try await memory.flush()
    try await memory.close()
}
```

Prefer a single store URL per app (or per user) under Documents or an App Group container if extensions need the same file.

## Custom embedder shape

```swift
import Foundation
import Wax

actor MyEmbedder: EmbeddingProvider {
    let dimensions = 384
    let normalize = true
    let identity: EmbeddingIdentity? = .init(
        provider: "Local",
        model: "v1",
        dimensions: 384,
        normalized: true
    )

    func embed(_ text: String) async throws -> [Float] {
        // Return a `dimensions`-length vector for `text`.
        Array(repeating: 0, count: dimensions)
    }
}
```

## Related

- [Get started on iOS](./getting-started)
- [Foundation Models](./foundation-models)
