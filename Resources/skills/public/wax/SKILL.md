---
name: wax
description: >
  On-device memory for Swift apps with Wax: remember what a person says, find it
  by meaning, survive relaunches, and give them a screen to edit and delete it.
  Use only when writing or changing Swift app code that imports Wax, or an iOS or
  macOS app that needs memory, recall or semantic search.
  Do not use at session start. Do not use for MCP remember/recall/stats — those
  follow the live MCP server instructions. Do not use for waxmcp install or
  doctor (that is wax-mcp).
---

# Wax (Swift Framework)

Wax keeps an app's memory in one file on the device. It makes no network calls and needs no
server or API key. Requires iOS 17 or macOS 14; the built-in embedding model, which finds text
by meaning, needs iOS 18 or macOS 15. Building needs Xcode 26.

## Add memory to an app

### 1. Add the package

Two products: `Wax`, and `WaxUI` for the ready-made memory screen.

In a `Package.swift`:

```swift
.package(url: "https://github.com/christopherkarani/Wax.git", from: "0.1.55")
// in the target's dependencies:
.product(name: "Wax", package: "Wax"),
.product(name: "WaxUI", package: "Wax"),
```

In an Xcode project, follow `references/xcode-project.md`. It lists every edit to
`project.pbxproj`; a missing one shows up as "No such module 'Wax'".

### 2. Open the store once

Keep one `Memory` for the whole app. A second one on the same file waits 30 seconds for the
file's lock and then throws, so never open one in a view's `init`, `body` or `.task`.

```swift
import Foundation
import Wax

enum AppMemory {
    /// Opened on first use. Await its `value` anywhere.
    static let shared = Task {
        let folder = URL.applicationSupportDirectory
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try await Memory(at: folder.appending(path: "memory.wax"))
    }
}
```

### 3. Remember and look up

```swift
let memory = try await AppMemory.shared.value

// Look up first, so the message doesn't find itself.
let found = try await memory.recall(message, limit: 5)
let memories = found.items.map(\.text)

try await memory.remember(message)
```

Pass `memories` to the model as context. Save what the person said, not the model's replies:
a reply that repeats an old memory would keep it alive after they delete it.

A memory survives the app being killed as soon as `remember` returns. There is no need to call
`flush()` or `close()` in an app; `flush()` adds safety against a power failure.

### 4. Let people see, fix and delete it

`MemoryScreen` lists facts and memories. Tapping one opens an editor with Save, and swiping
left shows Delete.

```swift
import SwiftUI
import Wax
import WaxUI

struct MemoriesSheet: View {
    @State private var memory: Memory?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if let memory {
                    MemoryScreen(memory)
                } else {
                    ProgressView()
                }
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .task { memory = try? await AppMemory.shared.value }
    }
}
```

To draw your own screen, use `memory.entries()`, `memory.facts()`, `memory.correct(_:to:)` and
`memory.forget(_:)`. Don't edit by deleting and saving again: `correct` also fixes the facts and
links that depend on the memory.

### 5. Check before you finish

- Both products are linked to the app target, and files that use them import them.
- There is one `Memory(at:)` in the project.
- Nothing keeps its own copy of memories. After an edit or a delete, ask Wax again.
- Errors from `recall` and `remember` are caught, so the app still answers without its memory.
- Never call `Memory`'s methods without `await`; it is an actor.

## Facts and users

```swift
import Wax

let memory = try await Memory(at: url)

// Keep what the person said.
let said = try await memory.remember("We finally moved. I live in Utrecht now.")

// Keep a fact, linked to their words. The same key replaces the old fact.
let home = try await memory.learn(
    "Lives in Utrecht",
    key: "home city",
    from: [.init(said, quote: "I live in Utrecht now")]
)

// Look something up. Each item has the memoryID that correct and forget take.
let found = try await memory.recall("Where do they live?", limit: 5)

// Read, fix and delete.
let facts = try await memory.facts()
let entries = try await memory.entries(limit: 50)
try await memory.correct(home, to: "Lives in Utrecht, near the station")
try await memory.forget(home)

// Another person in the same app.
let ana = memory.user("ana")
try await ana.remember("I'm allergic to nuts.")
```

