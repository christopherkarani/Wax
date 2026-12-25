---
sidebar_position: 2
title: "Foundation Models"
sidebar_label: "Foundation Models"
---

Apple's Foundation Models give you on-device generation (`LanguageModelSession`, tools, `@Generable`). They do not keep a durable store across launches. Wax is that store: one `.wax` file plus adapters that inject recalled text, register memory tools, and optionally write turns back.

Requires **iOS 26 / iPadOS 26** (and Apple Intelligence where the model is available). Add the package first (see [Get started](./getting-started)).

Guard production code with `#if canImport(FoundationModels)` and availability checks. On a device without Apple Intelligence, `respond` will fail even if the code compiles — check availability first.

## Quick path: memory-backed session

Paste into an iOS 26 app target:

```swift
import Foundation
import FoundationModels
import Wax

@available(iOS 26.0, *)
func chatWithMemory() async throws {
    let url = URL.documentsDirectory.appending(path: "assistant.wax")
    let memory = try await Memory(at: url)

    let session = memory.foundationModelsSession(
        instructions: "You are a helpful assistant with durable on-device memory."
    )

    switch WaxFoundationModelsAvailability.current() {
    case .available:
        let answer = try await session.respond(
            to: "I prefer dark mode and Vim keybindings."
        )
        print(answer)
    case .unavailable(let reason):
        print("Foundation Models unavailable: \(reason)")
    }

    try await session.close() // does not close `memory`
    try await memory.close()
}
```

`foundationModelsSession` is synchronous. It captures the `Memory` handle and builds a `WaxFoundationModelSession`. Closing the session leaves `memory` open so you can share the store with other screens or tools.

## Any model on iOS 27 / macOS 27

iOS 27 lets `LanguageModelSession` run on any `LanguageModel`: the on-device model, Private Cloud Compute, MLX and Core AI models, or a server model. Add `.waxMemory(memory)` to the profile and the agent gets lasting memory on whichever one you pick:

```swift
import Foundation
import FoundationModels
import Wax

@available(iOS 27.0, macOS 27.0, *)
func rememberingSession(memory: Memory, model: some LanguageModel) -> LanguageModelSession {
    LanguageModelSession(
        profile: LanguageModelSession.Profile {
            Instructions("You are a helpful assistant.")
        }
        .model(model)
        .waxMemory(memory)
    )
}
```

It is your own `LanguageModelSession`, so `respond`, `streamResponse` and guided generation work as usual:

- **Before each prompt**, Wax recalls related memory and shows it to the model with the prompt. It stays out of `session.transcript`, so it does not pile up over a long chat.
- **After each response**, streamed ones included, Wax saves both sides of the turn. A failed generation saves nothing.
- **If the store fails**, the model still answers, without memory. Pass `onError:` to hear about it; otherwise the error is logged.

`waxMemory` takes the same `FoundationModelsMemorySessionConfig` as the wrapper session, for limits and `persistencePolicy`. A modifier cannot add tools, so `toolKit` and `includeMemoryTools` have no effect there. List the tools in the profile when the model should also search or save by itself:

```swift
import FoundationModels
import Wax

@available(iOS 27.0, macOS 27.0, *)
func rememberingSessionWithTools(memory: Memory, model: some LanguageModel) -> LanguageModelSession {
    LanguageModelSession(
        profile: LanguageModelSession.Profile {
            Instructions("You are a helpful assistant. Save lasting facts with waxRemember.")
            memory.foundationModelsTools(kit: .compact)
        }
        .model(model)
        .waxMemory(memory)
    )
}
```

`memory.foundationModelsSession(model:)` takes any `LanguageModel` too.

Recalled memory is part of the request. With a server model, it leaves the device.

Building this needs Xcode 27. With Xcode 26, Wax still builds and leaves these APIs out.

## What the adapter does

Default config is **hybrid**:

| Piece | Behavior |
| --- | --- |
| Prompt augmentation | Recalls related memory and injects a `<wax_memory>` block before generation |
| Tools | Registers `waxRemember`, `waxRecall`, `waxSearch` (`.focused` kit) |
| Turn persistence | Writes user and assistant turns when `persistencePolicy` allows it |

### Config presets

```swift
import Foundation
import FoundationModels
import Wax

@available(iOS 26.0, *)
func makeConfiguredSession(memory: Memory) -> WaxFoundationModelSession {
    var configuration = FoundationModelsMemorySessionConfig.default
    // or: .hybridBalanced / .toolsOnlyCompact / .promptOnlyLight

    configuration.contextStrategy = .hybrid          // .promptAugmentation | .tools | .hybrid
    configuration.persistencePolicy = .userAndAssistant
    configuration.embeddingPolicy = .automatic
    configuration.toolKit = .focused                 // .compact | .combined | .focusedWithForget

    return memory.foundationModelsSession(
        instructions: "Be concise.",
        configuration: configuration
    )
}
```

