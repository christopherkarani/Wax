import Foundation
import Testing
@testable import Wax
import WaxTestSupport

@Test
func memoryCustomEmbeddingIsActiveImmediately() async throws {
    try await TempFiles.withTempFile { url in
        let provider = DeterministicTextEmbedder()
        let memory = try await Memory(
            at: url,
            config: .init(embedding: .custom(provider))
        )
        let stats = await memory.stats()
        #expect(stats.embeddingStatus == .active(provider.identity))
        #expect(stats.queryEmbedderConfigured)
        #expect(stats.embedderIdentity?.model == "DeterministicText")
        try await memory.close()
    }
}

@Test
func memoryDisabledVectorSearchReportsDisabledStatus() async throws {
    try await TempFiles.withTempFile { url in
        let memory = try await Memory(
            at: url,
            config: .init(enableVectorSearch: false, requireOnDeviceProviders: false)
        )
        let stats = await memory.stats()
        #expect(stats.embeddingStatus == .disabled)
        #expect(!stats.queryEmbedderConfigured)
        #expect(!stats.vectorSearchEnabled)
        try await memory.close()
    }
}

@Test
func memoryAutomaticOpensWhileLoadingThenLiveAttaches() async throws {
    try await TempFiles.withTempFile { url in
        let gate = Gate()
        let readiness = EmbeddingReadiness()
        let options = BuiltInEmbeddingProviderOptions.default
        let key = BuiltInEmbeddingCompiler.loadKey(.miniLM, options: options)
        let factory: @Sendable () async throws -> any EmbeddingProvider = {
            await gate.wait()
            return DeterministicTextEmbedder()
        }
        let readinessSession = try await readiness.open(
            .automatic(
                key: key,
                waitTimeout: options.tuning.timeoutDuration,
                factory: factory
            )
        )
        let memory = try await Memory(
            at: url,
            config: .init(requireOnDeviceProviders: false, embedding: .automatic),
            readiness: readiness
        ) {
            try await factory()
        }

        let loading = await memory.stats()
        #expect(loading.embeddingStatus == .loading)
        #expect(!loading.queryEmbedderConfigured)
        #expect(loading.vectorSearchEnabled)

        await gate.open()
        let compileResult = await readinessSession.waitUntilCompileFinished()
        guard case .success = compileResult else {
            try await memory.close()
            Issue.record("expected automatic compile to succeed after gate open, got \(compileResult)")
            return
        }
        try await waitForEmbeddingReady(memory, timeout: .seconds(10))

        try await memory.remember("live attach should embed this needle")
        try await memory.flush()
        let results = try await memory.recall(
            "needle",
            options: .init(limit: 1, mode: .vectorOnly)
        )
        #expect(results.items.first?.text.contains("needle") == true)
        #expect(results.diagnostics?.queryEmbeddingState == .available)

        try await memory.close()
    }
}

@Test
func memoryBuiltInTimeoutThrowsPublicTimedOutError() async {
    await #expect(throws: BuiltInEmbeddingProviderError.timedOut(.miniLM)) {
        try await TempFiles.withTempFile { url in
            let gate = Gate()
            let readiness = EmbeddingReadiness()
            defer { Task { await gate.open() } }
            _ = try await Memory(
                at: url,
                config: .init(
                    requireOnDeviceProviders: false,
                    embedding: .builtIn(
                        .miniLM,
                        BuiltInEmbeddingProviderOptions(timeoutSeconds: 0.04)
                    )
                ),
                readiness: readiness
            ) {
                await gate.wait()
                return DeterministicTextEmbedder()
            }
        }
    }
}

@Test
func memoryBuiltInThrowsWhenLoadFails() async {
    await #expect(throws: TestReadinessError.boom) {
        try await TempFiles.withTempFile { url in
            let readiness = EmbeddingReadiness()
            _ = try await Memory(
                at: url,
                config: .init(requireOnDeviceProviders: false, embedding: .builtIn(.miniLM)),
                readiness: readiness
            ) {
                throw TestReadinessError.boom
            }
        }
    }
}

