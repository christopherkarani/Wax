import Foundation
import Wax

// wax-bench retrieve --input jobs.jsonl --output ranked.jsonl [options]
//
// Each input line is one retrieval job: a private haystack plus one query,
//   {"qid": "...", "query": "...", "docs": [{"id": "...", "text": "..."}]}
// or a haystack plus several queries that share it,
//   {"queries": [{"qid": "...", "query": "..."}], "docs": [...]}
// For each job, wax-bench creates a fresh store, saves every doc through the public
// `Memory` API, runs the searches, and writes one line per query with the ranked doc ids:
//   {"qid": "...", "ranked": ["doc-id", ...], "hits": [...], "ingest_ms": 0, "search_ms": 0, ...}
//
// Without `--mode`, searches are hybrid with the store's default text weight (0.4 for e5,
// 0.5 otherwise); `--mode hybrid` means exactly 0.5.
// Without `--rerank`, searches use `Memory`'s default reranking (the built-in cross-encoder on
// hybrid searches). `--rerank none` turns it off; `--rerank minilm` reranks every
// search with the built-in cross-encoder and these settings: `--rerank-candidates N`,
// `--rerank-fusion ce|rrf:<k>`, `--rerank-compute cpu|gpu|ane|all`.

struct Job: Decodable {
    struct Doc: Decodable {
        let id: String
        let text: String
        /// When the text was observed (`yyyy-MM-dd` or ISO 8601), saved as `wax.observed_at`.
        let observedAt: String?

        enum CodingKeys: String, CodingKey {
            case id, text
            case observedAt = "observed_at"
        }
    }

    struct Query: Decodable {
        let qid: String
        let query: String
    }

    let qid: String?
    let query: String?
    let queries: [Query]?
    let docs: [Doc]

    func resolvedQueries() throws -> [Query] {
        if let queries { return queries }
        guard let qid, let query else { throw BenchError.failed("job needs qid+query or queries") }
        return [Query(qid: qid, query: query)]
    }
}

struct Hit: Encodable {
    let id: String
    let score: Float
    let sources: [String]
    /// Reranker explanations ("rerank: score S, retrieval rank R"); omitted without reranking.
    let explanations: [String]?
    /// The hit's text as `Memory` returned it; only with `--emit-text`.
    let text: String?
}

struct JobResult: Encodable {
    let qid: String
    let ranked: [String]
    let hits: [Hit]
    let unmappedHits: Int
    let ingestMs: Double
    let searchMs: Double
    let effectiveMode: String
    let queryEmbedding: String
    let docCount: Int

    enum CodingKeys: String, CodingKey {
        case qid, ranked, hits
        case unmappedHits = "unmapped_hits"
        case ingestMs = "ingest_ms"
        case searchMs = "search_ms"
        case effectiveMode = "effective_mode"
        case queryEmbedding = "query_embedding"
        case docCount = "doc_count"
    }
}

struct Options {
    var input = ""
    var output = ""
    /// `nil` (no `--mode`) leaves the mode to the store: hybrid with its default text weight
    /// (0.4 for e5-small-v2, 0.5 otherwise). `--mode hybrid` is exactly `.hybrid()` (0.5).
    var mode: Memory.RetrievalMode?
    var topK = 50
    var embedder: BuiltInEmbeddingProvider = .miniLM
    /// Set by `--embedder http://...`: embed through scripts/embed_server.py instead.
    var embedderURL: URL?
    /// Set by `--embedder-similarity cosine|dot`; applies to the HTTP embedder only.
    var embedderSimilarity: VectorSimilarity = .cosine
    var concurrency = 4
    /// Set by `--rerank minilm`: rerank with the built-in cross-encoder.
    var reranker: BuiltInReranker?
    /// Set by `--rerank none`: no reranking. Unset keeps `Memory`'s default.
    var rerankDisabled = false
    var rerankOptions = RerankingOptions.default
    var rerankComputeUnit: BuiltInEmbeddingComputeUnit = .cpuOnly
    var storeDir = FileManager.default.temporaryDirectory.appendingPathComponent("wax-bench").path
    /// `--relative-dates on|off`: ``Memory/Config/resolvesRelativeDates`` (default on).
    var resolvesRelativeDates = true
    /// `--emit-text`: write each hit's text.
    var emitText = false
    /// `--expand prf:<n>:<weight>`: pseudo-relevance feedback. After the first search, search
    /// again with the query plus the text of each of the top `n` distinct docs, and fuse every
    /// ranking by reciprocal rank (k = `expandRRFK`), expansion rankings weighted by `weight`.
    var expand: (count: Int, weight: Double)?
    var expandRRFK = 10.0

