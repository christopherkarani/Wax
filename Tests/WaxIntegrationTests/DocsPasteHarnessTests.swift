import Foundation
import Testing
import Wax
import WaxTestSupport

// MARK: - Pasteable samples (kept in lockstep with Resources/website/docs/ios)

/// Mirrors `waxQuickStart` from `ios/getting-started.md`.
func docsPaste_waxQuickStart(storeURL: URL) async throws -> String {
    let memory = try await Memory(at: storeURL) { config in
        // Force text-only so the sample runs on Linux CI without CoreML/MiniLM.
        config.enableVectorSearch = false
    }

    try await memory.remember("The user is building a habit tracker in SwiftUI.")
    try await memory.remember("Preferred theme: dark mode.")

    let results = try await memory.recall(
        "What is the user building?",
        options: .init(mode: .textOnly)
    )
    guard let best = results.items.first?.text else {
        struct DocsPasteError: Error, CustomStringConvertible {
            var description: String
        }
        throw DocsPasteError(description: "docs paste quick start returned no hits")
    }
    try await memory.close()
    return best
}

/// Mirrors diagnostics sample from `ios/getting-started.md`.
func docsPaste_waxPrintSearchDiagnostics(storeURL: URL) async throws -> (
    requested: String,
    effective: String,
    vectorEnabled: Bool
) {
    let memory = try await Memory(at: storeURL) { config in
        config.enableVectorSearch = false
    }

    try await memory.remember("Q4 roadmap notes with Alice.")
    let results = try await memory.recall("roadmap", options: .init(mode: .textOnly))
    guard let diagnostics = results.diagnostics else {
        struct DocsPasteError: Error, CustomStringConvertible {
            var description: String
        }
        throw DocsPasteError(description: "docs paste diagnostics missing RAGContext.diagnostics")
    }

    let stats = await memory.stats()
    try await memory.close()
    return (
        diagnostics.requestedMode.diagnosticsSummary,
        diagnostics.effectiveMode.diagnosticsSummary,
        stats.vectorSearchEnabled
    )
}

/// Mirrors Memory API save + search + lifecycle samples.
func docsPaste_memoryAPIRoundTrip(storeURL: URL) async throws -> Int {
    let memory = try await Memory(at: storeURL) { config in
        config.enableTextSearch = true
        config.enableVectorSearch = false
        config.ingestConcurrency = 1
        config.ingestBatchSize = 32
    }

    try await memory.remember("Had coffee with Alice. She mentioned the Q4 roadmap.")
    try await memory.remember(
        "Team standup notes",
        metadata: ["source": "standup", "day": "2026-08-15"]
    )
    try await memory.flush()

    let lexical = try await memory.recall(
        "Alice roadmap",
        options: .init(mode: .textOnly)
    )

    do {
        _ = try await memory.recall(
            "roadmap discussion",
            options: .init(mode: .vectorOnly)
        )
        Issue.record("vectorOnly should fail without an embedder")
    } catch {
        // Expected when vector search is disabled / no embedder.
    }

    let hybrid = try await memory.recall(
        "Alice roadmap",
        options: .init(limit: 12, mode: .hybrid(alpha: 0.7))
    )
    #expect(hybrid.items.count >= 0)

    let stats = await memory.stats()
    #expect(stats.vectorSearchEnabled == false)

    try await memory.close()
    return lexical.items.count
}

/// Mirrors the context budget, time phrase, correct and forget samples from `ios/memory-api.md`.
func docsPaste_budgetCorrectAndForget(storeURL: URL) async throws -> (items: Int, port: [String], left: Int) {
    let memory = try await Memory(at: storeURL) { config in
        config.enableVectorSearch = false
    }
    for index in 0..<20 {
        try await memory.remember("Offsite planning note \(index): agenda, travel, venue, catering and budget details.")
    }
    let id = try await memory.remember("The API listens on port 8080")

    let wide = try await memory.recall("offsite") { options in
        options.limit = 20
        options.mode = .textOnly
        options.maxContextTokens = 8_000
        options.inferTimeRange = false
    }

    try await memory.correct(id, to: "The API listens on port 9090")
    let found = try await memory.recall("API port", limit: 1)
    if let id = found.items.first?.memoryID {
        try await memory.forget(id)
    }
    let left = try await memory.recall("API port")
    try await memory.close()
    return (wide.items.count, found.items.map(\.text), left.items.count)
}

