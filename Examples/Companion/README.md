# Companion

An iPhone app that remembers what you tell it, in about 150 lines. It answers with Apple's on-device model, finds related memories by meaning, and has a screen to read, edit and delete them. Nothing leaves the phone.

Open `Companion.xcodeproj` in Xcode 26 or later and run it on iOS 26. Without Apple Intelligence it still remembers, and shows what it found instead of an answer.

- `AppMemory.swift` opens the one store.
- `Companion.swift` looks up, remembers and answers.
- `ConversationView.swift` shows the chat and `MemoryScreen`.
