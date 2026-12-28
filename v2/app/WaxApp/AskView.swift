import SwiftUI
import Wax

/// Answers a question from the memories, and shows what the answer rests on.
struct AskView: View {
    @Environment(Model.self) private var model
    @AppStorage("asked") private var text = ""
    @AppStorage("tokens") private var tokens = LocalModel.room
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

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                TextField("Ask a question about anything you saved", text: $text)
                    .textFieldStyle(.plain)
                    .focused($isFocused)
                    .onSubmit(ask)
                Button("Ask", action: ask)
            }
            .font(.title2)
            .padding(16)
            Divider()
            if model.stats?.ever == 0 {
                EmptyStoreView()
            } else if let asked {
                ScrollViewReader { scroll in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 20) {
                            answer(asked)
                            if let brief = asked.brief { sources(brief, of: asked) }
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
                if let brief = asked.brief {
                    Divider()
                    footer(brief, for: asked.question)
                }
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
                ForEach([500, 1000, LocalModel.room], id: \.self) { Text("\($0.formatted()) tokens").tag($0) }
            }
            .help("How much of what you saved the language model gets to read before it answers.")
        }
        .onAppear {
            isFocused = true
            // At the start of the app, the last question is still there.
            if asked == nil { ask() }
        }
        .onChange(of: tokens) { turn += 1 }
        .task(id: turn) { await run() }
    }

    private func ask() {
        let question = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { return }
        asked = Asked(question: question)
        turn += 1
    }

    private func run() async {
        guard let question = asked?.question else { return }
        var now = Asked(question: question)
        pointedAt = nil
        do {
            guard let wax = try await model.opened() else { return }
            let brief = try await wax.brief(question, tokens: min(tokens, LocalModel.room))
            now.brief = brief
            now.problem = brief.sources.isEmpty ? "There is nothing here to answer that from." : LocalModel.problem
            now.isAnswering = now.problem == nil
            try Task.checkCancellation()
            asked = now
            guard now.isAnswering else { return }
            for try await answer in LocalModel.answers(to: question, from: brief) {
                now.answer = answer
                try Task.checkCancellation()
                asked = now
            }
        } catch {
            now.problem = error.localizedDescription
        }
        // Another question may have been asked meanwhile, and what is shown belongs to that one.
        guard !Task.isCancelled else { return }
        now.isAnswering = false
        asked = now
    }

    @ViewBuilder private func answer(_ asked: Asked) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if !asked.answer.isEmpty {
                Text(linked(asked.answer)).font(.title3).textSelection(.enabled)
            } else if asked.isAnswering || (asked.brief == nil && asked.problem == nil) {
                ProgressView().controlSize(.small)
            }
            if let problem = asked.problem { Text(problem).foregroundStyle(.secondary) }
        }
    }

    /// What the answer rests on, and out of the way what else there was to read.
    @ViewBuilder private func sources(_ brief: Brief, of asked: Asked) -> some View {
        let all = Array(brief.sources.indices)
        let used = asked.isAnswering ? [] : numbers(in: asked.answer)
        let known = all.filter { used.contains($0 + 1) }
        if known.isEmpty {
            list(all, of: brief)
        } else {
            list(known, of: brief)
            DisclosureGroup("What else it read (\(all.count - known.count))") {
                list(all.filter { !used.contains($0 + 1) }, of: brief).padding(.top, 10)
            }
            .foregroundStyle(.secondary)
        }
    }

    private func list(_ places: [Int], of brief: Brief) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            // What was forgotten since goes away, and the others keep their numbers.
            ForEach(places.filter { !model.ended.contains(brief.sources[$0].memory.id) }, id: \.self) { i in
                let source = brief.sources[i]
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text("\(i + 1)").monospacedDigit().foregroundStyle(.secondary).frame(width: 24, alignment: .trailing)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(source.shown).foregroundStyle(.primary).textSelection(.enabled)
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

    private func footer(_ brief: Brief, for question: String) -> some View {
        HStack {
            Text("\(brief.sources.count) memories in about \(brief.tokens.formatted()) tokens, found in \(milliseconds(brief.took.total))")
            Spacer()
            if !brief.isComplete { Text("Some memories are still being read") }
            Menu("Copy for Another AI") {
                ForEach([2000, 4000, 8000, 16000], id: \.self) { tokens in
                    Button("With up to \(tokens.formatted()) tokens of memories") {
                        Task {
                            guard let brief = await model.attempt({ try await $0.brief(question, tokens: tokens) }) else { return }
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(LocalModel.prompt(for: question, from: brief), forType: .string)
                        }
                    }
                }
            }
            .menuStyle(.borderlessButton).fixedSize()
            .help("Copies the question with everything a language model needs to answer it.")
        }
        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
        .padding(.horizontal, 16).padding(.vertical, 8)
    }

    /// Makes each number in `[m3]` or `[m1, m2]` something to click on.
    private func linked(_ answer: String) -> AttributedString {
        var result = AttributedString()
        var rest = answer[...]
        while let match = rest.firstMatch(of: Self.pointer) {
            result += AttributedString(rest[..<match.range.lowerBound])
            for (i, digits) in match.output.split(whereSeparator: { !$0.isNumber }).enumerated() {
                var number = AttributedString("[\(digits)]")
                number.link = URL(string: "source://\(digits)")
                result += i > 0 ? AttributedString(" ") + number : number
            }
            rest = rest[match.range.upperBound...]
        }
        return result + AttributedString(rest)
    }

    /// The numbers that an answer points to.
    private func numbers(in answer: String) -> Set<Int> {
        Set(answer.matches(of: Self.pointer).flatMap { $0.output.split { !$0.isNumber }.compactMap { Int($0) } })
    }

    private static var pointer: Regex<Substring> { /\[m\d+(?:\s*[,;]\s*m?\d+)*\]/ }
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