/// Mirrors custom embedder shape + `.custom` wiring from `ios/memory-api.md`.
actor DocsPasteMyEmbedder: EmbeddingProvider {
    let dimensions = 384
    let normalize = true
    let identity: EmbeddingIdentity? = .init(
        provider: "Local",
        model: "v1",
        dimensions: 384,
        normalized: true
    )

    func embed(_ text: String) async throws -> [Float] {
        var vector = [Float](repeating: 0, count: dimensions)
        let hash = text.utf8.reduce(0) { $0 &+ Int($1) }
        for i in 0..<dimensions {
            vector[i] = Float((hash &+ i) % 100) / 100.0
        }
        let norm = sqrt(vector.reduce(Float(0)) { $0 + $1 * $1 })
        if normalize, norm > 0 {
            for i in 0..<dimensions { vector[i] /= norm }
        }
        return vector
    }
}

func docsPaste_customEmbedderRoundTrip(storeURL: URL) async throws -> Int {
    let embedder = DocsPasteMyEmbedder()
    let memory = try await Memory(at: storeURL) { config in
        config.embedding = .custom(embedder)
    }
    try await memory.remember("User prefers Vim keybindings.")
    let results = try await memory.recall(
        "editor preferences",
        options: .init(limit: 5, mode: .hybrid(alpha: 0.5))
    )
    try await memory.close()
    return results.items.count
}

// MARK: - Executable validation

@Test
func docsPasteQuickStartRuns() async throws {
    try await TempFiles.withTempFile { url in
        let text = try await docsPaste_waxQuickStart(storeURL: url)
        #expect(text.localizedCaseInsensitiveContains("habit tracker"))
    }
}

@Test
func docsPasteDiagnosticsAndStatsRun() async throws {
    try await TempFiles.withTempFile { url in
        let result = try await docsPaste_waxPrintSearchDiagnostics(storeURL: url)
        #expect(!result.requested.isEmpty)
        #expect(!result.effective.isEmpty)
        #expect(result.vectorEnabled == false)
    }
}

@Test
func docsPasteBudgetCorrectAndForgetRuns() async throws {
    try await TempFiles.withTempFile { url in
        let result = try await docsPaste_budgetCorrectAndForget(storeURL: url)
        #expect(result.items == 20)
        #expect(result.port == ["The API listens on port 9090"])
        #expect(result.left == 0)
    }
}

@Test
func docsPasteMemoryAPIRoundTripRuns() async throws {
    try await TempFiles.withTempFile { url in
        let hits = try await docsPaste_memoryAPIRoundTrip(storeURL: url)
        #expect(hits >= 1)
    }
}

@Test
func docsPasteCustomEmbedderRuns() async throws {
    try await TempFiles.withTempFile { url in
        let hits = try await docsPaste_customEmbedderRoundTrip(storeURL: url)
        #expect(hits >= 1)
    }
}

/// Mirrors `openSealedDocsMemory` from DocC `GettingStarted.md`, plus the locking option.
func docsPaste_protectionAndLocking(storeURL: URL) async throws -> Int {
    let memory = try await Memory(at: storeURL) { config in
        config.enableVectorSearch = false
        config.fileProtection = .complete
        config.fileLocking = .whileInUse(idle: .seconds(2))
    }
    try await memory.remember("The spare key is under the blue pot.")
    let results = try await memory.recall("spare key", options: .init(mode: .textOnly))
    try await memory.close()
    return results.items.count
}

@Test
func docsPasteProtectionAndLockingRuns() async throws {
    #expect(Memory.Config.default.fileProtection == StoreFileProtection.completeUntilFirstUserAuthentication)
    #expect(Memory.Config.default.fileLocking == Memory.FileLocking.automatic)
    try await TempFiles.withTempFile { url in
        let hits = try await docsPaste_protectionAndLocking(storeURL: url)
        #expect(hits >= 1)
    }
}

// MARK: - Markdown paste-contract checks

@Test
func iosDocsSnippetsAreCompleteFunctionsNotBareTopLevelAwait() throws {
    let iosDir = DocumentationPaths.websiteDocs.appendingPathComponent("ios")
    let files = try FileManager.default.contentsOfDirectory(
        at: iosDir,
        includingPropertiesForKeys: nil
    )

    for file in files where file.pathExtension == "md" {
        let text = try String(contentsOf: file, encoding: .utf8)
        let blocks = text.components(separatedBy: "```swift")
        for (index, block) in blocks.dropFirst().enumerated() {
            let code = String(block.split(separator: "```", maxSplits: 1).first ?? "")
            let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            // Package.swift fragments are not executable app pastes.
            if trimmed.hasPrefix("dependencies:") || trimmed.hasPrefix(".target(") {
                continue
            }
            // SwiftUI view-modifier call sites are pasted onto an existing View.
            if trimmed.hasPrefix(".task") || trimmed.hasPrefix("Text(") {
                continue
            }

            let isTypeOrFunc =
                trimmed.contains("func ")
                || trimmed.contains("struct ")
                || trimmed.contains("actor ")
                || trimmed.contains("@available")
            #expect(
                isTypeOrFunc,
                "\(file.lastPathComponent) swift block #\(index + 1) must be a complete pasteable type/func, not a bare fragment"
            )

            #expect(
                !trimmed.contains("defer { try? await"),
                "\(file.lastPathComponent) block #\(index + 1): defer cannot await"
            )
        }
    }
}

