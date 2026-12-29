import SwiftUI

enum Section: String, CaseIterable, Identifiable {
    case ask, recall, memories, rules, connect, devices, teams, checks

    var id: Self { self }
    var title: String {
        switch self {
        case .ask: "Ask"
        case .recall: "Recall"
        case .memories: "Memories"
        case .rules: "Rules"
        case .connect: "Connect"
        case .devices: "Devices"
        case .teams: "Teams"
        case .checks: "Checks"
        }
    }
    var symbol: String {
        switch self {
        case .ask: "bubble.left.and.text.bubble.right"
        case .recall: "magnifyingglass"
        case .memories: "tray.full"
        case .rules: "checklist"
        case .connect: "point.3.connected.trianglepath.dotted"
        case .devices: "laptopcomputer.and.iphone"
        case .teams: "person.2"
        case .checks: "checkmark.shield"
        }
    }
}

struct ContentView: View {
    @Environment(Model.self) private var model
    @AppStorage("section") private var section = Section.recall

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            List(Section.allCases, selection: Binding(get: { section }, set: { section = $0 ?? section })) {
                Label($0.title, systemImage: $0.symbol)
            }
            .safeAreaInset(edge: .bottom) { StatusView().padding(12) }
            .navigationSplitViewColumnWidth(min: 190, ideal: 210)
        } detail: {
            switch section {
            case .ask: AskView()
            case .recall: RecallView()
            case .memories: MemoriesView()
            case .rules: RulesView()
            case .connect: ConnectView()
            case .devices: DevicesView()
            case .teams: TeamsView()
            case .checks: ChecksView()
            }
        }
        // These belong to the window and not to a memory in a list, which may go away meanwhile.
        .sheet(item: $model.sheet) { sheet in
            switch sheet {
            case .correct(let memory): CorrectView(memory: memory)
            case .history(let memory): HistoryView(memory: memory)
            case .share(let memory, let team): ShareView(memory: memory, team: team)
            }
        }
        .confirmationDialog(
            "Forget this for good?", isPresented: isThere(\.toForget), presenting: model.toForget
        ) { memory in
            Button("Forget", role: .destructive) { Task { await model.forget(memory) } }
        } message: { memory in
            Text(
                """
                “\((memory.text ?? "").prefix(200))”

                \(memory.team.map { "Everybody in the team \($0) loses it too." }
                    ?? "It and every older version of it are erased from the store, and also from your other devices and from teams if you shared it with them.") \
                This cannot be undone.
                """)
        }
        .alert("That did not work", isPresented: isThere(\.problem, and: model.sheet == nil)) {
        } message: {
            Text(model.problem ?? "")
        }
    }

    /// Whether something is there to be shown. Setting it to false takes it away.
    private func isThere<T>(_ what: ReferenceWritableKeyPath<Model, T?>, and also: Bool = true) -> Binding<Bool> {
        Binding(get: { model[keyPath: what] != nil && also }, set: { if !$0 { model[keyPath: what] = nil } })
    }
}

/// How much is in the store, and what it is busy with.
struct StatusView: View {
    @Environment(Model.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if model.isImporting {
                ProgressView().controlSize(.small)
            }
            if let news = model.news {
                Text(news)
            }
            if let stats = model.stats {
                if stats.unread > 0 {
                    ProgressView(value: Double(stats.current - min(stats.unread, stats.current)), total: Double(max(stats.current, 1)))
                    Text("Reading \(stats.unread.formatted()) more")
                }
                if let trouble = stats.trouble {
                    Label(trouble, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
                Text("\(stats.current.formatted()) memories, \(size(stats.logBytes + stats.indexBytes))")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .monospacedDigit()
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func size(_ bytes: Int) -> String {
        Int64(bytes).formatted(.byteCount(style: .file))
    }
}

/// What to show while the store is empty.
struct EmptyStoreView: View {
    var body: some View {
        ContentUnavailableView {
            Label("No memories yet", systemImage: "tray")
        } description: {
            Text("Everything stays on this Mac.")
        } actions: {
            VStack(spacing: 8) { AddButtons() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
