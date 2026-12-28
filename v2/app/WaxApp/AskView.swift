import SwiftUI
import Wax

/// Answers a question from the memories, and shows what the answer rests on.
struct AskView: View {
    @Environment(Model.self) private var model
    @AppStorage("asked") private var text = ""
    @AppStorage("tokens") private var tokens = 2000
    @State private var asked: Asked?
    /// Goes up with every question, so that asking the same one again starts over.
    @State private var turn = 0
    @State private var pointedAt: Int?
    @FocusState private var isFocused: Bool

    /// A question, and what came of it so far.
    private struct Asked {
        let question: String
        var brief: Brief?
        var answer = ""
        var isAnswering = false
        var problem: String?
    }

    private var question: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                TextField("Ask a question about anything you saved", text: $text)
                    .textFieldStyle(.plain)
                    .focused($isFocused)
                    .onSubmit { turn += 1 }
                Button("Ask") { turn += 1 }.disabled(question.isEmpty)
            }
            .font(.title2)
            .padding(16)
            Divider()
            if model.stats?.ever == 0 {
                EmptyStoreView()
            } else if let asked, let brief = asked.brief {
                ScrollViewReader { scroll in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 20) {
                            answer(asked)
                            sources(brief)
                        }
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .environment(
                        \.openURL,
                        OpenURLAction { url in
                            guard url.scheme == "source", let number = Int(url.host() ?? "") else { return .systemAction }
                            pointedAt = number
                            withAnimation { scroll.scrollTo(number, anchor: .center) }
                            return .handled
                        })
                }
                Divider()
                footer(brief)
            } else {
                ContentUnavailableView(
                    "Ask something", systemImage: "bubble.left.and.text.bubble.right",
                    description: Text(
                        "Wax picks out what fits the question, and the language model in this Mac answers from that. Nothing leaves the Mac."
                    ))
            }
        }
        .navigationTitle("Ask")
        .toolbar {
            Picker("Room", selection: $tokens) {
                ForEach([500, 1000, 2000, 4000, 8000], id: \.self) { Text("\($0.formatted()) tokens").tag($0) }
            }
            .help("How much a language model gets to read before it answers.")
        }
        .onAppear { isFocused = true }
        .onChange(of: tokens) { if asked != nil { turn += 1 } }
        .task(id: turn) { await run() }
    }

    private func run() async {
        guard let wax = await model.opened(), !question.isEmpty else { return }
        // At the start, only if there was a question before.
        var now = Asked(question: question)
        pointedAt = nil
        do {
            let brief = try await wax.brief(question, tokens: tokens)
            now.brief = brief
            now.isAnswering = LocalModel.problem == nil && !brief.sources.isEmpty
            now.problem = brief.sources.isEmpty ? "Nothing that was saved fits this question." : LocalModel.problem
            asked = now
            guard now.isAnswering else { return }
            // This model takes in little at once, so it may have to do with less.
            let room = min(tokens, LocalModel.room)
            let read = room == tokens ? brief : try await wax.brief(question, tokens: room)
            for try await answer in LocalModel.answers(to: now.question, from: read) { asked?.answer = answer }
            // Its numbers are those of the smaller brief.
            if room != tokens { asked?.answer = read.renumbered(asked?.answer ?? "", for: brief) }
        } catch {
            if Task.isCancelled { return }
            if asked == nil { asked = now }
            asked?.problem = error.localizedDescription
        }
        asked?.isAnswering = false
    }

    @ViewBuilder private func answer(_ asked: Asked) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if !asked.answer.isEmpty {
                Text(linked(asked.answer)).font(.title3).textSelection(.enabled)
            } else if asked.isAnswering {
                ProgressView().controlSize(.small)
            }
            if let problem = asked.problem { Text(problem).foregroundStyle(.secondary) }
        }
    }

    private func sources(_ brief: Brief) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(brief.sources.enumerated()), id: \.offset) { i, source in
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text("\(i + 1)").monospacedDigit().foregroundStyle(.secondary).frame(width: 24, alignment: .trailing)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(source.shown).textSelection(.enabled)
                        HStack(spacing: 12) {
                            MemoryDetails(memory: source.memory)
                            Spacer()
                            MemoryMenu(memory: source.memory)
                        }
                        .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(12)
                .background(
                    pointedAt == i + 1 ? AnyShapeStyle(Color.accentColor.opacity(0.2)) : AnyShapeStyle(.quaternary.opacity(0.5)),
                    in: .rect(cornerRadius: 10)
                )
                .id(i + 1)
            }
        }
    }

    private func footer(_ brief: Brief) -> some View {
        HStack {
            Text("\(brief.sources.count) memories in about \(brief.tokens.formatted()) tokens, found in \(milliseconds(brief.took.total))")
            Spacer()
            if !brief.isComplete { Text("Some memories are still being read") }
            Button("Copy for Another AI") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(LocalModel.prompt(for: asked?.question ?? "", from: brief), forType: .string)
            }
            .help("Copies the question with everything a language model needs to answer it.")
        }
        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
        .padding(.horizontal, 16).padding(.vertical, 8)
    }

    /// Makes each `[3]` something to click on.
    private func linked(_ answer: String) -> AttributedString {
        var result = AttributedString()
        var rest = answer[...]
        while let match = rest.firstMatch(of: /\[(\d+)\]/) {
            result += AttributedString(rest[..<match.range.lowerBound])
            var number = AttributedString("[\(match.output.1)]")
            number.link = URL(string: "source://\(match.output.1)")
            result += number
            rest = rest[match.range.upperBound...]
        }
        return result + AttributedString(rest)
    }
}

extension Brief.Source {
    /// Its parts, with dots where something was left out.
    fileprivate var shown: String {
        let text = memory.text ?? ""
        let all = parts.map { String(text[$0]) }.joined(separator: " … ")
        return (parts.first.map { $0.lowerBound > text.startIndex } == true ? "… " : "") + all
            + (parts.last.map { $0.upperBound < text.endIndex } == true ? " …" : "")
    }
}

extension Brief {
    /// Changes the numbers in an answer from this brief to those of the same sources in another.
    fileprivate func renumbered(_ answer: String, for other: Brief) -> String {
        answer.replacing(/\[(\d+)\]/) { match in
            guard let n = Int(match.output.1), sources.indices.contains(n - 1),
                let new = other.sources.firstIndex(where: { $0.id == sources[n - 1].id })
            else { return "" }
            return "[\(new + 1)]"
        }
    }
}
