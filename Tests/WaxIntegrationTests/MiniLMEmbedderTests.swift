import Foundation
import Testing

#if canImport(WaxVectorSearchMiniLM) && canImport(CoreML)
import CoreML
import WaxBertTokenizer
import WaxVectorSearchMiniLM

@available(macOS 15.0, iOS 18.0, *)
private struct StubMiniLMModel: MiniLMEmbeddingModel {
    let single: [Float]?
    let batch: [[Float]]?
    var error: Error?
    let computeUnits: MLComputeUnits = .cpuOnly

    func encode(sentence: String) async throws -> [Float]? {
        if let error { throw error }
        return single
    }

    func encode(batch sentences: [String], reuseBuffers: inout BatchInputBuffers?) async throws -> [[Float]]? {
        if let error { throw error }
        return batch
    }
}

private struct StubMiniLMError: Error {}

@available(macOS 15.0, iOS 18.0, *)
@Test
func miniLMEmbedderNormalizesDirectOutputs() async throws {
    var vector = Array(repeating: Float(0), count: 384)
    vector[0] = 3
    vector[1] = 4
    let embedder = MiniLMEmbedder(model: StubMiniLMModel(single: vector, batch: nil, error: nil), batchSize: 1)

    let embedded = try await embedder.embed("hello world")

    #expect(abs(embedded[0] - 0.6) < 0.000_001)
    #expect(abs(embedded[1] - 0.8) < 0.000_001)
    #expect(abs(l2Norm(embedded) - 1) < 0.000_001)
}

@available(macOS 15.0, iOS 18.0, *)
@Test
func miniLMEmbedderRejectsZeroMagnitudeOutputs() async throws {
    let vector = Array(repeating: Float(0), count: 384)
    let embedder = MiniLMEmbedder(model: StubMiniLMModel(single: vector, batch: nil, error: nil), batchSize: 1)

    await #expect(throws: (any Error).self) {
        _ = try await embedder.embed("hello world")
    }
}

@available(macOS 15.0, iOS 18.0, *)
@Test
func miniLMEmbedderRejectsNonFiniteDirectOutputs() async throws {
    var vector = Array(repeating: Float(0), count: 384)
    vector[0] = .nan
    let embedder = MiniLMEmbedder(model: StubMiniLMModel(single: vector, batch: nil, error: nil), batchSize: 1)

    await #expect(throws: (any Error).self) {
        _ = try await embedder.embed("hello world")
    }
}

@available(macOS 15.0, iOS 18.0, *)
@Test
func miniLMEmbedderRejectsNonFiniteBatchOutputs() async throws {
    var finite = Array(repeating: Float(0), count: 384)
    finite[0] = 5
    var nonFinite = Array(repeating: Float(0), count: 384)
    nonFinite[0] = .infinity
    let embedder = MiniLMEmbedder(
        model: StubMiniLMModel(single: nil, batch: [finite, nonFinite], error: nil),
        batchSize: 2
    )

    await #expect(throws: (any Error).self) {
        _ = try await embedder.embed(batch: ["finite", "bad"])
    }
}

@available(macOS 15.0, iOS 18.0, *)
@Test
func miniLMEmbedderPropagatesModelPredictionErrors() async throws {
    let embedder = MiniLMEmbedder(
        model: StubMiniLMModel(single: nil, batch: nil, error: StubMiniLMError()),
        batchSize: 1
    )

    await #expect(throws: StubMiniLMError.self) {
        _ = try await embedder.embed("hello world")
    }
}

@available(macOS 15.0, iOS 18.0, *)
@Test(.disabled(
    if: ProcessInfo.processInfo.environment["WAX_TEST_MINILM"] != "1",
    "Set WAX_TEST_MINILM=1 to run MiniLM embedder inference tests"
))
func miniLMEmbedderProducesExpectedDimensions() async throws {
    let embedder = try MiniLMEmbedder()
    let vector = try await embedder.embed("hello world")
    #expect(vector.count == embedder.dimensions)
}

@available(macOS 15.0, iOS 18.0, *)
@Test(.disabled(
    if: ProcessInfo.processInfo.environment["WAX_TEST_MINILM"] != "1",
    "Set WAX_TEST_MINILM=1 to run MiniLM embedder inference tests"
))
func miniLMEmbedderBatchMatchesSingle() async throws {
    let embedder = try MiniLMEmbedder()
    let texts = ["hello world", "wax is fast"]
    let singleA = try await embedder.embed(texts[0])
    let singleB = try await embedder.embed(texts[1])
    let batch = try await embedder.embed(batch: texts)

    #expect(batch.count == texts.count)
    #expect(batch[0].count == embedder.dimensions)
    #expect(batch[1].count == embedder.dimensions)
    assertVectorsClose(batch[0], singleA, tolerance: 1e-4)
    assertVectorsClose(batch[1], singleB, tolerance: 1e-4)
}

@available(macOS 15.0, iOS 18.0, *)
@Test(.disabled(
    if: ProcessInfo.processInfo.environment["WAX_TEST_MINILM"] != "1",
    "Set WAX_TEST_MINILM=1 to run MiniLM embedder inference tests"
))
func miniLMEmbedderConfigurableBatchSizeWorks() async throws {
    let config = MiniLMEmbedder.Config(batchSize: 4)
    let embedder = try MiniLMEmbedder(config: config)
    let texts = ["a", "b", "c", "d", "e"]
    let batch = try await embedder.embed(batch: texts)
    #expect(batch.count == texts.count)
    for vector in batch {
        #expect(vector.count == embedder.dimensions)
    }
}