    static func parse(_ args: ArraySlice<String>) throws -> Options {
        var options = Options()
        var iterator = args.makeIterator()
        func value(_ flag: String) throws -> String {
            guard let next = iterator.next() else { throw BenchError.usage("missing value for \(flag)") }
            return next
        }
        while let flag = iterator.next() {
            switch flag {
            case "--input": options.input = try value(flag)
            case "--output": options.output = try value(flag)
            case "--top-k": options.topK = Int(try value(flag)) ?? options.topK
            case "--concurrency": options.concurrency = max(1, Int(try value(flag)) ?? options.concurrency)
            case "--store-dir": options.storeDir = try value(flag)
            case "--emit-text": options.emitText = true
            case "--expand":
                let spec = try value(flag)
                let parts = spec.split(separator: ":")
                guard parts.count == 3, parts[0] == "prf", let count = Int(parts[1]), count > 0,
                      let weight = Double(parts[2]), weight > 0 else {
                    throw BenchError.usage("--expand must be prf:<n>:<weight>, e.g. prf:3:0.5")
                }
                options.expand = (count, weight)
            case "--expand-rrf-k":
                guard let k = Double(try value(flag)), k > 0 else {
                    throw BenchError.usage("--expand-rrf-k must be a positive number")
                }
                options.expandRRFK = k
            case "--relative-dates":
                switch try value(flag) {
                case "on": options.resolvesRelativeDates = true
                case "off": options.resolvesRelativeDates = false
                case let other: throw BenchError.usage("relative dates must be on or off, got \(other)")
                }
            case "--embedder":
                let raw = try value(flag)
                if raw.hasPrefix("http://") {
                    guard let url = URL(string: raw) else { throw BenchError.usage("bad embedder URL \(raw)") }
                    options.embedderURL = url
                    continue
                }
                guard let provider = BuiltInEmbeddingProvider(rawValue: raw) else {
                    throw BenchError.usage("unknown embedder \(raw); expected minilm, arctic, e5 or http://...")
                }
                options.embedder = provider
            case "--rerank":
                switch try value(flag) {
                case "minilm":
                    options.reranker = .msMarcoMiniLM
                    options.rerankDisabled = false
                case "none":
                    options.reranker = nil
                    options.rerankDisabled = true
                case let other: throw BenchError.usage("rerank must be minilm or none, got \(other)")
                }
            case "--rerank-candidates":
                let raw = try value(flag)
                guard let count = Int(raw) else { throw BenchError.usage("bad --rerank-candidates \(raw)") }
                options.rerankOptions.candidateCount = count
            case "--rerank-fusion":
                let raw = try value(flag)
                if raw == "ce" {
                    options.rerankOptions.fusion = .rerankerOrder
                } else if raw.hasPrefix("rrf:"), let k = Int(raw.dropFirst("rrf:".count)) {
                    options.rerankOptions.fusion = .reciprocalRank(k: k)
                } else {
                    throw BenchError.usage("rerank fusion must be ce or rrf:<k>, got \(raw)")
                }
            case "--rerank-compute":
                switch try value(flag) {
                case "cpu": options.rerankComputeUnit = .cpuOnly
                case "gpu": options.rerankComputeUnit = .cpuAndGPU
                case "ane": options.rerankComputeUnit = .cpuAndNeuralEngine
                case "all": options.rerankComputeUnit = .all
                case let other: throw BenchError.usage("rerank compute must be cpu, gpu, ane or all, got \(other)")
                }
            case "--embedder-similarity":
                switch try value(flag) {
                case "cosine": options.embedderSimilarity = .cosine
                case "dot": options.embedderSimilarity = .dotProduct
                case let other: throw BenchError.usage("embedder similarity must be cosine or dot, got \(other)")
                }
            case "--mode":
                switch try value(flag) {
                case "text": options.mode = .textOnly
                case "vector": options.mode = .vectorOnly
                case "hybrid": options.mode = .hybrid()
                case let other:
                    guard other.hasPrefix("hybrid:"), let alpha = Float(other.dropFirst("hybrid:".count)) else {
                        throw BenchError.usage("mode must be text, vector, hybrid or hybrid:<alpha>")
                    }
                    options.mode = .hybrid(alpha: alpha)
                }
            default:
                throw BenchError.usage("unknown flag \(flag)")
            }
        }
        guard !options.input.isEmpty, !options.output.isEmpty else {
            throw BenchError.usage("--input and --output are required")
        }
        guard options.embedderSimilarity == .cosine || options.embedderURL != nil else {
            throw BenchError.usage("--embedder-similarity dot needs --embedder http://...; built-in embedders are cosine")
        }
        return options
    }
}

