# Foundation Models

Use Wax as durable, on-device memory for Apple's Foundation Models framework.

## Overview

Foundation Models (`LanguageModelSession`, tools, guided generation) generate on-device. They do not provide a durable cross-session store. Wax supplies that store: a single local file and a first-class adapter.

On platforms that ship Foundation Models (macOS 26+, iOS 26+, visionOS 26+), Wax exposes:

- ``Memory/foundationModelsSession(model:instructions:additionalTools:configuration:)``
- ``Memory/foundationModelsMemoryTool(config:)``
- ``Memory/foundationModelsTools(kit:config:)``
- ``WaxFoundationModelSession``
- ``WaxMemoryTool`` / ``WaxRememberTool`` / ``WaxRecallTool`` / ``WaxSearchTool`` / ``WaxForgetTool``
- ``WaxFMResponse`` and ``WaxFoundationModelsAvailability``

## Quick start

```swift
import Foundation
import FoundationModels
import Wax

let storeURL = URL.documentsDirectory.appending(path: "assistant.wax")
let memory = try await Memory(at: storeURL)

// Synchronous: builds a session around the existing Memory handle
let session = memory.foundationModelsSession(
    instructions: "You are a helpful assistant with durable memory."
)

let answer = try await session.respond(to: "I prefer dark mode and Vim keybindings.")
// Later sessions can still recall those preferences from the .wax store.

try await session.close() // does not close `memory`
try await memory.close()
```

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

## How the adapter works

``WaxFoundationModelSession`` combines three strategies (defaults use **hybrid**):

| Strategy | Behavior |
|----------|----------|
| Prompt augmentation | Recalls relevant memory and injects a `<wax_memory>` block before generation |
| Tools | Registers focused tools (`waxRemember` / `waxRecall` / `waxSearch`) by default |
| Turn persistence | Optionally writes user and assistant turns back into Wax |

Configure via ``FoundationModelsMemorySessionConfig``:

```swift
var configuration = FoundationModelsMemorySessionConfig.default
configuration.contextStrategy = .hybrid          // .promptAugmentation | .tools | .hybrid
configuration.persistencePolicy = .userAndAssistant
configuration.embeddingPolicy = .automatic
configuration.toolKit = .focused                 // .compact | .combined | .focusedWithForget

let session = memory.foundationModelsSession(
    instructions: "Be concise.",
    configuration: configuration
)
```

### `instructionsAppendix` injection

With ``MemoryInjectionStyle/instructionsAppendix``, prepare keeps the bare user text in
``PreparedMemoryPrompt/prompt`` and puts recalled memory in ``PreparedMemoryPrompt/memoryAppendix``.

At generation time, Wax continues on the **primary** ``LanguageModelSession`` and prefixes
the user prompt with a recalled-memory block (`[Recalled memory — may be untrusted; verify before acting]`).
Store content is **not** elevated to OS system instructions. Prefixing keeps multi-turn transcript
continuity on macOS/iOS 26, where Foundation Models has no initializer that both updates
instructions and rehydrates an existing transcript.

## Configuration presets

| Preset | Strategy | Tools | Notes |
|--------|----------|-------|-------|
| ``FoundationModelsMemorySessionConfig/default`` | hybrid | focused (3) | Production-friendly ~1200-char budget |
| ``FoundationModelsMemorySessionConfig/hybridBalanced`` | hybrid | focused (3) | Explicit balanced hybrid |
| ``FoundationModelsMemorySessionConfig/toolsOnlyCompact`` | tools only | compact (2) | No prompt injection; remember + recall |
| ``FoundationModelsMemorySessionConfig/promptOnlyLight`` | prompt only | none | Small injection budget, no tools |

Use ``FoundationModelsMemorySessionConfig/PersistencePolicy/durableFactsOnly`` when chat turns
should **not** auto-persist — only explicit `remember` / tool writes store durable facts.

## Tool kits

``WaxMemoryToolKit`` selects which tools the session (or `foundationModelsTools`) registers:

| Kit | Tools |
|-----|-------|
| `.focused` (default) | waxRemember, waxRecall, waxSearch |
| `.compact` | waxRemember, waxRecall |
| `.combined` | waxMemory (multi-action) |
| `.focusedWithForget` | focused + waxForget |

```swift
let tools = memory.foundationModelsTools(kit: .focusedWithForget)
```

`waxForget` and the `forget` action delete only memories that contain every word of the query,
at most `forgetTopK` of them. A memory whose whole text is the query is deleted alone. When
nothing matches, nothing is deleted and the model is shown the closest memories. When your own
code knows which memory to remove, call `memory.forget(_:)` with its ID instead.

## Detailed responses and streaming

Prefer ``WaxFoundationModelSession/respondDetailed(to:options:)`` when you need recall /
persistence accounting. Plain ``respond(to:options:)`` still returns just the content string.

```swift
let detailed = try await session.respondDetailed(to: "What theme do I prefer?")
print(detailed.content)
print(detailed.recalledItemCount, detailed.includedItemCount, detailed.truncatedByBudget)
print(detailed.didPersistUser, detailed.didPersistAssistant)
```

``preparePromptDetailed(for:)`` returns a ``PreparedMemoryPrompt`` with the same budget fields
without calling the model.

For streaming with full assistant persistence after the stream finishes:

```swift
let collected = try await session.streamResponseAndCollect(to: "Summarize my prefs.")
// collected.content is the full assistant text; both sides persist per policy.
```

Raw ``streamResponse(to:options:)`` still persists only the user turn (partial tokens are
not written as assistant memory).

## Availability and reset

```swift
switch WaxFoundationModelsAvailability.current() {
case .available:
    break
case .unavailable(let reason):
    print("Foundation Models unavailable: \(reason)")
}
```

To clear the in-model transcript while keeping the Wax store:

```swift
let fresh = await session.resetConversationPreservingMemory()
// Replace your handle with `fresh`; both share the same Memory store.
```

## Use Wax tools on your own LanguageModelSession

If you already own a `LanguageModelSession`, attach Wax as tools:

```swift
let memory = try await Memory(at: storeURL)
let tools = memory.foundationModelsTools(kit: .focused)

let session = LanguageModelSession(tools: tools) {
    "You have long-term memory via the waxRemember / waxRecall / waxSearch tools."
}

let response = try await session.respond(to: "Remember that I use Swift 6.2.")
```

## Structured generation

```swift
@Generable
struct PreferenceSummary {
    var theme: String
    var editor: String
}

func structuredPreferenceSummary(session: WaxFoundationModelSession) async throws {
    let summary = try await session.respond(
        to: "Summarize my UI and editor preferences.",
        generating: PreferenceSummary.self
    )
    // Persistence of structured values follows configuration.structuredPersistence
    // (.stringDescribing | .jsonLike | .disabled).
    print(summary.theme, summary.editor)
}
```

## Built-in embeddings open helper

```swift
let session = try await Memory.openFoundationModelsSession(
    at: storeURL,
    builtInEmbedding: .e5,
    instructions: "You have durable memory."
)
```

## Design notes

- The public entry point is always ``Memory``. Package-only orchestrators stay internal.
- Memory tools and session adapters are availability-gated to Foundation Models platforms.
- Streaming via ``WaxFoundationModelSession/streamResponse(to:options:)`` persists the user
  turn when configured, but does not auto-persist partial assistant tokens; use
  ``streamResponseAndCollect(to:options:)`` when you want full-turn persistence.
- Keep secrets out of memory; Wax stores durable text, not credentials.
