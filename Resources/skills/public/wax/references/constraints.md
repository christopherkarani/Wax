# Constraints, Quirks, and Limits

## Offline-Only and Single-File Persistence
- Wax is on-device and makes no network calls. Source: `README.md`.
- A single `.wax` file stores data, indexes, metadata, and WAL. Source: `README.md`.
- Wax is not a cloud sync service. Source: `README.md`.

## Public API Surface
- The public Swift API is `Memory` plus experimental `PhotoMemory` / `VideoMemory` (`import Wax`). Use `BuiltInMultimodalEmbeddings.make` for the photo/video embedder. `MemoryOrchestrator`, `PhotoRAGOrchestrator`, `VideoRAGOrchestrator`, `WaxSession`, and the `Wax` actor are package-only internals. Source: `Resources/skills/public/wax/references/public-api.md`.
- Swift apps keep facts with `Memory.learn`. The MCP entity/fact graph is separate and has no Swift API. Source: `README.md`.

## Vector Search and Embeddings
- Built-in embedders (MiniLM, Arctic, e5) require iOS 18/macOS 15+ and their package traits (`E5Embeddings` on by default, `MiniLMEmbeddings` and `ArcticEmbeddings` opt-in; `.automatic` gives new stores e5 and keeps existing stores on the built-in that wrote them, except that a build without MiniLM moves MiniLM stores to e5). Source: `Sources/Wax/BuiltInEmbeddings.swift`.
- `Memory(at:)` opens with `.automatic` embedding: the store is usable while the built-in embedder loads, then live-attaches. If the provider cannot activate, `stats().embeddingStatus` is `unavailable` (hybrid is text; the vector index remains). Source: `Sources/Wax/Memory.swift`.
- On a fresh store with vector search enabled but no embedder, vector search is auto-disabled (text-only); `memory.stats().vectorSearchEnabled` reports the effective state. Source: `Sources/Wax/Orchestrator/MemoryOrchestrator.swift`.
- `Memory.RetrievalMode.hybrid` (default; alias of the canonical `SearchMode`) falls back to the text lane when the vector lane is unavailable; `vectorOnly` throws. `RAGContext.diagnostics` reports requested vs. effective mode. Source: `Sources/Wax/Memory.swift`.
- If query embedding times out, a circuit breaker pauses query embedding for a cooldown (default 60s), then half-opens and retries; a success closes it. Source: `Sources/Wax/Orchestrator/MemoryOrchestrator+Recall.swift` (open/close), `Sources/Wax/Orchestrator/MemoryOrchestrator+EmbedderState.swift` (cooldown check).
- The Metal HNSW vector engine activates automatically at 10,000+ vectors; smaller indexes use an exact Accelerate/CPU flat index. Source: `Sources/WaxVectorSearch/LoadedVectorSearchEngine.swift`.

## Photo and Video RAG Constraints
- Apps use experimental `PhotoMemory` / `VideoMemory` (`import Wax`). `PhotoRAGOrchestrator` and `VideoRAGOrchestrator` are package-only. Source: `Resources/skills/public/wax/references/public-api.md`.
- Video RAG requires host-supplied transcripts; Wax does not transcribe in v1. Source: `README.md`, `Sources/Wax/VideoRAG/VideoRAGProtocols.swift`.
- Video RAG stores text and metadata only; it does not store video/audio clip bytes. Source: `README.md`.
- The video pipeline requires normalized embeddings when `vectorEnginePreference != .cpuOnly` (Metal-backed search). Source: `Sources/Wax/VideoRAG/VideoRAGOrchestrator.swift`.
- Photos sync is offline-only; iCloud-only assets are indexed as metadata-only and marked degraded. Source: `README.md`.

## Determinism and Token Budgets
- Deterministic retrieval and strict token budgets (cl100k_base) are documented. Source: `README.md`.

## Persistence Lifecycle
- `Memory.save(...)` writes to the WAL; `Memory.flush()` commits pending writes to durable storage; `Memory.close()` flushes and closes. Source: `Sources/Wax/Memory.swift`.
- `Memory.delete(frameID:)` soft-deletes the whole memory that the frame is, or is a chunk of, and removes it from the text and vector indexes, committed immediately. Source: `Sources/Wax/Memory.swift`.
