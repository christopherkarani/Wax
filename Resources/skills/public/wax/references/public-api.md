# Wax Public API Reference

This reference lists the **actually public** API surface of the Wax Swift package (`import Wax`). Types marked *package-only* are internal implementation details — they use Swift `package` access and cannot be named or constructed by downstream apps. Do not generate client code against package-only types.

## Memory (public facade)

Source: `Sources/Wax/Memory.swift`

- `public actor Memory`
- `public init(at url: URL, config: Memory.Config = .default) async throws`
  - Embedder selection lives on `config.embedding` (`Memory.EmbeddingSource`, default `.automatic`). With `.automatic` and `config.enableVectorSearch == true` (default), the store opens while a built-in provider loads (iOS 18/macOS 15+), then live-attaches: e5 for a new store (default `E5Embeddings` trait), and for an existing store the built-in that wrote its vectors. A MiniLM store keeps MiniLM only with the `MiniLMEmbeddings` trait; without it the store moves to e5, using text search until every memory is re-embedded. Hybrid search is text until attach; `vectorOnly` throws. If no provider activates, status is `unavailable` and any existing vector index remains. Check `stats().embeddingStatus` or `RAGContext.diagnostics`.
  - Opening waits for another process's lock on the store file for at most 30 seconds, then throws `WaxError.lockUnavailable`. Earlier releases waited indefinitely. Share one process (for example the MCP HTTP server) per store instead of opening it from several, or let app and extension take turns with `config.fileLocking`.
  - `Memory` owns the store it opens: if the text index is missing frames (after a crash, or frames written without one), opening indexes them and `close()` commits that. A store opened only to read can therefore still be written once on close.