@available(macOS 15.0, iOS 18.0, *)
@Test(.disabled(
    if: ProcessInfo.processInfo.environment["WAX_TEST_MINILM"] != "1",
    "Set WAX_TEST_MINILM=1 to run MiniLM embedder inference tests"
))
func miniLMEmbedderPrewarmDoesNotThrow() async throws {
    let embedder = try MiniLMEmbedder()
    try await embedder.prewarm()
}

/// Concurrent batch embedding keeps the prediction queue busy back to back. Before the
/// queue drained its autorelease pool per work item, CoreML outputs piled up (~17 MB per
/// 1,000 embeds) until IOSurface allocation failed and CoreML raised an uncaught NSException.
/// Tokenizing on Swift concurrency threads, which drain only when they park, is wrapped in
/// a pool for the same reason. The test prints each half's growth so a failure says which.
///
/// It measures the whole process's footprint, so other tests running in the same process
/// count against it. The gate skips it from the parallel MiniLM run and runs it alone
/// (`production_readiness_gates.sh`, `MINILM_FOOTPRINT_TEST`).
@available(macOS 15.0, iOS 18.0, *)
@Test(.disabled(
    if: ProcessInfo.processInfo.environment["WAX_TEST_MINILM"] != "1",
    "Set WAX_TEST_MINILM=1 to run MiniLM embedder inference tests"
))
func miniLMEmbedderMemoryStaysFlatUnderConcurrentBatches() async throws {
    let embedder = try MiniLMEmbedder()
    let text = String(repeating: "the user moved to a new apartment near the river and adopted a cat. ", count: 20)
    func embedRounds(_ rounds: Int) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for worker in 0..<4 {
                group.addTask {
                    for round in 0..<rounds {
                        let batch = (0..<32).map { "\(worker)-\(round)-\($0) \(text)" }
                        _ = try await embedder.embed(batch: batch)
                    }
                }
            }
            try await group.waitForAll()
        }
    }

    let tokenizer = try await tokenizerOnlyFootprintGrowth(text: text)
    try await embedRounds(4) // warm up: 512 embeds
    let start = settledFootprintMB()
    let firstPeak = try await peakFootprintMB { try await embedRounds(6) }
    let middle = settledFootprintMB()
    let secondPeak = try await peakFootprintMB { try await embedRounds(6) } // 1,536 embeds in all
    let end = settledFootprintMB()

    // A leak grows both halves alike. A one-off high-water mark shows up in the first half only.
    // Peak minus settled is garbage that was freed only once the work stopped.
    let report = String(
        format: "MiniLM footprint: start %.1f MB; embeds 1-768 +%.1f MB settled (peak +%.1f); "
            + "embeds 769-1,536 +%.1f MB settled (peak +%.1f); "
            + "tokenizer alone without a pool, 768 calls: +%.1f MB settled (peak +%.1f)",
        start, middle - start, firstPeak - start, end - middle, secondPeak - middle,
        tokenizer.settled, tokenizer.peak
    )
    print(report)
    #expect(end - start < 10, "\(report)")
}

/// Diagnostic only: tokenizes like `MiniLMEmbeddings.encode(sentence:)` did before it used an
/// autorelease pool, one call per Swift concurrency job, and returns the footprint growth. It
/// shows whether tokenization on those threads accumulates autoreleased objects.
@available(macOS 15.0, iOS 18.0, *)
private func tokenizerOnlyFootprintGrowth(text: String) async throws -> (settled: Double, peak: Double) {
    let tokenizer = try BertTokenizer()
    func tokenizeRounds(_ rounds: Int) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for worker in 0..<4 {
                group.addTask {
                    for round in 0..<rounds {
                        for index in 0..<32 {
                            _ = try tokenizer.buildBatchInputs(
                                sentences: ["\(worker)-\(round)-\(index) \(text)"],
                                maxSequenceLength: 256,
                                sequenceLengthBuckets: [32, 64, 128, 256]
                            )
                            await Task.yield()
                        }
                    }
                }
            }
            try await group.waitForAll()
        }
    }
    try await tokenizeRounds(1)
    let before = settledFootprintMB()
    let peak = try await peakFootprintMB { try await tokenizeRounds(6) }
    return (settledFootprintMB() - before, peak - before)
}

/// Footprint after asking malloc to return free pages, so freed-but-cached memory is not
/// counted as growth. Live allocations, which is what a leak is, still count.
private func settledFootprintMB() -> Double {
    _ = malloc_zone_pressure_relief(nil, 0)
    return physicalFootprintMB()
}

/// The highest footprint seen while `body` runs, sampled every 200 ms.
private func peakFootprintMB(_ body: () async throws -> Void) async throws -> Double {
    let peak = PeakFootprint()
    peak.record()
    let sampler = Task.detached {
        while !Task.isCancelled {
            peak.record()
            try? await Task.sleep(for: .milliseconds(200))
        }
    }
    defer { sampler.cancel() }
    try await body()
    peak.record()
    return peak.value
}

private final class PeakFootprint: @unchecked Sendable {
    private let lock = NSLock()
    private var peak = 0.0

    func record() {
        let sample = physicalFootprintMB()
        lock.lock()
        peak = max(peak, sample)
        lock.unlock()
    }

    var value: Double {
        lock.lock()
        defer { lock.unlock() }
        return peak
    }
}

private func physicalFootprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    precondition(result == KERN_SUCCESS, "task_info failed: \(result)")
    return Double(info.phys_footprint) / 1_048_576
}

private func assertVectorsClose(_ lhs: [Float], _ rhs: [Float], tolerance: Float) {
    #expect(lhs.count == rhs.count)
    for (l, r) in zip(lhs, rhs) {
        #expect(abs(l - r) <= tolerance)
    }
}

private func l2Norm(_ vector: [Float]) -> Float {
    sqrt(vector.reduce(Float(0)) { $0 + $1 * $1 })
}
#endif