@Test
func iosDocsPinAPublishedRelease() throws {
    let gettingStarted = try String(
        contentsOf: DocumentationPaths.websiteDocs.appendingPathComponent("ios/getting-started.md"),
        encoding: .utf8
    )
    let pinned = try #require(DocumentationPaths.pinnedWaxVersion(in: gettingStarted))
    #expect(pinned.compare(WaxReleaseInfo.version, options: .numeric) != .orderedDescending)
    #expect(!gettingStarted.contains("branch: \"main\""))

    let fm = try String(
        contentsOf: DocumentationPaths.websiteDocs.appendingPathComponent("ios/foundation-models.md"),
        encoding: .utf8
    )
    #expect(fm.contains("func chatWithMemory()"))
    #expect(fm.contains("WaxFoundationModelsAvailability.current()"))
    #expect(!fm.contains("await memory.foundationModelsSession"))
}

#if canImport(FoundationModels)
import FoundationModels

@available(iOS 26.0, macOS 26.0, visionOS 26.0, *)
@Test
func docsPasteFoundationModelsSessionCompilesAndCloses() async throws {
    try await TempFiles.withTempFile { url in
        let memory = try await Memory(at: url) { config in
            config.enableVectorSearch = false
        }
        let session = memory.foundationModelsSession(
            instructions: "You are a helpful assistant with durable on-device memory."
        )
        _ = makeConfiguredSessionForDocs(memory: memory)
        _ = memory.foundationModelsTools(kit: .focusedWithForget)

        switch WaxFoundationModelsAvailability.current() {
        case .available:
            // Device-dependent generation — do not require Apple Intelligence in CI.
            break
        case .unavailable:
            break
        }

        let fresh = await session.resetConversationPreservingMemory()
        try await fresh.close()
        try await session.close()
        try await memory.close()
    }
}

@available(iOS 26.0, macOS 26.0, visionOS 26.0, *)
private func makeConfiguredSessionForDocs(memory: Memory) -> WaxFoundationModelSession {
    var configuration = FoundationModelsMemorySessionConfig.default
    configuration.contextStrategy = .hybrid
    configuration.persistencePolicy = .userAndAssistant
    configuration.embeddingPolicy = .automatic
    configuration.toolKit = .focused
    return memory.foundationModelsSession(
        instructions: "Be concise.",
        configuration: configuration
    )
}

#if compiler(>=6.4)
/// Mirrors the "Any model on iOS 27 / macOS 27" samples.
@available(iOS 27.0, macOS 27.0, visionOS 27.0, *)
private func rememberingSession(memory: Memory, model: some LanguageModel) -> LanguageModelSession {
    LanguageModelSession(
        profile: LanguageModelSession.Profile {
            Instructions("You are a helpful assistant.")
        }
        .model(model)
        .waxMemory(memory)
    )
}

@available(iOS 27.0, macOS 27.0, visionOS 27.0, *)
private func rememberingSessionWithTools(
    memory: Memory,
    model: some LanguageModel
) -> LanguageModelSession {
    LanguageModelSession(
        profile: LanguageModelSession.Profile {
            Instructions("You are a helpful assistant. Save lasting facts with waxRemember.")
            memory.foundationModelsTools(kit: .compact)
        }
        .model(model)
        .waxMemory(memory)
    )
}

@available(iOS 27.0, macOS 27.0, visionOS 27.0, *)
@Test
func docsPasteAnyModelSessionsConstruct() async throws {
    try await TempFiles.withTempFile { url in
        let memory = try await Memory(at: url) { $0.enableVectorSearch = false }
        _ = rememberingSession(memory: memory, model: SystemLanguageModel.default)
        _ = rememberingSessionWithTools(memory: memory, model: SystemLanguageModel.default)
        try await memory.close()
    }
}
#endif
#endif

// MARK: - Photo / video public facade paste contract