- `public init(at url: URL, configure: (inout Memory.Config) -> Void) async throws` — convenience closure form of the above.
- `remember`, `recall`, `correct`, `forget` and the rest are under [Memories, facts and users](#memories-facts-and-users).
- `public func flush() async throws` — commits pending writes (WAL, FTS, vector index) and syncs them to disk. A memory survives the app being killed without it, but not a power failure.
- `public func backfillUnembedded() async throws -> UInt64` — embeds live searchable frames that have no vectors using the attached provider. The store does this by itself in the background once the provider is ready, for example for text saved while it was loading; call this to wait for it. Idempotent. Throws `WaxError.missingEmbedder` when no provider is attached; never invents vectors. Call `flush()` to commit.
- `public func close() async throws` — flushes, then closes.
- `public func stats() async -> Memory.Stats`

### Memories, facts and users

Source: `Sources/Wax/Memory+Entries.swift`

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

- `@discardableResult public func remember(_ text: String, metadata: [String: String] = [:], keepOnDevice: Bool = false) async throws -> MemoryID` — saves text and returns an ID that is the same on every device. Remembering the same text and metadata again returns the existing ID. Empty text throws `emptyText`. `keepOnDevice` marks the memory, and every fact learned from it, as never to be synced.
- `@discardableResult public func remember(contentsOf texts: some Sequence<String>, metadata: [String: String] = [:], keepOnDevice: Bool = false) async throws -> [MemoryID]` — many texts with shared metadata, embedded and written in batches. Returns one ID per text, in order: what `remember(_:metadata:keepOnDevice:)` would return for each in turn. **Not atomic**: if it throws, earlier texts may already be saved.
- `@discardableResult public func remember(contentsOf documents: some Sequence<(text: String, metadata: [String: String])>, keepOnDevice: Bool = false) async throws -> [MemoryID]` — the same with per-document metadata.
- `@discardableResult public func remember(importing documents: some Sequence<(text: String, metadata: [String: String])>, keepOnDevice: Bool = false) async throws -> [MemoryID]` — the fast way to load a large corpus, as **one atomic commit**: nothing is visible or durable until it returns, and a throw leaves the store as it was. Other writes wait for it. It holds every new record and vector in memory until the commit, so split a very large corpus into several calls.
- `public func recall(_ query: String, limit: Int) async throws -> Memory.Results` — at most `limit` memories, best match first.
- `public func recall(_ query: String, options: Memory.RecallOptions = .default) async throws -> Memory.Results`
- `public func recall(_ query: String, configure: (inout Memory.RecallOptions) -> Void) async throws -> Memory.Results`
- `@discardableResult public func learn(_ fact: String, key: String? = nil, from sources: [Memory.Source] = [], since: Date? = nil) async throws -> MemoryID` — keeps a fact. One fact per key is current: a newer one closes the old one, and one older than the current fact is kept as outdated. Leave `key` out for facts that can be true together. `since` defaults to when the newest source was saved, or now. Throws `quoteNotFound` when a quote is not in its source.
- `public func facts(key: String? = nil, includeOutdated: Bool = false) async throws -> [Memory.Fact]` — facts that are true now, oldest first. `includeOutdated` adds past facts and corrected versions.
- `public func entries(limit: Int = 50, before: MemoryID? = nil) async throws -> [Memory.Entry]` — what was remembered, newest first, without facts. Pass the last ID of a page as `before` for the next one.
- `@discardableResult public func correct(_ id: MemoryID, to text: String) async throws -> MemoryID` — replaces the text of a memory or fact and returns the new version's ID. Older IDs of the entry keep working. The old version leaves search and lists; a corrected fact stays in `facts(includeOutdated: true)`.
- `public func forget(_ id: MemoryID) async throws` — forgets a memory or fact with all its versions. Forgetting a memory also forgets facts that came from nothing else. Forgetting a fact also removes its quoted words from the memory they came from, or the whole memory when it was learned without a quote. Its bytes stay in the store file until the file is next compacted. Forgetting twice does nothing; an unknown ID throws `notFound`.
- `public func memoryID(forFrameID frameID: UInt64) async throws -> MemoryID?` — for apps that stored frame IDs from `save`: the ID of the memory that frame is, or is a part of. `nil` when this user has none.
- `public func forgetEverything() async throws` — forgets everything of this user and nobody else.
- `public nonisolated func user(_ id: String) -> Memory` — one person's memory in an app that several people use. It finds and changes only that person's entries, through every call including `remember` and `recall`. A `Memory` without a user sees only entries saved without one. Both share one open store, so closing either closes it for both. An empty ID makes every call throw `emptyUserID`.

### MemoryScreen

Source: `Sources/WaxUI/MemoryScreen.swift`. Product `WaxUI`, `import WaxUI`.

- `public struct MemoryScreen: View { public init(_ memory: Memory) }` — lists the current facts and the memories, newest first. Tapping a row edits it, swiping it left shows Delete, and a button at the end deletes everything after asking. Put it in a `NavigationStack`, pushed or in a sheet. Pass `memory.user("ana")` to show one person's memories. Its texts are looked up in the app's string catalog.

Each of `learn`, `correct`, `forget` and `forgetEverything` is one commit: if the app stops partway, the store is as it was before the call.

- `public struct MemoryID: Hashable, Comparable, Codable, Sendable, LosslessStringConvertible` — wraps a `uuid: UUID`. New ones are UUID version 7. Entries saved by earlier Wax versions, or with the deprecated `save`, get an ID calculated from their time, content and metadata, so nothing in an old store is rewritten. Frame IDs stay valid for existing code but mean something only inside one file.
- `Memory.Entry`: `id`, `text`, `savedAt`, `metadata`, `isKeptOnDevice`.
- `Memory.Fact`: `id`, `text`, `key`, `validFrom`, `validTo`, `learnedAt`, `sources`, `isCurrent`, `isCorrectedByPerson`, `isKeptOnDevice`.
- `Memory.Source`: `init(_ id: MemoryID, quote: String? = nil)`, `id`, `quote`.
- `Memory.EntryError`: `notFound(MemoryID)`, `emptyText`, `quoteNotFound(String, in: MemoryID)`, `emptyUserID`. Nothing was changed when one is thrown.

### Memory.Config

`public struct Config: Sendable` with `enableTextSearch` (true), `enableVectorSearch` (true), `enableStructuredMemory` (false), `enableAccessStatsScoring` (true), `enableAsyncEnrichment` (false), `ingestConcurrency` (1), `ingestBatchSize` (32), `requireOnDeviceProviders` (true), `embedding` (`.automatic`), `reranking` (`.automatic`), `resolvesRelativeDates` (true), `fileProtection` (`.completeUntilFirstUserAuthentication`), `fileLocking` (`.automatic`), `sync` (`.off`); `public static let .default`. `enableAccessStatsScoring` applies a bounded rank offset from stored access stats. Search and recall are non-mutating; stats accrue from explicit get/promote (`memory_get` / `memory_promote`). Access stats persist as a system frame, not a user-visible content frame.

### Locked and suspended iPhones

`config.fileProtection: StoreFileProtection` is the iOS Data Protection class of the store file and of its temporary text-index copy. It is applied on every open, so an existing store is converted the next time it opens. macOS and Linux ignore it.

- `.completeUntilFirstUserAuthentication` (default) works while the device is locked, once it has been unlocked after a restart. This is the class iOS gives app files by default.
- `.complete` seals memories whenever the device is locked: about 10 seconds after locking, saves and searches throw until it is unlocked. Releases before this option always used it for the store file.

`config.fileLocking: Memory.FileLocking` is how long the store holds its exclusive file lock:

- `.automatic` (default) uses `.whileInUse()` for a store in an iOS app group container, otherwise `.whileOpen`.
- `.whileOpen` holds it until `close()`.
- `.whileInUse(idle: Duration = .seconds(1))` commits and releases it `idle` after the last call, and reopens on the next one, so an app, its widgets and its App Intents can take turns on one store. iOS terminates an app suspended while it holds a lock on an app group file (`0xdead10cc`); this mode asks iOS for time to release it first. If a reopen fails, `stats()` reports 0 frames and `embeddingStatus` `.unavailable` with the reason. A single call that outlasts the background time iOS grants (such as a large `remember(importing:)`) can still be suspended while it holds the lock.

`FrameStore`, `PhotoMemory` and `VideoMemory` do not take these options: they use `.complete` and hold the lock until `close()`.

### Syncing a person's devices

`config.sync: Memory.SyncDestination` keeps a store the same on every device of one person. Off by default.

- `.off` keeps the store on this device.
- `.iCloud(container: String? = nil, name: String = "wax-memory")` syncs through the person's own iCloud account (iOS 17, macOS 14). `container` is one of the app's CloudKit containers, `nil` its default one. Stores with the same `name` share their memories.

The app target needs the iCloud capability with CloudKit, Push Notifications, and on iOS the "Remote notifications" background mode. Without the CloudKit entitlement iOS stops the app when the store opens. Turn sync on in the app and not in its widgets or extensions.

Devices can edit offline and sync in any order. They end up with the same memories, facts, corrections and forgets, and nothing that was forgotten on one device comes back from another. When two devices correct the same memory while apart, both corrections stay. Forgetting deletes the text from iCloud and leaves only its ID, so other devices forget it too. Contents are stored in CloudKit's encrypted fields.

Memories saved with `keepOnDevice: true`, and facts learned from them, are never sent.

- `syncStatus: Memory.SyncStatus { get async }` and `syncStatusUpdates() async -> AsyncStream<Memory.SyncStatus>` say what sync is doing: `off`, `starting`, `syncing`, `upToDate`, `waiting(reason: String)`, `signedOut`, `iCloudFull`, `accountChanged`, `removedFromICloud`. Memories work the same whatever it says.
- `syncNow() async throws` fetches and sends at once, for a refresh the person asks for. Sync runs by itself otherwise.
- `syncWithCurrentAccount() async throws` continues after `accountChanged` or `removedFromICloud`. Until it is called, one person's memories never move to another account. It sends the whole store to the account signed in now, so ask first.

### Sharing with other apps

Apps from different developers can share chosen memories through a folder the person picks, for example in iCloud Drive. Off until the app calls `startSharing(in:as:)`.

```swift
// folder: from .fileImporter(allowedContentTypes: [.folder])
try await memory.startSharing(in: folder, as: "Travel")
let seat = try await memory.learn("Prefers an aisle seat")
try await memory.share(seat)
for fact in try await memory.sharedFacts() {
    print("\(fact.appName): \(fact.text)")
}
```

- `startSharing(in folder: URL, as appName: String) async throws` joins a folder. It shares nothing yet, and stays on after a relaunch. `stopSharing() async throws` takes everything this app shared out again.
- `share(_ id: MemoryID) async throws` shares one memory or fact of up to 500 characters, and its later corrections. `stopSharing(_ id: MemoryID) async throws` takes it back. Let the person choose; the message a fact came from is not shared with it. Memories saved with `keepOnDevice: true`, texts with a password or key, other users' memories, and repeats of another app's claim are refused with a `Memory.SharingError`.
- `sharedFacts() async throws -> [Memory.SharedFact]` lists what the other apps share: `id`, `text`, `key`, `appName`, `appID`, `validFrom`.
- `sharingOverview() async throws -> Memory.SharingOverview?` is for a settings screen: `folder`, `appName`, `sharedIDs`, `problem`, and `apps: [Memory.SharingApp]` with a `state` each (`current`, `incomplete`, `untrusted`, `unreadable`, `ignored`). `nil` when sharing is off.
- `setIgnored(_ isIgnored: Bool, app id: SharingApp.ID) async throws` leaves an app out.

What another app shared is that app's claim, not the person's words. `recall` adds up to three matching claims after this app's own memories. Each has `sharedBy` set to the app's name and a text that starts with `Claim from another app (“Travel”), not said by the user here: `. Claims never appear in `facts()` or `entries()`, and none is added on a subject (`key`) this app has a current fact about. An app chooses its own name, so show it as a name and not as proof of who wrote it.

Save replies, notes and summaries that a model wrote with `rememberModelText(_ text: String, metadata: [String: String] = [:]) async throws -> MemoryID`, not with `remember`. A model that reads a claim can repeat it in words of its own, which nothing can detect. So while other apps share facts here, and for 30 days after, the saved text starts with `Assistant's note, may repeat another app, not the user's own words: `, or with the claim's own label when it repeats one word for word. `learn(_:from:)` refuses such a note as a source. Wax's Foundation Models sessions and tools save this way by themselves. Where no app shares anything, the text is saved as it is.

`forget(_:)` with the ID of a shared memory or a `SharedFact` forgets it in every app: readers leave it out at once, and the app it came from deletes it from its store with its next call.

Each app writes one file of its own, a signed [Portable Memory](https://github.com/MacPaw/portable-memory) bundle, and never edits another's. A damaged file, an older copy, or one signed with another key than before is not used. The folder is not encrypted: anyone who can read it can read what is shared.

On a Mac, coding agents join with `wax-cli shared-folder on <folder>`. `wax-cli shared-folder share durable:42` shares one memory; `status`, `unshare`, `ignore`, `forget` and `off` do the rest. Recall then returns what the apps share in a separate `shared_claims` list, and what agents save from then on starts with the same note.

### Memory.EmbeddingSource

`public enum EmbeddingSource: Sendable` — selects the embedder for a store:

- `.automatic` — open immediately while a built-in provider loads (e5 for a new store, the store's own built-in for an existing one); live-attach when compile finishes. Status `unavailable` if it cannot activate (index remains; hybrid is text).
- `.builtIn(BuiltInEmbeddingProvider, BuiltInEmbeddingProviderOptions = .default)` — force a built-in provider; store creation throws `BuiltInEmbeddingProviderError.unavailable` when the provider is missing on this OS/build, or `BuiltInEmbeddingProviderError.timedOut` when compile exceeds `timeoutSeconds`.
- `.custom(any EmbeddingProvider)` — bring your own embedder.

### Memory.RerankingSource

`public enum RerankingSource: Sendable` — selects the reranker, if any, that reorders each search's top candidates before context assembly (`config.reranking`):

- `.automatic` (default) — hybrid searches rerank their top 20 candidates with the built-in `BuiltInReranker.msMarcoMiniLM` (`RerankingOptions.default`); text-only searches (exact lookups such as IDs or quoted strings, which a cross-encoder can demote) and vector-only searches are not reranked. The model loads on the first reranked search. Without the `MiniLMReranker` trait (on by default), before iOS 18/macOS 15, or when the reranker throws, results keep their retrieval order.
- `.disabled` — results keep their retrieval order.
- `.builtIn(BuiltInReranker, RerankingOptions = .default)` — a built-in reranker on the CPU; store creation throws `BuiltInRerankerError.unavailable` when its trait is not enabled or the OS is older than iOS 18/macOS 15.
- `.custom(any RerankingProvider, RerankingOptions = .default)` — your own reranker, or one from `BuiltInRerankers.make(_:computeUnit:timeoutSeconds:)` to run a built-in one on another compute unit.

The reranker scores the full frame text of the first `candidateCount` candidates (a chunk frame's chunk, otherwise the saved text). The search fetches at least `candidateCount` candidates even when `limit` is smaller, so reranking can promote a candidate into the results; candidates below the window keep their order after it. Item scores stay the retrieval scores (the order changes) and each reranked item gains a `rerank:` explanation. With `.builtIn` or `.custom`, every search mode is reranked, and a reranker error, a score count that differs from the document count, or a non-finite score makes `recall` throw.

### Memory.RecallOptions / RetrievalMode / TimeRange

- `public struct RecallOptions` with `limit` (10), `includeSurrogates` (false), `timeRange: TimeRange?` (nil), `mode: Memory.RetrievalMode` (unset), `maxContextTokens: Int?` (nil), `inferTimeRange: Bool` (true). The initializer takes `mode: Memory.RetrievalMode? = nil`.
  - `mode` — unset searches hybrid at the store's default text weight: 0.4 when the store's embedder is e5-small-v2, 0.5 otherwise. Reading an unset `mode` returns `.hybrid()`. A mode passed to the initializer or assigned to `mode` (`.hybrid()` included) is used as given. `RAGContext.Diagnostics` reports the weight that ran.
  - `maxContextTokens` — token budget for the returned `RAGContext`. `nil` uses the store default (1,500). Values are clamped to `Memory.RecallOptions.maxContextTokensRange` (`64...32_768`). Raise it when a large `limit` returns fewer items than requested.
  - `inferTimeRange` — when `true` and `timeRange` is `nil`, a past-looking phrase in the query ("yesterday", "last week", "last month") filters results to memories saved in that window. Future-looking phrases ("tomorrow", "next week") never filter, because they describe event time, not save time; a past phrase elsewhere in the same query still can. The applied window is reported in `RAGContext.Diagnostics.inferredTimeRange`. Set `false` to search all time.
- `public enum SearchMode: Sendable, Equatable, CustomStringConvertible { case textOnly, vectorOnly, hybrid(alpha: Float = 0.5) }` — module-scope canonical lane type. `Memory.RetrievalMode` is a public typealias of `SearchMode`; both names are valid in app code. `diagnosticsSummary` / `CustomStringConvertible` yield the stable `"text"` / `"vector"` / `"hybrid(alpha=0.500)"` form used by docs, MCP, and broker.
  - `.hybrid` degrades to the text lane when no embedder is available; `.vectorOnly` throws when vector search is unavailable. Check `RAGContext.diagnostics` for what actually ran.
- `public struct TimeRange { afterMs: Int64?, beforeMs: Int64? }` — milliseconds since 1970, `afterMs` inclusive, `beforeMs` exclusive.

### Memory.Results (RAGContext)

Source: `Sources/Wax/RAG/RAGContext.swift`

- `public typealias Memory.Results = RAGContext`
- `public struct RAGContext: Sendable, Equatable`
  - `public var query: String`, `public var items: [Item]`, `public var totalTokens: Int`
  - `public var diagnostics: RAGContext.Diagnostics?` — requested vs. effective retrieval mode plus query-embedding state. `nil` only for contexts built outside the retrieval pipeline.
- `RAGContext.Diagnostics`: closed retrieval record. Read computed `requestedMode: SearchMode`, `effectiveMode: SearchMode`, `queryEmbeddingState: QueryEmbeddingState`. There is no public memberwise init that accepts an arbitrary requested×effective×state triple — hybrid/vector **effective** retrieval always implies `queryEmbeddingState == .available`. `Memory.recall` produces this value. Use `SearchMode.diagnosticsSummary` (or `String(describing:)`) for the historical wire/docs strings (`"text"`, `"vector"`, `"hybrid(alpha=…)"`). MCP JSON keys stay those strings via `diagnosticsSummary` / `QueryEmbeddingState.rawValue`.
- `RAGContext.Diagnostics.inferredTimeRange: Memory.TimeRange?` — the save-time window Wax inferred from the query and applied (see `RecallOptions.inferTimeRange`). `nil` when nothing was inferred, inference is off, or the caller passed `timeRange`.
- `RAGContext.QueryEmbeddingState`: `.notRequested`, `.available`, `.timeout`, `.circuitOpen`, `.noEmbedder`, `.vectorDisabled`, `.failed`, `.vectorsRebuilding` (stored vectors come from a superseded model revision and are being re-embedded; the text lane was used, and vector-only search throws `WaxError.vectorsRebuilding` until it finishes).
- `RAGContext.Item`: `kind` (`.snippet`/`.expanded`/`.surrogate`), `frameId`, `score`, `sources` (`.text`/`.vector`/`.timeline`/`.structured`/`.unknown`), `text`, `metadata`, `explanations`, `memoryID: MemoryID?` (pass it to `correct` or `forget`; `Memory.recall` always sets it), `sharedBy: String?` (the app whose claim this is, see Sharing with other apps).
  - `score` is the rank key used to order hits. It is not a probability. Hybrid fusion may scale fused ranks to `0...1`; intent or semantic rerank may then write an unbounded composite onto the same field.

### Memory.Stats

`public struct Stats: Sendable, Equatable` with `frameCount`, `pendingFrames`, `vectorSearchEnabled`, `queryEmbedderConfigured`, `queryEmbeddingCircuitOpen`, `embedderIdentity: EmbeddingIdentity?`, `embeddingStatus: EmbeddingStatus`, `framesWithoutVectors` (`0` when vector coverage cannot be read; `embeddingStatus` is then `.degraded` with a "vector coverage unknown" reason), `walReplayTruncationCount` (1 when open dropped a torn tail of uncommitted writes after a crash).

`queryEmbedderConfigured` is derived: `true` only for `active` and `degraded`.

### EmbeddingStatus

`public enum EmbeddingStatus: Sendable, Equatable`

- `.disabled` — vector search was explicitly turned off
- `.loading` — a provider is compiling; text operations remain available
- `.active(EmbeddingIdentity?)` — provider ready
- `.degraded(EmbeddingIdentity?, reason: String)` — provider ready, but some existing frames have no vectors yet (the store adds them in the background), or (reason `"vectors from superseded MiniLM revision"`) the stored vectors come from the pre-mean-pooling MiniLM, or (reason `"vectors from MiniLM, which this build does not include"`) from MiniLM in a build without its trait. In both cases the store re-embeds every frame that has a vector, starting when it opens, while search uses the text lane. Progress is committed as it goes, so a store closed mid-way resumes where it stopped. When it finishes, the store is rebound to `MiniLMAll-mean` or `E5SmallV2-prefixed`; older Wax builds then refuse to open it.
- `.unavailable(reason: String)` — no provider could be activated; a vector index may still exist
- `isQueryEmbedderConfigured` — `true` only for `active` and `degraded`

## FrameStore (low-level payload store)

Source: `Sources/Wax/FrameStore.swift`

`public actor FrameStore` — durable frame storage without search indexes, for packages that need raw payloads on the Wax file format.

- `public static func create(at url: URL, walSize: UInt64 = FrameStore.defaultWalSize) async throws -> FrameStore`
- `public static func open(at url: URL) async throws -> FrameStore`
- `@discardableResult public func put(_ content: Data, kind: String, metadata: [String: String] = [:]) async throws -> UInt64` — writes and commits one frame.
- `public func frames() async throws -> [FrameStore.Frame]`, `public func content(frameID: UInt64) async throws -> Data`, `public func delete(frameID: UInt64) async throws`, `public func close() async throws`
- `FrameStore.Frame` (`id`, `kind`, `metadata`, `status: FrameStore.Status` (`.active` / `.deleted`), `supersededBy`)

Use `Memory` for text memory and search. `FrameStore` frames are not indexed.

## Built-in Embeddings

Source: `Sources/Wax/BuiltInEmbeddings.swift`

- `public enum BuiltInEmbeddingProvider { case miniLM, arctic, e5 }`
  - `.miniLM` — all-MiniLM-L6-v2 CoreML embedder; iOS 18/macOS 15+, `MiniLMEmbeddings` trait (87 MB, not on by default; without it `.builtIn(.miniLM)` throws `unavailable`).
  - `.arctic` — Snowflake Arctic Embed Small; iOS 18/macOS 15+, `ArcticEmbeddings` trait.
  - `.e5` — `intfloat/e5-small-v2` (MIT), mean pooling, `"query: "` / `"passage: "` prefixes; iOS 18/macOS 15+, default `E5Embeddings` trait.
- `public enum BuiltInEmbeddings { public static func make(_:options:) async throws -> any EmbeddingProvider }`
- `public struct BuiltInEmbeddingProviderOptions` (`batchSize`, `prewarmBatchSize`, `allowLowPrecisionGPU`, `timeoutSeconds`, `computeUnitsOrder`).
- `public enum BuiltInEmbeddingComputeUnit { cpuOnly, cpuAndGPU, cpuAndNeuralEngine, all }`
- `public enum BuiltInEmbeddingProviderError: LocalizedError { case unavailable(BuiltInEmbeddingProvider), timedOut(BuiltInEmbeddingProvider) }`

## Built-in Reranking

Source: `Sources/Wax/Reranking/Reranking.swift`

- `public enum BuiltInReranker { case msMarcoMiniLM }` — `cross-encoder/ms-marco-MiniLM-L-6-v2` (Apache-2.0) on CoreML, 22 MB INT8 weights, FP16 compute; iOS 18/macOS 15+, `MiniLMReranker` trait. Each document is cut into 288-token `[CLS] query [SEP] window [SEP]` rows that share 64 tokens, up to 16 per document, and scored as the maximum over its windows.
- `public struct RerankingOptions` — `candidateCount` (20, clamped to `RerankingOptions.candidateCountRange`, `1...200`) and `fusion` (`.reciprocalRank(k: 10)`).
- `public enum RerankingFusion { case rerankerOrder, reciprocalRank(k: Int) }` — order by reranker score alone, or fuse `1/(k + retrievalRank) + 1/(k + rerankerRank)`; ties keep the retrieval order.
- `public enum BuiltInRerankers { public static func make(_:computeUnit:timeoutSeconds:) async throws -> any RerankingProvider }` — loads are cached per compute unit for the process.
- `public enum BuiltInRerankerError: LocalizedError { case unavailable(BuiltInReranker), timedOut(BuiltInReranker) }`
- `public protocol RerankingProvider: Sendable` (WaxVectorSearch, `Sources/WaxVectorSearch/Reranking/RerankingProvider.swift`) — `func scores(query: String, documents: [String]) async throws -> [Float]`: one finite score per document, higher is more relevant, comparable within one call.

To reorder a finished `RAGContext` yourself, sort the `items` that `recall` returns.

## Embedding Protocols (public, via WaxVectorSearch)

Source: `Sources/WaxVectorSearch/Embeddings/EmbeddingProvider.swift`

- `public protocol EmbeddingProvider: Sendable` — `dimensions`, `normalize`, `identity`, `func embed(_:) async throws -> [Float]`. Optional `executionMode: ProviderExecutionMode` and `similarity: VectorSimilarity` (default `.cosine`).
- `public enum VectorSimilarity: String, Sendable, Equatable { case cosine, dotProduct }` — how the store ranks the provider's vectors. `.dotProduct` ranks by raw inner product (for dot-product-trained models such as `facebook/contriever`; pair it with `normalize = false`, since with `normalize = true` it ranks like cosine), and its vector-lane scores are not bounded to `-1...1`. A store records its similarity when it first commits vectors; opening it with an embedder that declares another one throws `WaxError.io` ("vector similarity mismatch"), and a provider that attaches later is reported `unavailable`. Changing similarity needs a new store.
- `public protocol BatchEmbeddingProvider: EmbeddingProvider` — `func embed(batch:) async throws -> [[Float]]`.
- `public protocol QueryAwareEmbeddingProvider: EmbeddingProvider` — `func embedQuery(_:) async throws -> [Float]` for retrieval-optimized query embeddings.
- `public struct EmbeddingIdentity` (`provider`, `model`, `dimensions`, `normalized`).

## Errors

- `public enum WaxError` (WaxCore) — `Memory.Error` typealias. Catchable cases include `featureDisabled(feature:)` (API requires a config feature that is off), `missingEmbedder` (vector search enabled but no embedder configured), `invalidEmbedding(reason:)` (provider returned a bad vector), `vectorIndexNotStaged` (a commit was attempted with pending embeddings before the store had a vector index or a declared dimension and similarity), `vectorsRebuilding(reason:progress:)` (vector-only search while vectors from a superseded model revision are re-embedded; `progress` is 0...1, text and hybrid search keep working), `frameNotFound(frameId:)`, `capacityExceeded(limit:requested:)`, `lockUnavailable`, `writerBusy`, `writerTimeout`, plus format/IO cases (`invalidHeader`, `invalidFooter`, `invalidToc`, `encodingError`, `decodingError`, `walCorruption`, `checksumMismatch`, `io`).

## Foundation Models Tools (iOS 26/macOS 26+)

When `canImport(FoundationModels)`: `memory.foundationModelsMemoryTool()`, `memory.foundationModelsTools(kit:)`, `memory.foundationModelsCombinedTools()` expose remember/recall/search as on-device model tools.

- `public enum Memory.EmbeddingPolicy { case automatic, always, never }` — retrieval lane for the tools and session config (`WaxMemoryToolConfig.embeddingPolicy`, session config `embeddingPolicy`): `.automatic` → hybrid, `.always` → vector-only, `.never` → text-only. `WaxMemoryToolConfig.init` takes `searchAlpha: Float? = nil`; with no `searchAlpha` and no per-call `alpha`, hybrid uses the store's default text weight (0.4 for e5-small-v2 stores, 0.5 otherwise), and reading `searchAlpha` returns 0.5.

On iOS 27/macOS 27 with Xcode 27, any `LanguageModel` works:

- `LanguageModelSession.DynamicProfile.waxMemory(_ memory: Memory, configuration: FoundationModelsMemorySessionConfig = .default, onError: (@Sendable (any Error) -> Void)? = nil)` — profile modifier that recalls before each prompt and saves the turn after each response. Recalled memory reaches the model but not `session.transcript`. Store failures go to `onError` (logged when `nil`) and never fail the response. It adds no tools; list `memory.foundationModelsTools(kit:)` inside the profile for those.
- `memory.foundationModelsSession(model: some LanguageModel, ...)` and `WaxFoundationModelSession.init(memory:model:...)` — the wrapper session on any model.

```swift
let session = LanguageModelSession(
    profile: LanguageModelSession.Profile { Instructions("You are a helpful assistant.") }
        .model(model)
        .waxMemory(memory)
)
```

## Photo and video memory (experimental, Darwin)

Sources: `Sources/Wax/PhotoRAG/PhotoMemory.swift`, `Sources/Wax/VideoRAG/VideoMemory.swift`, `Sources/Wax/Embeddings/BuiltInMultimodalEmbeddings.swift`

Available when `canImport(ImageIO)`. These are the public facades. Do not construct `PhotoRAGOrchestrator` or `VideoRAGOrchestrator`.

- `public actor PhotoMemory` — ingest Photos assets or local files, OCR, multimodal embeddings, ranked photo recall
- `public actor VideoMemory` — segment videos, embed keyframes, optional host-supplied transcripts, ranked segment recall
- `public enum BuiltInMultimodalEmbeddings { public static func make(_:options:) async throws -> any MultimodalEmbeddingProvider }`
- `public protocol MultimodalEmbeddingProvider` — shared image + text embedder for the photo/video facades
- Supporting public types: `PhotoID`, `PhotoRAGConfig`, `PhotoFile`, `PhotoQuery`, `PhotoScope`, `PhotoRAGContext`, `VideoID`, `VideoRAGConfig`, `VideoFile`, `VideoQuery`, `VideoScope`, `VideoRAGContext`, `VideoTranscriptProvider`, `VisionOCRProvider`
- `PhotoID` matches `VideoID` (`source` + `id`). Photo delete, filters, file ingest, and `PhotoRAGItem` use `PhotoID`. Wrap Photos `localIdentifier` as `PhotoID(source: .photos, id:)`. On-disk photo metadata stays strings.
- `VideoFile.id` is `VideoID`. Canonical init takes `VideoID`; `VideoFile(id: String, url:)` wraps `source: .file` (trim; empty id falls back to the file URL). `VideoScope.assetIDs` is `[VideoID]`. Wrap Photos `localIdentifier` as `VideoID(source: .photos, id:)`. On-disk video metadata stays strings.

```swift
let embedder = try await BuiltInMultimodalEmbeddings.make(.e5)
let photos = try await PhotoMemory(at: storeURL, embedder: embedder, ocr: VisionOCRProvider())
try await photos.ingest(files: [PhotoFile(id: PhotoID(source: .file, id: "receipt-1"), url: imageURL)])
let context = try await photos.recall(PhotoQuery(text: "coffee receipt"))
try await photos.delete(photoID: PhotoID(source: .file, id: "receipt-1"))
try await photos.close()
```

Video does not transcribe and does not store media bytes. The host supplies transcripts. If a `VideoTranscriptProvider` throws (anything but cancellation), that video is still indexed from keyframes; `VideoRAGContext.Diagnostics.transcriptUnavailableVideoCount` counts such videos among the recalled items.

## Migration

- `OrchestratorConfig.useMetalVectorSearch` is a deprecated `package` shim. Use `vectorEnginePreference` (`true` → `.auto`, `false` → `.cpuOnly`).
- Hybrid search may run as text-only; compare `RAGContext.diagnostics.requestedMode` with `effectiveMode` (and `queryEmbeddingState`).
- `RAGContext.Diagnostics(requestedMode:effectiveMode:queryEmbeddingState:)` is unavailable. Apps read diagnostics from `Memory.recall`; they must not construct illegal triples such as hybrid/vector effective with `queryEmbeddingState == .notRequested`.
- These names are deprecated and go away in 1.0. Do not write new code with them:

| Deprecated | Use |
|---|---|
| `save(_:metadata:)` → `UInt64` | `remember(_:metadata:keepOnDevice:)` → `MemoryID` |
| `save(contentsOf:metadata:)`, `save(contentsOf:)`, `save("a", "b")` | `remember(contentsOf:)` |
| `importDocuments(_:)` | `remember(importing:)` |
| `search(_:options:)`, `search(_:configure:)` | `recall(_:options:)`, `recall(_:configure:)`, `recall(_:limit:)` |
| `search(_:strategy:…)`, `SearchStrategy`, `ResultReranker` | options in `recall(_:configure:)`, then reorder the returned `items`; or `config.reranking` |
| `SearchOptions`, `topK` | `RecallOptions`, `limit` |
| `delete(frameID:)` | `forget(_:)` with the result's `memoryID` |

  `remember` refuses empty text, which `save` accepted. If your app stored frame IDs from `save`, turn each into a `MemoryID` once with `memoryID(forFrameID:)`.

## Package-only (NOT public API)

The following are `package`-access internals. They are used by Wax's own CLI/MCP server and tests, but **cannot be imported or constructed by downstream apps**:

- `MemoryOrchestrator`, `OrchestratorConfig`, `FastRAGConfig` (the engine behind `Memory`)
- `PhotoRAGOrchestrator`, `VideoRAGOrchestrator` (engines behind `PhotoMemory` / `VideoMemory`)
- `WaxSession`, `Wax` actor, `SearchRequest`, `SearchResponse`, `FrameFilter`, structured-memory types (`EntityKey`, facts)
- `MiniLMEmbedder` (use `BuiltInEmbeddings.make(.e5)` or `Memory.Config.embedding = .builtIn(.e5)` instead)

The MCP server's entity and fact graph (`entity_upsert`, `fact_assert`, `facts_query`) is a separate feature and stays MCP/broker-facing. Swift apps keep facts with `Memory.learn`.
