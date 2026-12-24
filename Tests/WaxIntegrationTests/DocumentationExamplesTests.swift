import Foundation
import Testing
import Wax

/// Keeps website / DocC copy-paste samples honest against the public `Memory` API.
enum DocumentationPaths {
    static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    static var websiteDocs: URL {
        repoRoot.appendingPathComponent("Resources/website/docs")
    }

    static var doccArticles: URL {
        repoRoot.appendingPathComponent("Sources/Wax/Wax.docc/Articles")
    }

    /// The Wax version an install snippet pins. Snippets name a published version, so while a
    /// release is being prepared they trail `WaxReleaseInfo.version`.
    static func pinnedWaxVersion(in text: String) -> String? {
        text.firstMatch(of: /Wax\.git", from: "([0-9]+\.[0-9]+\.[0-9]+)"/).map { String($0.output.1) }
    }
}

@Test
func websiteIOSDocsDoNotAdvertisePackageOnlyOrchestrator() throws {
    let iosDir = DocumentationPaths.websiteDocs.appendingPathComponent("ios")
    let files = try FileManager.default.contentsOfDirectory(
        at: iosDir,
        includingPropertiesForKeys: nil
    )
    #expect(!files.isEmpty)

    for file in files where file.pathExtension == "md" {
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(
            !text.contains("MemoryOrchestrator"),
            "\(file.lastPathComponent) must not teach MemoryOrchestrator to app developers"
        )
        #expect(
            !text.contains("await memory.foundationModelsSession"),
            "\(file.lastPathComponent): foundationModelsSession is synchronous"
        )
        #expect(
            !text.contains("await memory.foundationModelsTools"),
            "\(file.lastPathComponent): foundationModelsTools is synchronous"
        )
    }

    let intro = try String(
        contentsOf: DocumentationPaths.websiteDocs.appendingPathComponent("intro.md"),
        encoding: .utf8
    )
    #expect(intro.contains("`Memory`"))
    #expect(intro.contains("Foundation Models"))
}

@Test
func websiteGettingStartedUsesPublicMemoryQuickStart() throws {
    let path = DocumentationPaths.websiteDocs
        .appendingPathComponent("ios/getting-started.md")
    let text = try String(contentsOf: path, encoding: .utf8)

    #expect(text.contains("import Foundation\nimport Wax"))
    #expect(text.contains("let memory = try await Memory(at: url)"))
    #expect(text.contains("try await memory.remember("))
    #expect(text.contains("try await memory.recall("))
    #expect(text.contains("URL.documentsDirectory"))
    #expect(text.contains("https://github.com/christopherkarani/Wax.git"))
    #expect(!text.contains("branch: \"main\""))
    #expect(!text.contains("MemoryOrchestrator"))
    // The old names still compile, so only this keeps them out of the first sample people paste.
    #expect(!text.contains("memory.save("))
    #expect(!text.contains("memory.search("))
    #expect(!text.contains("recall(query:"))
}

@Test
func websiteStoreMaintenanceDocumentsCopyFirstOperatorContract() throws {
    let path = DocumentationPaths.websiteDocs
        .appendingPathComponent("core/store-maintenance.md")
    let text = try String(contentsOf: path, encoding: .utf8)

    #expect(text.contains("compact-store"))
    #expect(text.contains("embed-backfill"))
    #expect(text.contains("--direct-store"))
    #expect(text.contains("--output"))
    #expect(text.contains("--overwrite"))
    #expect(text.contains("source file unchanged"))
    #expect(text.contains("deep verification"))
    #expect(text.contains("advisory lock"))
    #expect(!text.contains("MemoryOrchestrator"))
}

@Test
func websiteFoundationModelsGuideMatchesPublicSessionAPI() throws {
    let path = DocumentationPaths.websiteDocs
        .appendingPathComponent("ios/foundation-models.md")
    let text = try String(contentsOf: path, encoding: .utf8)

    #expect(text.contains("import FoundationModels"))
    #expect(text.contains("memory.foundationModelsSession("))
    #expect(text.contains("FoundationModelsMemorySessionConfig"))
    #expect(text.contains("foundationModelsTools(kit:"))
    #expect(text.contains("WaxFoundationModelsAvailability"))
    #expect(text.contains("openFoundationModelsSession"))
    #expect(text.contains("respondDetailed"))
    #expect(text.contains("streamResponseAndCollect"))
    #expect(!text.contains("await memory.foundationModelsSession"))
    #expect(!text.contains("MemoryOrchestrator"))
}

@Test
func doccFoundationModelsDoesNotAwaitSynchronousSessionFactory() throws {
    let path = DocumentationPaths.doccArticles
        .appendingPathComponent("FoundationModels.md")
    let text = try String(contentsOf: path, encoding: .utf8)

    #expect(text.contains("let session = memory.foundationModelsSession("))
    #expect(!text.contains("await memory.foundationModelsSession"))
    #expect(!text.contains("await memory.foundationModelsTools"))
}

@Test
func documentationQuickStartSaveSearchRoundTrip() async throws {
    try await TempFiles.withTempFile { url in
        let memory = try await Memory(at: url) { config in
            config.enableVectorSearch = false
        }

        try await memory.remember("The user is building a habit tracker in SwiftUI.")
        try await memory.remember("Preferred theme: dark mode.")

        let results = try await memory.recall(
            "What is the user building?",
            options: .init(limit: 5, mode: .textOnly)
        )
        #expect(!results.items.isEmpty)
        let joined = results.items.map(\.text).joined(separator: "\n")
        #expect(joined.localizedCaseInsensitiveContains("habit tracker"))

        if let diagnostics = results.diagnostics {
            #expect({
                switch diagnostics.effectiveMode {
                case .textOnly, .hybrid: true
                case .vectorOnly: false
                }
            }())
        }

        try await memory.close()
    }
}

@Test
func documentationMemoryAPITextOnlyConfigOpens() async throws {
    try await TempFiles.withTempFile { url in
        let memory = try await Memory(at: url) { config in
            config.enableTextSearch = true
            config.enableVectorSearch = false
            config.ingestConcurrency = 1
            config.ingestBatchSize = 32
        }

        try await memory.remember(
            "Had coffee with Alice. She mentioned the Q4 roadmap.",
            metadata: ["source": "docs"]
        )
        let results = try await memory.recall(
            "Alice roadmap",
            options: .init(mode: .textOnly)
        )
        #expect(results.totalTokens >= 0)

        let stats = await memory.stats()
        #expect(stats.vectorSearchEnabled == false)

        try await memory.close()
    }
}