@Test
func docsPastePublicAPISkillAndWebsiteNamePhotoVideoFacades() throws {
    let repoRoot = DocumentationPaths.repoRoot
    for relativePath in [
        "Resources/skills/public/wax/references/public-api.md",
        "Resources/skills/public/wax/SKILL.md",
        "Resources/website/docs/intro.md",
        "Resources/website/docs/media/photo-rag.md",
        "Resources/website/docs/media/video-rag.md",
    ] {
        let doc = try String(
            contentsOf: repoRoot.appendingPathComponent(relativePath),
            encoding: .utf8
        )
        #expect(doc.contains("PhotoMemory"), "\(relativePath) must name PhotoMemory")
        #expect(doc.contains("VideoMemory"), "\(relativePath) must name VideoMemory")
        #expect(doc.contains("BuiltInMultimodalEmbeddings"), "\(relativePath) must name BuiltInMultimodalEmbeddings")
        if relativePath.hasSuffix("public-api.md") {
            #expect(doc.contains("PhotoID"), "\(relativePath) must name PhotoID")
        }
        #expect(!doc.contains("wait for a stable public facade"), "\(relativePath)")
        #expect(!doc.contains("wait for a facade"), "\(relativePath)")
    }
}

#if canImport(ImageIO)
/// Mirrors the `public-api.md` PhotoMemory / VideoMemory construction sample.
func docsPaste_photoVideoFacades(photoStoreURL: URL, videoStoreURL: URL) async throws {
    let embedder: any MultimodalEmbeddingProvider
    if ProcessInfo.processInfo.environment["WAX_TEST_E5"] == "1" {
        embedder = try await BuiltInMultimodalEmbeddings.make(.e5)
    } else {
        embedder = DeterministicMultimodalEmbedder()
    }

    #if canImport(Vision)
    let photos = try await PhotoMemory(
        at: photoStoreURL,
        embedder: embedder,
        ocr: VisionOCRProvider()
    )
    #else
    let photos = try await PhotoMemory(at: photoStoreURL, embedder: embedder)
    #endif
    try await photos.close()

    let videos = try await VideoMemory(at: videoStoreURL, embedder: embedder)
    try await videos.close()
}

@Test
func docsPastePhotoVideoFacadesConstruct() async throws {
    try await TempFiles.withTempFile { photoURL in
        try await TempFiles.withTempFile { videoURL in
            try await docsPaste_photoVideoFacades(
                photoStoreURL: photoURL,
                videoStoreURL: videoURL
            )
        }
    }
}
#endif

/// Mirrors the memories, facts and users sample in `public-api.md` and the wax skill.
func docsPaste_factsAndUsers(storeURL: URL) async throws -> (facts: Int, entries: Int, remaining: [String]) {
    let memory = try await Memory(at: storeURL) { $0.enableVectorSearch = false }
    let said = try await memory.remember("We finally moved. I live in Utrecht now.")
    let home = try await memory.learn(
        "Lives in Utrecht",
        key: "home city",
        from: [.init(said, quote: "I live in Utrecht now")]
    )
    let found = try await memory.recall("Where do they live?", limit: 5)
    #expect(found.items.allSatisfy { $0.memoryID != nil })
    let facts = try await memory.facts()
    let entries = try await memory.entries(limit: 50)
    try await memory.correct(home, to: "Lives in Utrecht, near the station")
    try await memory.forget(home)

    let ana = memory.user("ana")
    try await ana.remember("I'm allergic to nuts.")
    let remaining = try await memory.entries().map(\.text)
    try await memory.close()
    return (facts.count, entries.count, remaining)
}

@Test func docsPasteFactsAndUsersRuns() async throws {
    try await TempFiles.withTempFile { url in
        let result = try await docsPaste_factsAndUsers(storeURL: url)
        #expect(result.facts == 1)
        #expect(result.entries == 1)
        #expect(result.remaining == ["We finally moved. ."])
    }
}

/// Mirrors the sharing sample in `public-api.md`.
@Test
func docsPasteSharingRuns() async throws {
    try await TempFiles.withTempFile { url in
        let folder = url.deletingLastPathComponent().appendingPathComponent("shared-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let memory = try await Memory(at: url) { $0.enableVectorSearch = false }
        try await memory.startSharing(in: folder, as: "Travel")
        let seat = try await memory.learn("Prefers an aisle seat")
        try await memory.share(seat)
        for fact in try await memory.sharedFacts() {
            print("\(fact.appName): \(fact.text)")
        }
        #expect(try await memory.sharingOverview()?.sharedIDs == [seat])
        #expect(try await memory.sharedFacts().isEmpty)
        try await memory.close()
    }
}

@Test
func docsPasteSyncIsOffUnlessTurnedOn() async throws {
    #expect(Memory.Config.default.sync == Memory.SyncDestination.off)
    try await TempFiles.withTempFile { url in
        let memory = try await Memory(at: url) { $0.enableVectorSearch = false }
        #expect(await memory.syncStatus == Memory.SyncStatus.off)
        for await status in await memory.syncStatusUpdates() { #expect(status == .off) }
        try await memory.syncNow()
        try await memory.close()
    }
}