@Test
func memoryUnavailableKeepsIndexAndThrowsVectorOnly() async throws {
    try await TempFiles.withTempFile { url in
        let provider = DeterministicTextEmbedder()
        do {
            let seeded = try await Memory(
                at: url,
                config: .init(requireOnDeviceProviders: false, embedding: .custom(provider))
            )
            try await seeded.remember("index remains when the next process has no provider")
            try await seeded.flush()
            try await seeded.close()
        }

        let readiness = EmbeddingReadiness()
        let memory = try await Memory(
            at: url,
            config: .init(requireOnDeviceProviders: false, embedding: .automatic),
            readiness: readiness
        ) {
            throw TestReadinessError.boom
        }
        try await waitForEmbeddingUnavailable(memory)

        let stats = await memory.stats()
        #expect(stats.vectorSearchEnabled)
        #expect(!stats.queryEmbedderConfigured)
        guard case .unavailable = stats.embeddingStatus else {
            Issue.record("expected unavailable, got \(stats.embeddingStatus)")
            return
        }

        let hybrid = try await memory.recall("index remains", options: .init(mode: .hybrid()))
        #expect(hybrid.diagnostics?.effectiveMode == .textOnly)
        #expect(hybrid.diagnostics?.queryEmbeddingState == .noEmbedder)

        do {
            _ = try await memory.recall("index remains", options: .init(mode: .vectorOnly))
            Issue.record("vectorOnly must throw when the embedder is unavailable")
        } catch let error as WaxError {
            guard case .missingEmbedder = error else {
                Issue.record("expected WaxError.missingEmbedder, got \(error)")
                return
            }
        }

        try await memory.close()
    }
}

@Test
func memorySaveDuringLoadingBecomesDegradedAfterAttach() async throws {
    try await TempFiles.withTempFile { url in
        let gate = Gate()
        let readiness = EmbeddingReadiness()
        let options = BuiltInEmbeddingProviderOptions.default
        let key = BuiltInEmbeddingCompiler.loadKey(.miniLM, options: options)
        let factory: @Sendable () async throws -> any EmbeddingProvider = {
            await gate.wait()
            return DeterministicTextEmbedder()
        }
        let readinessSession = try await readiness.open(
            .automatic(
                key: key,
                waitTimeout: options.tuning.timeoutDuration,
                factory: factory
            )
        )
        let memory = try await Memory(
            at: url,
            config: .init(requireOnDeviceProviders: false, embedding: .automatic),
            readiness: readiness
        ) {
            try await factory()
        }

        try await memory.remember("saved before the provider attached")
        await gate.open()
        let compileResult = await readinessSession.waitUntilCompileFinished()
        guard case .success = compileResult else {
            try await memory.close()
            Issue.record("expected automatic compile to succeed after save, got \(compileResult)")
            return
        }
        try await waitForEmbeddingReady(memory, allowDegraded: true, timeout: .seconds(10))

        let stats = await memory.stats()
        guard case .degraded = stats.embeddingStatus else {
            Issue.record("expected degraded, got \(stats.embeddingStatus)")
            return
        }
        #expect(stats.queryEmbedderConfigured)

        try await memory.close()
    }
}

@Test
func memoryReopenWithIndexAndTextOnlyFramesIsDegraded() async throws {
    try await TempFiles.withTempFile { url in
        let provider = DeterministicTextEmbedder()
        do {
            let seeded = try await Memory(
                at: url,
                config: .init(requireOnDeviceProviders: false, embedding: .custom(provider))
            )
            try await seeded.remember("embedded first")
            try await seeded.flush()
            try await seeded.close()
        }

        let gate = Gate()
        let readiness = EmbeddingReadiness()
        do {
            let loading = try await Memory(
                at: url,
                config: .init(requireOnDeviceProviders: false, embedding: .automatic),
                readiness: readiness
            ) {
                await gate.wait()
                return DeterministicTextEmbedder()
            }
            try await loading.remember("text only after the index already existed")
            try await loading.flush()
            try await loading.close()
            await gate.open()
        }

        let reopened = try await Memory(
            at: url,
            config: .init(requireOnDeviceProviders: false, embedding: .custom(provider))
        )
        let stats = await reopened.stats()
        guard case .degraded = stats.embeddingStatus else {
            Issue.record("expected degraded on reopen, got \(stats.embeddingStatus)")
            try await reopened.close()
            return
        }
        #expect(stats.queryEmbedderConfigured)
        try await reopened.close()
    }
}