Use `learn` when the app or its model works out something worth keeping, such as a home city or
a preference. Give facts that replace each other the same `key`, and leave it out for facts that
can be true together. The MCP server's entity and fact graph is separate and has no Swift API.

## Good to know

- Search is `.hybrid` by default: words and meaning together. While the built-in model loads
  after launch, and on iOS 17, it matches words only. `results.diagnostics` says which ran, and
  `memory.stats().embeddingStatus` says whether the model is ready. `.vectorOnly` throws when it
  isn't.
- To use your own model, set `$0.embedding = .custom(MyEmbedder())`. For words only, set
  `$0.enableVectorSearch = false`.
- The first load of the built-in model compiles it once; later launches are quick.
- With Apple's Foundation Models, `.waxMemory(memory)` and `memory.foundationModelsSession(...)`
  look up and save for you. See `references/public-api.md`.
- An app group store that a widget or extension also opens needs
  `$0.fileLocking = .whileInUse()`.
- For photos and videos, use the experimental `PhotoMemory` and `VideoMemory`. Videos need
  transcripts from the app.
- `MemoryOrchestrator`, `PhotoRAGOrchestrator`, `VideoRAGOrchestrator`, `WaxSession`, the `Wax`
  actor and `MiniLMEmbedder` are internal. Apps can't import them.

## More examples

```swift
import Foundation
import Wax

func demoTextOnly() async throws {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("wax-text")
        .appendingPathExtension("wax")

    // Explicit text-only mode: no embedder is loaded.
    let memory = try await Memory(at: url) { config in
        config.enableVectorSearch = false
    }
    try await memory.remember("User: prefers Swift over Java.")

    let results = try await memory.recall("preferences")
    _ = results.items

    try await memory.close()
}
```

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
        [Float](repeating: 0.0, count: dimensions)
    }
}

func demoCustomEmbedder() async throws {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("wax-vector")
        .appendingPathExtension("wax")

    let memory = try await Memory(at: url) { $0.embedding = .custom(MyEmbedder()) }
    try await memory.remember("Vector search enabled.")

    let results = try await memory.recall("vector", options: .init(mode: .vectorOnly))
    _ = results.totalTokens

    try await memory.flush()
    try await memory.close()
}
```

```swift
import Foundation
import Wax

func demoPhotoMemory(storeURL: URL, imageURL: URL) async throws {
    let embedder = try await BuiltInMultimodalEmbeddings.make(.e5)
    let photos = try await PhotoMemory(at: storeURL, embedder: embedder, ocr: VisionOCRProvider())
    try await photos.ingest(files: [PhotoFile(id: "receipt-1", url: imageURL)])
    let context = try await photos.recall(PhotoQuery(text: "coffee receipt"))
    _ = context.items
    try await photos.close()
}
```

## Glossary
- `Memory`: Public facade for remembering text and recalling it as `RAGContext`.
- `PhotoMemory` / `VideoMemory`: Experimental public facades for photo and video RAG (Darwin).
- `BuiltInMultimodalEmbeddings`: Factory for the on-device multimodal embedder used by the photo/video facades.
- `MemoryID`: Names a memory or fact, the same on every device.
- `RAGContext`: Retrieval output with items, total token count, and `diagnostics` (requested vs. effective mode).
- `EmbeddingProvider`: Supplies text embeddings for vector search.
- `BuiltInEmbeddingProvider`: `.e5`, or `.miniLM` / `.arctic` with their traits; on-device CoreML embedders (iOS 18/macOS 15+).

## References
- `references/xcode-project.md`: add the package to an `.xcodeproj` by hand
- `references/public-api.md`
- `references/constraints.md`

## Templates
- `templates/init-store-embedder.md`
- `templates/remember-recall-lifecycle.md`
- `templates/hybrid-search.md`
- `templates/maintenance.md`
- `templates/video-rag-transcripts.md`
