import Checks
import SwiftUI
import Wax

struct RecallView: View {
    @Environment(Model.self) private var model
    @State private var place = Place.everywhere
    @State private var who: Speaker?
    @State private var answer: Answer?
    @FocusState private var isFocused: Bool

    /// Everything that a new search depends on.
    private struct Search: Equatable {
        let question: String
        let place: Place
        let who: Speaker?
        let isOpen: Bool
    }
    private var search: Search {
        Search(
            question: model.toRecall.trimmingCharacters(in: .whitespacesAndNewlines), place: place, who: who,
            isOpen: model.wax != nil)
    }

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Ask in your own words", text: $model.toRecall)
                    .textFieldStyle(.plain)
                    .focused($isFocused)
                if !model.toRecall.isEmpty {
                    Button("Clear", systemImage: "xmark.circle.fill") { model.toRecall = "" }
                        .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                }
                Group {
                    PlaceMenu(place: $place)
                    Picker("Said by", selection: $who) {
                        Text("Anyone").tag(Speaker?.none)
                        ForEach(Speaker.allCases.filter { $0 != .member || !model.teams.isEmpty }, id: \.self) { Text($0.name).tag(Speaker?.some($0)) }
                    }
                    .labelsHidden().fixedSize()
                    .help("Who said it")
                }
                .font(.body)
            }
            .font(.title2)
            .padding(16)
            Divider()
            if model.stats?.ever == 0 && model.teams.isEmpty {
                EmptyStoreView()
            } else if search.question.isEmpty {
                suggestions
            } else if let answer {
                results(answer)
            } else {
                Spacer()
            }
        }
        .navigationTitle("Recall")
        .onAppear { isFocused = true }
        .task(id: search) { await run(search) }
    }

    /// Searches while the question is being typed, and again when the memories change. Another
    /// question cancels this.
    private func run(_ search: Search) async {
        guard let wax = model.wax, !search.question.isEmpty else {
            answer = nil
            return
        }
        var question = Question(search.question, limit: 30, explain: true)
        var team: Team?
        switch search.place {
        case .everywhere: break
        case .space(let space): question.spaces = [space]
        case .team(let one): team = one
        }
        question.who = search.who.map { [$0] } ?? []
        // While much is being imported, show what can be found so far.
        question.patience = .milliseconds(200)
        do {
            // Long enough to type another letter.
            try await Task.sleep(for: .milliseconds(30))
            while true {
                let changes = model.changes
                let found = if let team { try await team.recall(question) } else { try await wax.recall(question) }
                try Task.checkCancellation()
                answer = found
                repeat { try await Task.sleep(for: .seconds(1)) } while model.changes == changes
            }
        } catch {
            if !Task.isCancelled { model.problem = error.localizedDescription }
        }
    }

    private func results(_ answer: Answer) -> some View {
        VStack(spacing: 0) {
            if answer.hits.isEmpty {
                ContentUnavailableView("Nothing here", systemImage: "questionmark", description: Text("Try another space."))
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(answer.hits.filter { !model.ended.contains($0.id) }) { HitView(hit: $0) }
                    }
                    .padding(16)
                }
            }
            Divider()
            HStack {
                Text("\(milliseconds(answer.took.total)) to search \(answer.passages.formatted()) passages")
                    .help(
                        """
                        Waiting for new memories: \(milliseconds(answer.took.waiting))
                        Reading the question: \(milliseconds(answer.took.reading))
                        Searching: \(milliseconds(answer.took.searching))
                        Getting the texts: \(milliseconds(answer.took.fetching))
                        """)
                Spacer()
                if !answer.isComplete { Text("Some memories are still being read") }
            }
            .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            .padding(.horizontal, 16).padding(.vertical, 8)
        }
    }

    @ViewBuilder private var suggestions: some View {
        if model.spaces.contains(where: { $0.name == Examples.space }) {
            VStack(spacing: 8) {
                Text("For the example memories, try").foregroundStyle(.secondary)
                ForEach([1, 3, 4, 13], id: \.self) { i in
                    Button(Examples.questions[i].0) { model.toRecall = Examples.questions[i].0 }.buttonStyle(.link)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView(
                "Ask something", systemImage: "text.magnifyingglass",
                description: Text("The words do not have to be the same as in the memory."))
        }
    }
}

/// A memory that was found, with the words that made it fit.
struct HitView: View {
    let hit: Hit
    @State private var showsAll = false

    private var isPart: Bool {
        hit.passage != (hit.memory.text ?? "").startIndex..<(hit.memory.text ?? "").endIndex
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(highlighted).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 12) {
                Text("Fits \(hit.score.formatted(.percent.precision(.fractionLength(0))))")
                    .monospacedDigit()
                    .help("100% would be every word of the question found with exactly its meaning. What answers a question often has a third of that.")
                if hit.timely {
                    Text("Said then").help("You named a time, and this was said then or soon after. So it comes earlier than others that fit as well.")
                }
                MemoryDetails(memory: hit.memory)
                if isPart {
                    Button(showsAll ? "Show the part that fits" : "Show all") { showsAll.toggle() }.buttonStyle(.link)
                }
                Spacer()
                MemoryMenu(memory: hit.memory)
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        .padding(12)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10))
    }

    /// The more a word counted, the stronger its color.
    private var highlighted: AttributedString {
        let text = hit.memory.text ?? ""
        let shown = showsAll ? text.startIndex..<text.endIndex : hit.passage
        let most = hit.why.map(\.share).max() ?? 1
        var strengths: [Range<String.Index>: Double] = [:]
        for match in hit.why where match.similarity > 0.5 && !match.found.isEmpty {
            let strength = (match.similarity - 0.5) * 2 * (match.share / most).squareRoot()
            strengths[match.found] = max(strengths[match.found] ?? 0, strength)
        }
        var result = AttributedString()
        var at = shown.lowerBound
        for (range, strength) in strengths.sorted(by: { $0.key.lowerBound < $1.key.lowerBound })
        where range.lowerBound >= at && range.upperBound <= shown.upperBound {
            result += AttributedString(text[at..<range.lowerBound])
            var word = AttributedString(text[range])
            word.backgroundColor = Color.accentColor.opacity(0.08 + 0.42 * strength)
            result += word
            at = range.upperBound
        }
        return result + AttributedString(text[at..<shown.upperBound])
    }
}