@Test
func memoryAutomaticWaitTimeoutThenLiveAttaches() async throws {
    try await TempFiles.withTempFile { url in
        let gate = Gate()
        let readiness = EmbeddingReadiness()
        var config = OrchestratorConfig.default
        config.requireOnDeviceProviders = false
        let options = BuiltInEmbeddingProviderOptions(timeoutSeconds: 0.04)
        let key = BuiltInEmbeddingCompiler.loadKey(.miniLM, options: options)
        let factory: @Sendable () async throws -> any EmbeddingProvider = {
            await gate.wait()
            return DeterministicTextEmbedder()
        }
        let readinessSession = try await readiness.open(
            .automatic(
                key: key,
                waitTimeout: options.tuning.timeoutDuration,
                factory: factory
            )
        )
        let orchestrator = try await EmbeddingReadinessBinding.openOrchestrator(
            at: url,
            config: config,
            request: .automatic(.miniLM, options),
            readiness: readiness,
            factoryOverride: factory
        )

        let timedOut = await readinessSession.waitUntilSettled()
        guard case .unavailable = timedOut else {
            try await orchestrator.close()
            Issue.record("expected automatic readiness timeout, got \(timedOut)")
            return
        }

        await gate.open()
        let compileResult = await readinessSession.waitUntilCompileFinished()
        guard case .success = compileResult else {
            try await orchestrator.close()
            Issue.record("expected automatic compile to succeed after timeout, got \(compileResult)")
            return
        }

        try await orchestrator.waitUntilReadyForRemember()
        let attached = await orchestrator.runtimeStats().embeddingStatus
        guard case .active = attached else {
            try await orchestrator.close()
            Issue.record("expected live-attach after automatic wait timeout, got \(attached)")
            return
        }
        try await orchestrator.close()
    }
}

