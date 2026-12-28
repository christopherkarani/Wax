import SwiftUI
import Wax

struct MemoriesView: View {
    @Environment(Model.self) private var model
    @State private var space: String?
    @State private var memories: [Memory] = []
    @State private var hasMore = false

    private struct Shown: Equatable {
        let space: String?
        let isOpen: Bool
    }

    var body: some View {
        VStack(spacing: 0) {
            NewMemoryView(space: $space)
            Divider()
            if model.stats?.current == 0 {
                EmptyStoreView()
            } else {
                List {
                    ForEach(memories.filter { !model.ended.contains($0.id) }) { memory in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(memory.text ?? "").lineLimit(6).textSelection(.enabled)
                            HStack(spacing: 12) {
                                MemoryDetails(memory: memory)
                                Spacer()
                                MemoryMenu(memory: memory)
                            }
                            .font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)
                        .onAppear { if hasMore && memory.id == memories.last?.id { Task { await more() } } }
                    }
                }
            }
        }
        .navigationTitle("Memories")
        .task(id: Shown(space: space, isOpen: model.wax != nil)) { await follow() }
    }

    private static let size = 100

    /// Shows the newest, and keeps doing so while others are added. Older ones that were loaded
    /// stay, so that the list does not jump.
    private func follow() async {
        guard let wax = model.wax else { return }
        memories = []
        while !Task.isCancelled {
            let changes = model.changes
            if let newest = try? await wax.memories(in: space, limit: Self.size), !Task.isCancelled {
                let isAll = newest.count < Self.size
                let older = isAll ? [] : memories.filter { $0.sequence < newest[newest.count - 1].sequence }
                if older.isEmpty { hasMore = !isAll }
                memories = newest + older
            }
            repeat { try? await Task.sleep(for: .seconds(1)) } while model.changes == changes && !Task.isCancelled
        }
    }

    private func more() async {
        guard let wax = model.wax, let last = memories.last else { return }
        guard let next = try? await wax.memories(in: space, before: last, limit: Self.size) else { return }
        if memories.last?.id == last.id {
            memories += next
            hasMore = next.count == Self.size
        }
    }
}

/// Where a new memory is written.
struct NewMemoryView: View {
    @Environment(Model.self) private var model
    /// The one that is shown, which a new memory goes to.
    @Binding var space: String?
    @State private var text = ""
    @State private var saved: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            TextField("Something to remember", text: $text, axis: .vertical)
                .textFieldStyle(.plain).font(.title3).lineLimit(1...8)
                .onSubmit(save)
            if let saved { Text(saved).font(.caption).foregroundStyle(.secondary).monospacedDigit() }
            SpacePicker(space: $space)
            Button("Save", action: save)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(16)
    }

    private func save() {
        let new = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !new.isEmpty else { return }
        Task {
            let clock = ContinuousClock()
            let start = clock.now
            guard await model.attempt({ try await $0.remember(new, in: space ?? "") }) != nil else { return }
            saved = "On disk after \(milliseconds((clock.now - start) / .milliseconds(1)))"
            if text.trimmingCharacters(in: .whitespacesAndNewlines) == new { text = "" }
        }
    }
}

/// Chooses a space, or all of them.
struct SpacePicker: View {
    @Environment(Model.self) private var model
    @Binding var space: String?

    var body: some View {
        Picker("Space", selection: $space) {
            Text("All spaces").tag(String?.none)
            ForEach(model.spaces, id: \.name) { space in
                Text("\(space.title) (\(space.current.formatted()))").tag(String?.some(space.name))
            }
        }
        .labelsHidden().fixedSize()
        .help("Which project or other space to look in")
    }
}

/// Where a memory is from, in one line.
struct MemoryDetails: View {
    let memory: Memory

    var body: some View {
        Text(memory.who.name)
        if !memory.space.isEmpty { Text(Space.title(of: memory.space)) }
        Text(memory.at, format: .dateTime.year().month().day().hour().minute())
        if memory.replaces != nil { Text("Corrected") }
    }
}

/// What can be done with a memory.
struct MemoryMenu: View {
    @Environment(Model.self) private var model
    let memory: Memory

    var body: some View {
        Menu("Actions", systemImage: "ellipsis.circle") {
            Button("Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(memory.text ?? "", forType: .string)
            }
            Button("Correct…") { model.sheet = .correct(memory) }
            if memory.replaces != nil { Button("History…") { model.sheet = .history(memory) } }
            if memory.who == .user { Button("Make It a Rule") { Task { await model.setRule(true, for: memory) } } }
            Divider()
            Button("Forget…", role: .destructive) { model.toForget = memory }
        }
        .labelStyle(.iconOnly).menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
    }
}

struct CorrectView: View {
    @Environment(Model.self) private var model
    @Environment(\.dismiss) private var dismiss
    let memory: Memory
    @State private var text = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Correct").font(.headline)
            TextEditor(text: $text).font(.body).frame(minHeight: 120)
            Text("The old text stays in the history, but is no longer found.").font(.caption).foregroundStyle(.secondary)
            if let problem = model.problem { Text(problem).font(.callout).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    Task { if await model.correct(memory, to: text) { dismiss() } }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(text == memory.text || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear { text = memory.text ?? "" }
    }
}

struct HistoryView: View {
    @Environment(Model.self) private var model
    @Environment(\.dismiss) private var dismiss
    let memory: Memory
    @State private var versions: [Memory] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("History").font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(versions) { version in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(version.text ?? "").strikethrough(!version.isCurrent).textSelection(.enabled)
                            Text(version.saved, format: .dateTime).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 520, height: 320)
        .task { versions = await model.attempt { try await $0.history(of: memory.id) } ?? [] }
    }
}