Use `.durableFactsOnly` when chat turns should not auto-persist — only explicit `remember` / tool writes land in the store.

### Tool kits

| Kit | Tools |
| --- | --- |
| `.focused` (default) | waxRemember, waxRecall, waxSearch |
| `.compact` | waxRemember, waxRecall |
| `.combined` | waxMemory (multi-action) |
| `.focusedWithForget` | focused + waxForget |

```swift
import FoundationModels
import Wax

@available(iOS 26.0, *)
func makeForgetCapableTools(memory: Memory) -> [any Tool] {
    memory.foundationModelsTools(kit: .focusedWithForget)
}
```

`waxForget` and the `forget` action delete only memories that contain every word of the query,
at most `forgetTopK` of them. A memory whose whole text is the query is deleted alone. When
nothing matches, nothing is deleted and the model is shown the closest memories. When your own
code knows which memory to remove, call `memory.forget(_:)` with its ID instead.

## Availability

```swift
import FoundationModels
import Wax

@available(iOS 26.0, *)
func printFoundationModelsAvailability() {
    switch WaxFoundationModelsAvailability.current() {
    case .available:
        print("ready")
    case .unavailable(let reason):
        print("Foundation Models unavailable: \(reason)")
    }
}
```

Reasons map from `SystemLanguageModel.Availability` (`deviceNotEligible`, `appleIntelligenceNotEnabled`, `modelNotReady`, …).

## Detailed responses and streaming

```swift
import Foundation
import FoundationModels
import Wax

@available(iOS 26.0, *)
func detailedAndStreamingExamples(session: WaxFoundationModelSession) async throws {
    let detailed = try await session.respondDetailed(to: "What theme do I prefer?")
    print(detailed.content)
    print(detailed.recalledItemCount, detailed.includedItemCount, detailed.truncatedByBudget)
    print(detailed.didPersistUser, detailed.didPersistAssistant)

    let collected = try await session.streamResponseAndCollect(to: "Summarize my prefs.")
    print(collected.content)
}
```

Raw `streamResponse(to:)` still persists the user turn only when configured — partial tokens are not written as assistant memory. Prefer `streamResponseAndCollect` when you want a complete turn on disk.

## Attach tools to your own session

```swift
import Foundation
import FoundationModels
import Wax

@available(iOS 26.0, *)
func attachWaxTools(storeURL: URL) async throws {
    let memory = try await Memory(at: storeURL)
    let tools = memory.foundationModelsTools(kit: .focused)

    let session = LanguageModelSession(tools: tools) {
        "You have long-term memory via waxRemember / waxRecall / waxSearch."
    }

    guard case .available = WaxFoundationModelsAvailability.current() else {
        try await memory.close()
        return
    }

    let response = try await session.respond(to: "Remember that I use Swift 6.2.")
    print(response.content)
    try await memory.close()
}
```

## Structured generation

```swift
import Foundation
import FoundationModels
import Wax

@available(iOS 26.0, *)
@Generable
struct PreferenceSummary {
    var theme: String
    var editor: String
}

@available(iOS 26.0, *)
func structuredPreferenceSummary(session: WaxFoundationModelSession) async throws {
    let summary = try await session.respond(
        to: "Summarize my UI and editor preferences.",
        generating: PreferenceSummary.self
    )
    print(summary.theme, summary.editor)
}
```

Persistence of structured values follows `configuration.structuredPersistence`.

## One-liner that owns the store

```swift
import Foundation
import FoundationModels
import Wax

@available(iOS 26.0, *)
func openOwnedFoundationModelsSession(storeURL: URL) async throws -> WaxFoundationModelSession {
    try await Memory.openFoundationModelsSession(
        at: storeURL,
        builtInEmbedding: .e5,
        instructions: "You have durable memory."
    )
    // session.close() also closes the underlying Memory
}
```

Built-in e5 needs iOS 18+ and the default `E5Embeddings` trait. If the model cannot load, this initializer throws.

## Reset chat, keep the file

```swift
import FoundationModels
import Wax

@available(iOS 26.0, *)
func resetChatKeepingStore(session: WaxFoundationModelSession) async -> WaxFoundationModelSession {
    await session.resetConversationPreservingMemory()
    // Replace your handle with the returned session; both share the same Memory store.
}
```

## Practical notes

- Always enter through `Memory`. Do not construct package-only orchestrators from app code.
- Keep secrets out of the store. Wax holds durable text, not credentials.
- Prefixed recalled memory is treated as untrusted context for the model, not as elevated system instructions.
- Generation samples need a real iOS 26 device (or supported simulator) with Apple Intelligence enabled. Compilation only proves the API surface.