@Test
func memoryAutomaticAllowsMultiChunkSaveWhileLoading() async throws {
    try await TempFiles.withTempFile { url in
        let gate = Gate()
        let readiness = EmbeddingReadiness()
        var config = OrchestratorConfig.default
        config.chunking = .tokenCount(targetTokens: 8, overlapTokens: 0)
        config.requireOnDeviceProviders = false
        let options = BuiltInEmbeddingProviderOptions.default
        let key = BuiltInEmbeddingCompiler.loadKey(.miniLM, options: options)
        let factory: @Sendable () async throws -> any EmbeddingProvider = {
            await gate.wait()
            return DeterministicTextEmbedder()
        }
        let readinessSession = try await readiness.open(
            .automatic(
                key: key,
                waitTimeout: options.tuning.timeoutDuration,
                factory: factory
            )
        )
        let orchestrator = try await EmbeddingReadinessBinding.openOrchestrator(
            at: url,
            config: config,
            request: .automatic(.miniLM, options),
            readiness: readiness,
            factoryOverride: factory
        )

        let longText = Array(
            repeating: "Swift concurrency uses actors and structured tasks.",
            count: 20
        ).joined(separator: " ")
        try await orchestrator.remember(longText)
        try await orchestrator.flush()

        let mid = await orchestrator.runtimeStats()
        #expect(mid.embeddingStatus == .loading)
        #expect(mid.frameCount > 2)

        await gate.open()
        let compileResult = await readinessSession.waitUntilCompileFinished()
        guard case .success = compileResult else {
            try await orchestrator.close()
            Issue.record("expected automatic compile to succeed after gate open, got \(compileResult)")
            return
        }

        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if case .degraded = await orchestrator.runtimeStats().embeddingStatus {
                try await orchestrator.close()
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("expected degraded after multi-chunk save during loading")
        try await orchestrator.close()
    }
}

@Test
func memorySearchKeepsLoadingSnapshotForTheWholeCall() async throws {
    try await TempFiles.withTempFile { url in
        let gate = Gate()
        let readiness = EmbeddingReadiness()
        let memory = try await Memory(
            at: url,
            config: .init(requireOnDeviceProviders: false, embedding: .automatic),
            readiness: readiness
        ) {
            await gate.wait()
            return DeterministicTextEmbedder()
        }
        try await memory.remember("snapshot query should stay text for this call")
        await memory.setSearchSnapshotHoldForTesting(.milliseconds(150))

        async let search = memory.recall("snapshot", options: .init(mode: .hybrid()))
        await gate.open()
        let results = try await search
        #expect(results.diagnostics?.effectiveMode == .textOnly)
        #expect(results.diagnostics?.queryEmbeddingState == .noEmbedder)

        try await waitForEmbeddingReady(memory, allowDegraded: true)
        await memory.setSearchSnapshotHoldForTesting(nil)
        let later = try await memory.recall("snapshot", options: .init(mode: .hybrid()))
        #expect(later.diagnostics?.queryEmbeddingState == .available)

        try await memory.close()
    }
}

@Test
func waitUntilReadyForRememberAttachesThenRememberHasVector() async throws {
    try await TempFiles.withTempFile { url in
        let gate = Gate()
        let readiness = EmbeddingReadiness()
        var config = OrchestratorConfig.default
        config.requireOnDeviceProviders = false
        let orchestrator = try await EmbeddingReadinessBinding.openOrchestrator(
            at: url,
            config: config,
            request: .automatic(.miniLM, .default),
            readiness: readiness
        ) {
            await gate.wait()
            return DeterministicTextEmbedder()
        }
        #expect(await orchestrator.runtimeStats().embeddingStatus == .loading)

        async let wait: Void = orchestrator.waitUntilReadyForRemember()
        try await Task.sleep(for: .milliseconds(40))
        #expect(await orchestrator.runtimeStats().embeddingStatus == .loading)

        await gate.open()
        try await wait

        switch await orchestrator.runtimeStats().embeddingStatus {
        case .active, .degraded:
            break
        case let status:
            Issue.record("expected ready status after wait, got \(status)")
        }

        try await orchestrator.remember("corpus ingest needle should carry a vector")
        try await orchestrator.flush()
        let stats = await orchestrator.runtimeStats()
        guard case .active = stats.embeddingStatus else {
            Issue.record("remember after wait must not write text-only; got \(stats.embeddingStatus)")
            try await orchestrator.close()
            return
        }
        #expect(stats.queryEmbedderConfigured)
        #expect(stats.queryEmbedderReady)

        let hits = try await orchestrator.search(
            query: "needle",
            mode: .vectorOnly,
            topK: 1
        )
        #expect(hits.first?.previewText?.contains("needle") == true)
        try await orchestrator.close()
    }
}

@Test
func waitUntilReadyForRememberThrowsWhenCompileFails() async throws {
    try await TempFiles.withTempFile { url in
        let readiness = EmbeddingReadiness()
        var config = OrchestratorConfig.default
        config.requireOnDeviceProviders = false
        let orchestrator = try await EmbeddingReadinessBinding.openOrchestrator(
            at: url,
            config: config,
            request: .automatic(.miniLM, .default),
            readiness: readiness
        ) {
            throw TestReadinessError.boom
        }
        do {
            try await orchestrator.waitUntilReadyForRemember()
            Issue.record("waitUntilReadyForRemember must throw when compile fails")
        } catch let error as WaxError {
            guard case .io = error else {
                Issue.record("expected WaxError.io from compile failure, got \(error)")
                try await orchestrator.close()
                return
            }
        }
        try await orchestrator.close()
    }
}

@Test
func waitUntilReadyForRememberThrowsAfterCompileAlreadyMarkedUnavailable() async throws {
    try await TempFiles.withTempFile { url in
        let readiness = EmbeddingReadiness()
        var config = OrchestratorConfig.default
        config.requireOnDeviceProviders = false
        let orchestrator = try await EmbeddingReadinessBinding.openOrchestrator(
            at: url,
            config: config,
            request: .automatic(.miniLM, .default),
            readiness: readiness
        ) {
            throw TestReadinessError.boom
        }

        let settleDeadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < settleDeadline {
            if case .unavailable = await orchestrator.runtimeStats().embeddingStatus {
                break
            }
            await Task.yield()
        }
        guard case .unavailable = await orchestrator.runtimeStats().embeddingStatus else {
            Issue.record("expected unavailable after compile failure before waiting to remember")
            try await orchestrator.close()
            return
        }
        await Task.yield()

        let waitTask = Task {
            try await orchestrator.waitUntilReadyForRemember()
        }
        let outcome = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                _ = await waitTask.result
                return true
            }
            group.addTask {
                try? await Task.sleep(for: .milliseconds(400))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        guard outcome else {
            waitTask.cancel()
            Issue.record("waitUntilReadyForRemember stalled after compile failure already marked unavailable")
            try await orchestrator.close()
            return
        }

        do {
            try await waitTask.value
            Issue.record("waitUntilReadyForRemember must throw when compile already failed")
        } catch let error as WaxError {
            guard case .io = error else {
                Issue.record("expected WaxError.io from compile failure, got \(error)")
                try await orchestrator.close()
                return
            }
        }
        try await orchestrator.close()
    }
}

@Test
func framesWithoutVectorsCountsUnembeddedSourceFramesNotChunks() async throws {
    try await TempFiles.withTempFile { url in
        let provider = DeterministicTextEmbedder()
        let staleText = "this source frame has a vector before deletion"
        let currentText = "this live source frame still needs a vector"

        do {
            let seeded = try await Memory(
                at: url,
                config: .init(
                    requireOnDeviceProviders: false,
                    embedding: .custom(provider)
                )
            )
            try await seeded.remember(staleText)
            try await seeded.flush()
            try await seeded.close()
        }

        do {
            let textOnly = try await Memory(
                at: url,
                config: .init(
                    enableVectorSearch: false,
                    requireOnDeviceProviders: false
                )
            )
            let staleResults = try await textOnly.recall(
                staleText,
                options: .init(limit: 1, mode: .textOnly)
            )
            guard let staleFrameId = staleResults.items.first?.frameId else {
                Issue.record("setup: expected the vectorized source frame to be searchable")
                try await textOnly.close()
                return
            }
            try await textOnly.delete(frameID: staleFrameId)
            try await textOnly.remember(currentText)
            try await textOnly.flush()
            try await textOnly.close()
        }

        let reopened = try await Memory(
            at: url,
            config: .init(
                requireOnDeviceProviders: false,
                embedding: .custom(provider)
            )
        )
        let stats = await reopened.stats()
        #expect(stats.framesWithoutVectors == 1)
        guard case .degraded = stats.embeddingStatus else {
            Issue.record("expected degraded coverage for the live source without a vector, got \(stats.embeddingStatus)")
            try await reopened.close()
            return
        }
        try await reopened.close()
    }
}

@Test
func memoryAutomaticUnavailableSavesTextOnly() async throws {
    try await TempFiles.withTempFile { url in
        let readiness = EmbeddingReadiness()
        let memory = try await Memory(
            at: url,
            config: .init(requireOnDeviceProviders: false, embedding: .automatic),
            readiness: readiness
        ) {
            throw TestReadinessError.boom
        }
        try await waitForEmbeddingUnavailable(memory)

        try await memory.remember("hello from a store whose provider failed to load")
        let results = try await memory.recall(
            "hello from a store whose provider failed to load",
            options: .init(limit: 1, mode: .textOnly)
        )
        #expect(results.items.first?.text == "hello from a store whose provider failed to load")

        try await memory.flush()
        let stats = await memory.stats()
        #expect(stats.framesWithoutVectors == 1, "\(stats)")
        guard case .unavailable = stats.embeddingStatus else {
            Issue.record("expected unavailable, got \(stats.embeddingStatus)")
            try await memory.close()
            return
        }
        try await memory.close()
    }
}

@Test
func memoryResavingSameTextWhileLoadingReturnsTheSameDocument() async throws {
    try await TempFiles.withTempFile { url in
        let gate = Gate()
        let readiness = EmbeddingReadiness()
        let memory = try await Memory(
            at: url,
            config: .init(requireOnDeviceProviders: false, embedding: .automatic),
            readiness: readiness
        ) {
            await gate.wait()
            return DeterministicTextEmbedder()
        }
        #expect(await memory.stats().embeddingStatus == .loading)

        let first = try await memory.save("note")
        let second = try await memory.save("note")
        #expect(second == first)
        #expect(await memory.stats().embeddingStatus == .loading)

        await gate.open()
        try await memory.close()
    }
}

@Test
func orchestratorUnavailableWithoutAutomaticSourceStillThrowsMissingEmbedder() async throws {
    try await TempFiles.withTempFile { url in
        let orchestrator = try await MemoryOrchestrator(
            at: url,
            config: TestHelpers.defaultMemoryConfig(vector: true),
            embedder: nil,
            initialEmbeddingStatus: .unavailable(reason: "provider requested by name failed")
        )
        do {
            try await orchestrator.remember("needs the provider the caller asked for")
            Issue.record("save must throw when a named provider is unavailable")
        } catch WaxError.missingEmbedder {}
        try await orchestrator.close()
    }
}

private enum TestReadinessError: Error {
    case boom
}

private func waitForEmbeddingReady(
    _ memory: Memory,
    allowDegraded: Bool = false,
    timeout: Duration = .seconds(2)
) async throws {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        let stats = await memory.stats()
        switch stats.embeddingStatus {
        case .active:
            return
        case .degraded where allowDegraded:
            return
        case .unavailable(let reason):
            throw TestWaitError.unavailable(reason)
        default:
            try await Task.sleep(for: .milliseconds(20))
        }
    }
    throw TestWaitError.timedOut
}

private func waitForEmbeddingUnavailable(
    _ memory: Memory,
    timeout: Duration = .seconds(2)
) async throws {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if case .unavailable = await memory.stats().embeddingStatus {
            return
        }
        try await Task.sleep(for: .milliseconds(20))
    }
    throw TestWaitError.timedOut
}

private enum TestWaitError: Error {
    case timedOut
    case unavailable(String)
}

private actor Gate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        opened = true
        for waiter in waiters {
            waiter.resume()
        }
        waiters.removeAll()
    }
}