enum BenchError: Error, CustomStringConvertible {
    case usage(String)
    case failed(String)

    var description: String {
        switch self {
        case .usage(let message): "usage error: \(message)"
        case .failed(let message): message
        }
    }
}

func elapsedMs(since start: ContinuousClock.Instant) -> Double {
    let duration = ContinuousClock.now - start
    let components = duration.components
    return Double(components.seconds) * 1_000 + Double(components.attoseconds) / 1e15
}

func runJob(
    _ job: Job,
    options: Options,
    embedder: any EmbeddingProvider,
    reranker: (any RerankingProvider)?
) async throws -> [JobResult] {
    let storeURL = URL(fileURLWithPath: options.storeDir)
        .appendingPathComponent("\(UUID().uuidString).wax")
    defer { try? FileManager.default.removeItem(at: storeURL) }

    var config = Memory.Config.default
    config.embedding = .custom(embedder)
    config.enableVectorSearch = options.mode != .some(.textOnly)
    config.resolvesRelativeDates = options.resolvesRelativeDates
    if let reranker {
        config.reranking = .custom(reranker, options.rerankOptions)
    } else if options.rerankDisabled {
        config.reranking = .disabled
    }
    let memory = try await Memory(at: storeURL, config: config)

    let ingestStart = ContinuousClock.now
    for doc in job.docs {
        var metadata = ["doc_id": doc.id]
        metadata[Memory.RelativeDates.observedAtKey] = doc.observedAt
        try await memory.save(doc.text, metadata: metadata)
    }
    try await memory.flush()
    let ingestMs = elapsedMs(since: ingestStart)

    let searchOptions = Memory.SearchOptions(
        topK: options.topK,
        mode: options.mode,
        maxContextTokens: Memory.SearchOptions.maxContextTokensRange.upperBound,
        // Saved-at time is "now" for every doc, so relative phrases in the question
        // ("last week") would filter on wall-clock time, not the conversation's dates.
        inferTimeRange: false
    )
    var jobResults: [JobResult] = []
    for query in try job.resolvedQueries() {
        let searchStart = ContinuousClock.now
        let results = try await memory.search(query.query, options: searchOptions)
        var result = rankedResult(
            qid: query.qid,
            results: results,
            ingestMs: ingestMs,
            searchMs: 0,
            docCount: job.docs.count,
            emitText: options.emitText
        )
        if let expand = options.expand {
            var feedbackTexts: [String] = []
            var feedbackIDs: Set<String> = []
            for item in results.items {
                guard let id = item.metadata["doc_id"], feedbackIDs.insert(id).inserted else { continue }
                feedbackTexts.append(item.text)
                if feedbackTexts.count == expand.count { break }
            }
            var rankings: [([String], Double)] = [(result.ranked, 1)]
            for text in feedbackTexts {
                let expanded = try await memory.search(query.query + "\n" + text, options: searchOptions)
                rankings.append((distinctDocIDs(expanded), expand.weight))
            }
            result = result.withRanked(fuseByReciprocalRank(rankings, k: options.expandRRFK))
        }
        jobResults.append(result.withSearchMs(elapsedMs(since: searchStart)))
    }
    try await memory.close()
    return jobResults
}

func rankedResult(
    qid: String,
    results: Memory.Results,
    ingestMs: Double,
    searchMs: Double,
    docCount: Int,
    emitText: Bool = false
) -> JobResult {
    var ranked: [String] = []
    var seen: Set<String> = []
    var hits: [Hit] = []
    var unmapped = 0
    for item in results.items {
        guard let id = item.metadata["doc_id"] else {
            unmapped += 1
            continue
        }
        let rerank = item.explanations.filter { $0.hasPrefix("rerank: ") }
        hits.append(Hit(
            id: id,
            score: item.score,
            sources: item.sources.map { "\($0)" },
            explanations: rerank.isEmpty ? nil : rerank,
            text: emitText ? item.text : nil
        ))
        if seen.insert(id).inserted {
            ranked.append(id)
        }
    }
    let diagnostics = results.diagnostics
    return JobResult(
        qid: qid,
        ranked: ranked,
        hits: hits,
        unmappedHits: unmapped,
        ingestMs: ingestMs,
        searchMs: searchMs,
        effectiveMode: diagnostics.map { "\($0.effectiveMode)" } ?? "unknown",
        queryEmbedding: diagnostics.map { $0.queryEmbeddingState.rawValue } ?? "unknown",
        docCount: docCount
    )
}

