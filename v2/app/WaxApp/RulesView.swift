import SwiftUI
import Wax

/// What the user asked for from now on, which every agent is told.
struct RulesView: View {
    @Environment(Model.self) private var model
    @State private var rules: [Rule]?
    @State private var suggestions: [Memory] = []

    var body: some View {
        VStack(spacing: 0) {
            NewRuleView()
            Divider()
            if let rules, rules.isEmpty, suggested.isEmpty {
                ContentUnavailableView(
                    "No rules yet", systemImage: "checklist",
                    description: Text(
                        """
                        When you tell an agent something like “always run the tests first” or “from now on, answer in \
                        French”, it appears here, and every agent that works on the same project is told. Wax only \
                        notices this in English. You can also write a rule above.
                        """))
            } else {
                List {
                    ForEach(places, id: \.self) { space in
                        SwiftUI.Section(Space.title(of: space)) {
                            ForEach(shown.filter { $0.memory.space == space }) { RuleRow(rule: $0) }
                        }
                    }
                    if !suggested.isEmpty {
                        SwiftUI.Section {
                            ForEach(suggested) { SuggestionRow(memory: $0) }
                        } header: {
                            HStack {
                                Text("Suggested (\(suggested.count))")
                                Spacer()
                                Button("Dismiss All") { Task { await model.dismiss(suggested) } }
                                    .controlSize(.small)
                                    .help("None of them is suggested any more. The memories stay.")
                            }
                        } footer: {
                            Text("Agents noted that you want this, or others in a team said it. No agent is told to keep to it unless you make it a rule.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .navigationTitle("Rules")
        .task(id: Shown(changes: model.changes, isOpen: model.wax != nil)) {
            guard let wax = model.wax, let all = try? await wax.rules(), let others = try? await wax.suggestions(),
                !Task.isCancelled
            else { return }
            (rules, suggestions) = (all, others)
        }
    }

    private struct Shown: Equatable {
        let changes: Int
        let isOpen: Bool
    }
    private var shown: [Rule] { (rules ?? []).filter { !model.ended.contains($0.id) } }
    private var suggested: [Memory] { suggestions.filter { !model.ended.contains($0.id) } }
    /// Those for every project first.
    private var places: [String] { Set(shown.map(\.memory.space)).sorted() }
}

struct RuleRow: View {
    @Environment(Model.self) private var model
    let rule: Rule

    var body: some View {
        let text = rule.memory.text ?? ""
        VStack(alignment: .leading, spacing: 6) {
            Text(rule.parts.map { String(text[$0]) }.joined(separator: " … ")).lineLimit(6).textSelection(.enabled)
                .help(text)
            HStack(spacing: 12) {
                Text(rule.memory.at, format: .dateTime.year().month().day().hour().minute())
                Button("Remove from Rules") { Task { await model.setRule(false, for: rule.memory) } }
                    .buttonStyle(.bordered).controlSize(.small)
                    .help("Agents are not told to keep to it any more. The memory stays.")
                Spacer()
                MemoryMenu(memory: rule.memory)
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }
}

/// Something that an agent says the user wants, or that somebody in a team said.
struct SuggestionRow: View {
    @Environment(Model.self) private var model
    let memory: Memory

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // All of it, because the user has to know what becomes a rule.
            Text(memory.text ?? "").textSelection(.enabled)
            HStack(spacing: 12) {
                Text(memory.speaker)
                if let team = memory.team { Label(team, systemImage: "person.2") }
                Text(Space.title(of: memory.space))
                Text(memory.at, format: .dateTime.year().month().day())
                Button("Make It a Rule") { Task { await model.setRule(true, for: memory) } }
                    .buttonStyle(.bordered).controlSize(.small)
                    .help("From now on, every agent that works there is told to keep to it.")
                Button("Dismiss") { Task { await model.setRule(false, for: memory) } }
                    .buttonStyle(.bordered).controlSize(.small)
                    .help("It is not suggested any more. The memory stays.")
                Spacer()
                MemoryMenu(memory: memory)
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }
}

/// Where a new rule is written.
struct NewRuleView: View {
    @Environment(Model.self) private var model
    @State private var text = ""
    @State private var space = ""

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            TextField("Something agents should always do", text: $text, axis: .vertical)
                .textFieldStyle(.plain).font(.title3).lineLimit(1...8)
                .onSubmit(save)
            Picker("Project", selection: $space) {
                Text(Space.title(of: "")).tag("")
                ForEach(model.spaces.filter { !$0.name.isEmpty }, id: \.name) { Text($0.title).tag($0.name) }
            }
            .labelsHidden().fixedSize()
            Button("Save", action: save)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(rule.isEmpty)
        }
        .padding(16)
    }

    private var rule: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func save() {
        let new = rule
        guard !new.isEmpty else { return }
        Task {
            let saved: Memory.ID? = await model.attempt { try await $0.remember(new, in: space, isRule: true) }
            if saved != nil && rule == new { text = "" }
        }
    }
}
