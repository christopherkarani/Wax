import SwiftUI
import Wax

struct MemoriesView: View {
    @Environment(Model.self) private var model
    @State private var memories: [Memory] = []
    @State private var hasMore = false

    private struct Shown: Equatable {
        let place: Place
        let isOpen: Bool
    }

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            NewMemoryView(place: $model.shown)
            Divider()
            if model.stats?.current == 0 && model.teams.isEmpty {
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
        .task(id: Shown(place: model.shown, isOpen: model.wax != nil)) { await follow() }
    }

    private static let size = 100

    /// Shows the newest, and keeps doing so while others are added. Older ones that were loaded
    /// stay, so that the list does not jump.
    private func follow() async {
        guard model.wax != nil else { return }
        memories = []
        while !Task.isCancelled {
            let changes = model.changes
            if let newest = try? await page(), !Task.isCancelled {
                let isAll = newest.count < Self.size
                let older = isAll ? [] : memories.filter { $0.sequence < newest[newest.count - 1].sequence }
                if older.isEmpty { hasMore = !isAll }
                memories = newest + older
            }
            repeat { try? await Task.sleep(for: .seconds(1)) } while model.changes == changes && !Task.isCancelled
        }
    }

    private func more() async {
        guard let last = memories.last, let next = try? await page(before: last) else { return }
        if memories.last?.id == last.id {
            memories += next
            hasMore = next.count == Self.size
        }
    }

    private func page(before last: Memory? = nil) async throws -> [Memory] {
        guard let wax = model.wax else { return [] }
        return switch model.shown {
        case .everywhere: try await wax.memories(before: last, limit: Self.size)
        case .space(let space): try await wax.memories(in: space, before: last, limit: Self.size)
        case .team(let team): try await team.memories(before: last, limit: Self.size)
        }
    }
}

/// Where a new memory is written.
struct NewMemoryView: View {
    @Environment(Model.self) private var model
    /// The one that is shown, which a new memory goes to.
    @Binding var place: Place
    @State private var text = ""
    @State private var saved: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            TextField(prompt, text: $text, axis: .vertical)
                .textFieldStyle(.plain).font(.title3).lineLimit(1...8)
                .onSubmit(save)
            if let saved { Text(saved).font(.caption).foregroundStyle(.secondary).monospacedDigit() }
            PlaceMenu(place: $place)
            Button("Save", action: save)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(16)
    }

    private var prompt: String {
        if case .team(let team) = place { "Something for everybody in \(team.name)" } else { "Something to remember" }
    }

    private func save() {
        let place = place
        let new = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !new.isEmpty else { return }
        Task {
            let clock = ContinuousClock()
            let start = clock.now
            let id: Memory.ID? = await model.attempt {
                switch place {
                case .everywhere: try await $0.remember(new)
                case .space(let space): try await $0.remember(new, in: space)
                case .team(let team): try await team.remember(new)
                }
            }
            guard id != nil else { return }
            saved = "On disk after \(milliseconds((clock.now - start) / .milliseconds(1)))"
            if text.trimmingCharacters(in: .whitespacesAndNewlines) == new { text = "" }
        }
    }
}

/// Chooses a space, all of them, or a team.
struct PlaceMenu: View {
    @Environment(Model.self) private var model
    @Binding var place: Place

    var body: some View {
        Picker("Space", selection: $place) {
            Text("All spaces").tag(Place.everywhere)
            ForEach(model.spaces, id: \.name) { space in
                Text("\(space.title) (\(space.current.formatted()))").tag(Place.space(space.name))
            }
            if !model.teams.isEmpty {
                Divider()
                ForEach(model.teams) { Label($0.name, systemImage: "person.2").tag(Place.team($0)) }
            }
        }
        .labelsHidden().fixedSize()
        .help("Which project, other space or team to look in")
    }
}

/// Where a memory is from, in one line.
struct MemoryDetails: View {
    let memory: Memory

    var body: some View {
        Text(memory.speaker)
        if let team = memory.team { Label(team, systemImage: "person.2") }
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
            Button("Make It a Rule") { Task { await model.setRule(true, for: memory) } }
            if memory.team == nil {
                ForEach(model.teams) { team in
                    Button("Share with \(team.name)…") { model.sheet = .share(memory, team) }
                }
            }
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
            Text(
                "The old text stays in the history, but is no longer found."
                    + (memory.team.map { " This is so for everybody in the team \($0)." } ?? "")
            )
            .font(.caption).foregroundStyle(.secondary)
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
