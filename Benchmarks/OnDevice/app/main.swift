// Gives what each memory system found to Apple's on-device model and writes down its answers. See ../README.md.
//
//   ondevice-bench index  --run RUN                                  puts the passages into Spotlight
//   ondevice-bench wait   --run RUN                                  waits until Spotlight finds all of them
//   ondevice-bench probe  --run RUN                                  which made-up messages it finds by meaning
//   ondevice-bench unprobe --run RUN [--keep 1,2]                    takes those out again
//   ondevice-bench find   --run RUN --system spotlight-search        what Spotlight finds, for memory.py take
//   ondevice-bench find   --run RUN --system sentence-embeddings     what Apple's sentence embeddings find
//   ondevice-bench answer --run RUN --system NAME --budget 1000      asks the model, a new session each time
//                                                                    (spotlight-tool-2 and so on for more runs of it)
//   ondevice-bench clean                                             takes it all out of Spotlight again
//
// `answer` goes on where it was if it is started again. The system `none` has no memory, and `spotlight-tool`
// lets the model search by itself with Apple's SpotlightSearchTool.

import Accelerate
import CoreSpotlight
import Foundation
import FoundationModels
import NaturalLanguage

struct Passage: Decodable, Sendable {
    let id: String
    let at: Int64
    let who: String
    let text: String

    var date: Date { Date(timeIntervalSince1970: Double(at) / 1000) }
}

/// A made-up message and other words for it, from data/probes.txt, to see when Spotlight finds by meaning.
struct Probe {
    let text: String
    let meaning: String

    static func all() throws -> [Probe] {
        guard let file = Bundle.main.url(forResource: "probes", withExtension: "txt") else { throw Trouble("no probes.txt") }
        return try String(contentsOf: file, encoding: .utf8).split(separator: "\n").filter { !$0.hasPrefix("#") }.map {
            let parts = $0.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2 else { throw Trouble("not a probe: \($0)") }
            return Probe(text: parts[0], meaning: parts[1])
        }
    }
}

struct Asked: Decodable {
    let id: String
    let text: String
}

struct Found: Encodable {
    struct Hit: Encodable { let id, text: String }
    let id: String
    let found: [Hit]
    let ms: Double
}

/// What memory.py wrote for one question: lines to pack, the best first, or texts that a system packed itself, the
/// longest first, for each budget.
struct Given: Decodable {
    struct Item: Decodable { let at: Int64; let text: String }
    let id: String
    let items: [Item]?
    let texts: [String: [String]]?
}

struct Answer: Codable {
    let id, system: String
    let budget: Int
    let model: String
    let window: Int
    var memory = ""
    var memoryTokens = 0
    var answer = ""
    var error: String?
    var ms = 0.0
}

struct Trouble: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

let instructions = """
    You are the user's personal assistant. Answer the question in one or two short sentences. If you are given \
    something from earlier chats, use what helps and pass over the rest. Where it disagrees, the newest is right. If you \
    don't know the answer, say that you don't know.
    """
let today = "Wednesday 30 December 2026"

func prompt(_ question: String, memory: String) -> String {
    let before = memory.isEmpty ? "" : "From earlier chats with the user:\n\(memory)\n\n"
    return "\(before)Today is \(today). The user asks: \(question)"
}

func rows<Row: Decodable>(_ type: Row.Type, _ file: URL) throws -> [Row] {
    try String(contentsOf: file, encoding: .utf8).split(separator: "\n").map {
        try JSONDecoder().decode(Row.self, from: Data($0.utf8))
    }
}

/// Writes one line of JSON after the other, so that nothing is lost if it is stopped.
struct Lines {
    let handle: FileHandle

    init(_ file: URL, addingTo old: Bool = false) throws {
        if !old || !FileManager.default.fileExists(atPath: file.path) {
            FileManager.default.createFile(atPath: file.path, contents: nil)
        }
        handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
    }

    func write(_ row: some Encodable) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try handle.write(contentsOf: encoder.encode(row) + Data("\n".utf8))
    }
}

func milliseconds(since start: ContinuousClock.Instant) -> Double {
    (ContinuousClock.now - start) / .milliseconds(1)
}