/// Distinct `doc_id`s of a search, in rank order.
func distinctDocIDs(_ results: Memory.Results) -> [String] {
    var seen: Set<String> = []
    return results.items.compactMap { item in
        guard let id = item.metadata["doc_id"], seen.insert(id).inserted else { return nil }
        return id
    }
}

/// Weighted reciprocal-rank fusion: score(d) = sum of weight / (k + rank), rank from 1.
/// Ties keep the order of the first ranking that has the doc.
func fuseByReciprocalRank(_ rankings: [([String], Double)], k: Double) -> [String] {
    var scores: [String: Double] = [:]
    var firstSeen: [String: Int] = [:]
    var order = 0
    for (ranking, weight) in rankings {
        for (index, id) in ranking.enumerated() {
            scores[id, default: 0] += weight / (k + Double(index + 1))
            if firstSeen[id] == nil {
                firstSeen[id] = order
                order += 1
            }
        }
    }
    return scores.keys.sorted { lhs, rhs in
        let (left, right) = (scores[lhs]!, scores[rhs]!)
        return left != right ? left > right : firstSeen[lhs]! < firstSeen[rhs]!
    }
}

extension JobResult {
    func withRanked(_ ranked: [String]) -> JobResult {
        JobResult(qid: qid, ranked: ranked, hits: hits, unmappedHits: unmappedHits, ingestMs: ingestMs,
                  searchMs: searchMs, effectiveMode: effectiveMode, queryEmbedding: queryEmbedding,
                  docCount: docCount)
    }

    func withSearchMs(_ searchMs: Double) -> JobResult {
        JobResult(qid: qid, ranked: ranked, hits: hits, unmappedHits: unmappedHits, ingestMs: ingestMs,
                  searchMs: searchMs, effectiveMode: effectiveMode, queryEmbedding: queryEmbedding,
                  docCount: docCount)
    }
}

func readJobs(_ path: String) throws -> [Job] {
    let data = try Data(contentsOf: URL(fileURLWithPath: path))
    let decoder = JSONDecoder()
    return try data.split(separator: UInt8(ascii: "\n")).map { line in
        try decoder.decode(Job.self, from: Data(line))
    }
}

func retrieve(_ options: Options) async throws {
    let jobs = try readJobs(options.input)
    try FileManager.default.createDirectory(atPath: options.storeDir, withIntermediateDirectories: true)
    let embedder: any EmbeddingProvider = if let url = options.embedderURL {
        try await HTTPEmbeddings.connect(to: url, similarity: options.embedderSimilarity)
    } else {
        try await BuiltInEmbeddings.make(options.embedder)
    }
    let reranker: (any RerankingProvider)? = if let choice = options.reranker {
        try await BuiltInRerankers.make(choice, computeUnit: options.rerankComputeUnit)
    } else {
        nil
    }
    FileManager.default.createFile(atPath: options.output, contents: nil)
    guard let out = FileHandle(forWritingAtPath: options.output) else {
        throw BenchError.failed("cannot open \(options.output)")
    }
    defer { try? out.close() }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]

    var done = 0
    try await withThrowingTaskGroup(of: [JobResult].self) { group in
        var pending = jobs.makeIterator()
        for _ in 0..<options.concurrency {
            guard let job = pending.next() else { break }
            group.addTask { try await runJob(job, options: options, embedder: embedder, reranker: reranker) }
        }
        while let results = try await group.next() {
            for result in results {
                var line = try encoder.encode(result)
                line.append(UInt8(ascii: "\n"))
                try out.write(contentsOf: line)
            }
            done += 1
            if done % 25 == 0 || done == jobs.count {
                FileHandle.standardError.write(Data("retrieve: \(done)/\(jobs.count)\n".utf8))
            }
            if let job = pending.next() {
                group.addTask { try await runJob(job, options: options, embedder: embedder, reranker: reranker) }
            }
        }
    }
}

let arguments = CommandLine.arguments
do {
    guard arguments.count >= 2 else { throw BenchError.usage("wax-bench retrieve --input <jsonl> --output <jsonl>") }
    switch arguments[1] {
    case "retrieve":
        try await retrieve(try Options.parse(arguments.dropFirst(2)))
    case "perf":
        try await perf(try PerfOptions.parse(arguments.dropFirst(2)))
    default:
        throw BenchError.usage("unknown command \(arguments[1])")
    }
} catch {
    FileHandle.standardError.write(Data("wax-bench: \(error)\n".utf8))
    exit(1)
}
