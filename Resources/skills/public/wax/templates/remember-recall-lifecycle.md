Template: Remember / Recall Lifecycle
Goal: Ingest content, retrieve context, then persist and close.

Placeholders:
- <STORE_URL>
- <CONTENT>
- <QUERY>
- <METADATA>

Steps:
1. Open Memory.
2. Remember content with metadata.
3. Recall with a query.
4. Flush and close when done.

Swift Skeleton:
```swift
import Foundation
import Wax

let storeURL = <STORE_URL>
let memory = try await Memory(at: storeURL)

try await memory.remember(
    <CONTENT>,
    metadata: <METADATA>
)

let results = try await memory.recall(<QUERY>)
_ = results.items
_ = results.diagnostics  // requested vs. effective retrieval mode

try await memory.flush()
try await memory.close()
```