// MARK: - Spotlight

/// For the log at once, also when it is not a terminal.
func note(_ text: String) { FileHandle.standardError.write(Data("\(text)\n".utf8)) }

/// Spotlight sometimes never answers a request, which would stop a run for good. So this asks again after a while.
func asking<Value: Sendable>(
    _ seconds: Double, times: Int = 4, _ work: @escaping @Sendable () async throws -> Value
) async throws -> Value {
    for time in 1...times {
        let (answers, give) = AsyncThrowingStream<Value?, Error>.makeStream()
        // Not a task group, which would wait for the one that hangs.
        let asked = Task {
            do { give.yield(try await work()) } catch { give.finish(throwing: error) }
        }
        let clock = Task {
            try await Task.sleep(for: .seconds(seconds))
            give.yield(nil)
        }
        defer { asked.cancel(); clock.cancel() }
        for try await answer in answers {
            if let answer { return answer }
            break
        }
        note("Spotlight did not answer in \(Int(seconds)) s, time \(time)")
    }
    throw Trouble("Spotlight did not answer \(times) times")
}

enum Spotlight {
    /// One for the whole run: an index or a query that is let go before its reply is there may never reply.
    nonisolated(unsafe) static let index = CSSearchableIndex(name: "ondevice-bench")
    static let attributes: [SearchableItemAttribute] = [.contentDescription, .contentCreationDate, .authorNames]

    static func item(_ p: Passage) -> CSSearchableItem { item(p, domain: "chats") }

    static func item(_ p: Passage, domain: String) -> CSSearchableItem {
        let about = CSSearchableItemAttributeSet(contentType: .text)
        // The search tool gives the model only the title and the name of what it found, not the other two.
        about.title = p.text
        about.displayName = p.text
        about.contentDescription = p.text
        about.textContent = p.text
        about.contentCreationDate = p.date
        about.authorNames = [p.who]
        let item = CSSearchableItem(uniqueIdentifier: p.id, domainIdentifier: domain, attributeSet: about)
        item.expirationDate = .distantFuture
        return item
    }

    /// Puts all of them into the index, and the probes evenly among them.
    static func fill(_ passages: [Passage], _ probes: [Probe]) async throws {
        try await asking(600) { try await index.deleteAllSearchableItems() }
        note("the index is empty")
        var items: [CSSearchableItem] = []
        var next = 0
        for (n, passage) in passages.enumerated() {
            while next < probes.count, n >= (2 * next + 1) * passages.count / (2 * probes.count) {
                let text = probes[next].text
                items.append(item(Passage(id: "probe-\(next)", at: passage.at, who: "user", text: text), domain: "probes"))
                next += 1
            }
            items.append(item(passage))
        }
        for start in stride(from: 0, to: items.count, by: 1000) {
            nonisolated(unsafe) let some = Array(items[start..<min(start + 1000, items.count)])
            // The same ones again only take the place of the first.
            try await asking(120) { try await index.indexSearchableItems(some) }
            if (start / 1000) % 20 == 0 { note("gave \(start + some.count) of \(items.count)") }
        }
    }

    /// The numbers of the probes that are in the index.
    static func probesThere() async throws -> [Int] {
        try await asking(60) { try await ids(in: "probes") }.compactMap { Int($0.dropFirst("probe-".count)) }.sorted()
    }

    static func takeOut(probes: [Int]) async throws {
        try await asking(120) { try await index.deleteSearchableItems(withIdentifiers: probes.map { "probe-\($0)" }) }
        for _ in 0..<60 {
            if try await probesThere().allSatisfy({ !probes.contains($0) }) { return }
            try await Task.sleep(for: .seconds(1))
        }
        throw Trouble("Spotlight still has probes that were taken out")
    }

    /// How many of the passages a search for all of them finds.
    static func count() async throws -> Int { try await asking(300) { try await ids(in: "chats").count } }

    private static func ids(in domain: String) async throws -> Set<String> {
        var all = Set<String>()
        let query = CSSearchQuery(queryString: "domainIdentifier == \"\(domain)\"", queryContext: nil)
        defer { withExtendedLifetime(query) {} }
        for try await found in query.results { all.insert(found.item.uniqueIdentifier) }
        return all
    }

