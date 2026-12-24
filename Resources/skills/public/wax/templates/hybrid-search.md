Template: Hybrid Search (Memory)
Goal: Run hybrid search fusing text + vector signals through the public Memory facade.

Placeholders:
- <STORE_URL>
- <QUERY>
- <ALPHA>
- <LIMIT>

Steps:
1. Open Memory (`.automatic` loads e5 in the background and live-attaches).
2. Recall with `.hybrid(alpha:)`.
3. Check `results.diagnostics` to confirm the vector lane actually ran.

Swift Skeleton:
```swift
import Foundation
import Wax

let memory = try await Memory(at: <STORE_URL>)

let results = try await memory.recall(
    <QUERY>,
    options: .init(limit: <LIMIT>, mode: .hybrid(alpha: <ALPHA>))
)

for item in results.items {
    // item.sources contains .vector when the vector lane contributed
    print(item.text)
}

if let diagnostics = results.diagnostics {
    // Memory.RetrievalMode (alias of SearchMode) prints as "hybrid(alpha=…)" or "text" when the vector lane was unavailable
    print(diagnostics.effectiveMode, diagnostics.queryEmbeddingState)
}

try await memory.close()
```