    /// The same words that memory.py leaves out for SQLite's search.
    static let stop = Set(
        """
        a an and are as at be by did do does for from had has have how i in is it its me my of on or that the this to \
        was we were what when where which who whom whose why will with you your s t m re ve ll am our us
        """.split(separator: " ").map(String.init))

    /// Spotlight wants every word of a search to match, and a whole question rarely does. So this asks for the whole
    /// question and then for each of its words: first what the question found, then what the most words found.
    static func search(_ question: String) async throws -> [String] {
        let whole = try await ranked(question)
        var words: [String] = []
        for word in question.lowercased().split(whereSeparator: { !($0.isASCII && ($0.isLetter || $0.isNumber)) }) {
            if !stop.contains(String(word)) && !words.contains(String(word)) { words.append(String(word)) }
        }
        var hits: [String: (words: Int, place: Int, first: Int)] = [:]
        for word in words {
            for (place, id) in try await ranked(word).enumerated() {
                let old = hits[id] ?? (0, .max, hits.count)
                hits[id] = (old.words + 1, min(old.place, place), old.first)
            }
        }
        let rest = hits.filter { !whole.contains($0.key) }.sorted {
            (-$0.value.words, $0.value.place, $0.value.first) < (-$1.value.words, $1.value.place, $1.value.first)
        }
        return Array((whole + rest.map(\.key)).prefix(50))
    }

    /// The same search that an app does for what somebody types, which also looks for the meaning.
    static func ranked(_ text: String) async throws -> [String] { try await asking(60) { try await rankedOnce(text) } }

    private static func rankedOnce(_ text: String) async throws -> [String] {
        let context = CSUserQueryContext()
        context.enableRankedResults = true
        context.maxRankedResultCount = 50
        context.maxResultCount = 50
        context.fetchAttributes = ["contentDescription"]
        let query = CSUserQuery(userQueryString: text, userQueryContext: context)
        defer { withExtendedLifetime(query) {} }
        var items: [CSSearchableItem] = []
        for try await response in query.responses {
            if case .item(let found) = response { items.append(found.item) }
        }
        return items.sorted { $0.compare(byRank: $1) == .orderedAscending }.map(\.uniqueIdentifier)
    }
}

/// Gives the search tool the whole items, as Apple's sample does.
final class Shelf: NSObject, CSSearchableIndexDelegate, @unchecked Sendable {
    let passages: [String: Passage]

    init(_ passages: [Passage]) {
        self.passages = Dictionary(passages.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    }

    func searchableItems(forIdentifiers identifiers: [String]) async -> [CSSearchableItem] {
        identifiers.compactMap { passages[$0].map(Spotlight.item) }
    }

    func searchableIndex(_: CSSearchableIndex, reindexAllSearchableItemsWithAcknowledgementHandler done: @escaping () -> Void) {
        done()
    }

    func searchableIndex(
        _: CSSearchableIndex, reindexSearchableItemsWithIdentifiers _: [String], acknowledgementHandler done: @escaping () -> Void
    ) {
        done()
    }
}

// MARK: - Apple's sentence embeddings

struct Embeddings {
    let model: NLEmbedding
    let passages: [Passage]
    var vectors: [Float] = []

    init(_ passages: [Passage]) throws {
        guard let model = NLEmbedding.sentenceEmbedding(for: .english) else { throw Trouble("no sentence embeddings") }
        self.model = model
        self.passages = passages
        vectors.reserveCapacity(passages.count * model.dimension)
        for p in passages { vectors += Self.unit(model.vector(for: p.text), model.dimension) }
    }

    static func unit(_ vector: [Double]?, _ dimension: Int) -> [Float] {
        guard let vector else { return Array(repeating: 0, count: dimension) }
        let floats = vector.map(Float.init)
        let length = max(vDSP.rootMeanSquare(floats) * Float(dimension).squareRoot(), 1e-9)
        return vDSP.divide(floats, length)
    }

    func search(_ question: String) -> [Passage] {
        let asked = Self.unit(model.vector(for: question), model.dimension)
        var scores = [Float](repeating: 0, count: passages.count)
        vDSP_mmul(vectors, 1, asked, 1, &scores, 1, vDSP_Length(passages.count), 1, vDSP_Length(model.dimension))
        return scores.indices.sorted { scores[$0] > scores[$1] }.prefix(50).map { passages[$0] }
    }
}

// MARK: - Answers

struct Reader {
    let model = SystemLanguageModel.default

    func tokens(_ text: String) async throws -> Int {
        text.isEmpty ? 0 : try await model.tokenCount(for: Prompt(text))
    }

    /// As much of what was found as fits into so many tokens, as the model itself counts them.
    func pack(_ given: Given, budget: Int) async throws -> String {
        if let texts = given.texts?[String(budget)] {
            for text in texts where try await tokens(text) <= budget { return text }
            throw Trouble("\(given.id): no text fits into \(budget) tokens")
        }
        let items = given.items ?? []
        func shown(_ items: [Given.Item]) -> String {
            // The best were chosen first. The model sees them in the order of time.
            items.enumerated().sorted { ($0.element.at, $0.offset) < ($1.element.at, $1.offset) }
                .map(\.element.text).joined(separator: "\n")
        }
        var taken: [Given.Item] = []
        for item in items {
            if try await tokens(shown(taken + [item])) <= budget {
                taken.append(item)
                continue
            }
            // The next one is cut to what is left, if that is more than a few words.
            var low = 0, high = item.text.count
            while low < high {
                let middle = (low + high + 1) / 2
                let cut = Given.Item(at: item.at, text: item.text.prefix(middle) + "…")
                if try await tokens(shown(taken + [cut])) <= budget { low = middle } else { high = middle - 1 }
            }
            if low > 120 { taken.append(.init(at: item.at, text: item.text.prefix(low) + "…")) }
            break
        }
        return shown(taken)
    }

    func answer(_ asked: Asked, system: String, budget: Int, given: Given?, shelf: Shelf?, results: Int) async throws -> Answer {
        var row = Answer(
            id: asked.id, system: system, budget: budget, model: model.variant.displayName, window: model.contextSize
        )
        var tools: [any Tool] = []
        var rules = instructions
        if let shelf {
            // As in Apple's sample for the on-device model, which also gets more explicit instructions there. The
            // complete guide alone is longer than what this model can read.
            var source = CoreSpotlightSource(searchableIndexDelegate: shelf, fetchAttributes: Spotlight.attributes)
            source.maximumResultCount = results
            let guide = SpotlightSearchTool.Guide(level: .focused(.items), format: .compact)
            tools = [SpotlightSearchTool(configuration: .init(sources: [.coreSpotlight(source)], guide: guide))]
            rules += """
                 Earlier chats with the user are in the search index, each message as an item: its title is what was \
                said and its creation date is when. Always call spotlight_search first, with one keyword from \
                the question, even if it does not mention a document. An item is found only if it has every keyword in \
                it, so if nothing is found, call it again with one other word that the user may have used. Then answer \
                from what it found.
                """
        } else if let given {
            row.memory = try await pack(given, budget: budget)
        }
        let session = LanguageModelSession(model: model, tools: tools, instructions: rules)
        let start = ContinuousClock.now
        do {
            let options = GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 300)
            row.answer = try await session.respond(to: prompt(asked.text, memory: row.memory), options: options).content
        } catch {
            row.error = String(describing: error)
        }
        row.ms = milliseconds(since: start)
        if shelf != nil {
            row.memory = session.transcript.compactMap { entry -> String? in
                switch entry {
                case .toolCalls(let calls): calls.map { "[search] \($0.arguments.jsonString)" }.joined(separator: "\n")
                case .toolOutput(let output): output.segments.map { "\($0)" }.joined(separator: "\n")
                default: nil
                }
            }.joined(separator: "\n")
        }
        row.memoryTokens = (try? await tokens(row.memory)) ?? 0
        return row
    }
}

// MARK: - Commands

@main
struct Bench {
    static func main() async {
        do {
            try await run(Array(CommandLine.arguments.dropFirst()))
        } catch {
            FileHandle.standardError.write(Data("ondevice-bench: \(error)\n".utf8))
            exit(1)
        }
    }

    static func run(_ arguments: [String]) async throws {
        guard let command = arguments.first, arguments.count % 2 == 1 else { throw Trouble("see main.swift") }
        var options: [String: String] = [:]
        for i in stride(from: 1, to: arguments.count, by: 2) { options[arguments[i]] = arguments[i + 1] }
        func option(_ name: String) throws -> String {
            guard let value = options[name] else { throw Trouble("\(name) is missing") }
            return value
        }
        if command == "clean" { return try await Spotlight.index.deleteAllSearchableItems() }

        let folder = URL(filePath: try option("--run"))
        let asked = try rows(Asked.self, folder.appending(path: "questions.jsonl"))
        func passages() throws -> [Passage] { try rows(Passage.self, folder.appending(path: "passages.jsonl")) }

        switch command {
        case "index":
            let start = ContinuousClock.now
            let all = try passages()
            try await Spotlight.fill(all, try Probe.all())
            print("gave \(all.count) passages to Spotlight in \(Int(milliseconds(since: start) / 1000)) s")
        case "wait":
            let start = ContinuousClock.now, all = try passages().count
            var found = 0
            while found < all {
                found = try await Spotlight.count()
                let seconds = milliseconds(since: start) / 1000
                print("\(found) of \(all) after \(seconds.formatted(.number.precision(.fractionLength(1)))) s")
                if seconds > 3600 { throw Trouble("Spotlight did not finish in an hour") }
                if found < all { try await Task.sleep(for: .seconds(seconds < 10 ? 0.5 : 10)) }
            }
        case "probe":
            CSUserQuery.prepare()
            let probes = try Probe.all()
            var found: [Int] = []
            for (n, probe) in probes.enumerated() where try await Spotlight.ranked(probe.meaning).contains("probe-\(n)") {
                found.append(n)
            }
            print("{\"found\": \(found), \"all\": \(probes.count)}")
        case "unprobe":
            let keep = (options["--keep"] ?? "").split(separator: ",").compactMap { Int($0) }
            try await Spotlight.takeOut(probes: try Probe.all().indices.filter { !keep.contains($0) })
            print("{\"there\": \(try await Spotlight.probesThere())}")
        case "find":
            let system = try option("--system"), all = try passages()
            let of = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            let out = try Lines(folder.appending(path: "found-\(system).jsonl"))
            let embeddings = system == "sentence-embeddings" ? try Embeddings(all) : nil
            if embeddings == nil { CSUserQuery.prepare() }
            for question in asked {
                let start = ContinuousClock.now
                let found = if let embeddings { embeddings.search(question.text) } else {
                    try await Spotlight.search(question.text).compactMap { of[$0] }
                }
                let ms = milliseconds(since: start)
                try out.write(Found(id: question.id, found: found.map { .init(id: $0.id, text: $0.text) }, ms: ms))
            }
        case "answer":
            let system = try option("--system"), budget = Int(options["--budget"] ?? "0") ?? 0
            let results = Int(options["--results"] ?? "10") ?? 10
            let reader = Reader()
            guard reader.model.isAvailable else { throw Trouble("the model is not there: \(reader.model.availability)") }
            let file = folder.appending(path: "answers-\(system)-\(budget).jsonl")
            let done = Set(((try? rows(Answer.self, file)) ?? []).map(\.id))
            let out = try Lines(file, addingTo: true)
            let isTool = system.hasPrefix("spotlight-tool")
            let shelf = isTool ? Shelf(try passages()) : nil
            var given: [String: Given] = [:]
            if !isTool && system != "none" {
                for row in try rows(Given.self, folder.appending(path: "memory-\(system).jsonl")) { given[row.id] = row }
            }
            for question in asked where !done.contains(question.id) {
                // A hot computer is slow, and this is not worth wearing it out.
                while ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue {
                    try await Task.sleep(for: .seconds(30))
                }
                let row = try await reader.answer(
                    question, system: system, budget: budget, given: given[question.id], shelf: shelf, results: results)
                try out.write(row)
            }
            print("\(system) with \(budget): \(asked.count) answers")
        default:
            throw Trouble("unknown command \(command)")
        }
    }
}
