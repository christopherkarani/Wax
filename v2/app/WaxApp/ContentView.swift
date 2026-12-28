import SwiftUI

enum Section: String, CaseIterable, Identifiable {
    case recall, memories, checks

    var id: Self { self }
    var title: String {
        switch self {
        case .recall: "Recall"
        case .memories: "Memories"
        case .checks: "Checks"
        }
    }
    var symbol: String {
        switch self {
        case .recall: "magnifyingglass"
        case .memories: "tray.full"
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
            case .recall: RecallView()
            case .memories: MemoriesView()
            case .checks: ChecksView()
            }
        }
        .alert(
            "That did not work", isPresented: Binding(get: { model.problem != nil }, set: { if !$0 { model.problem = nil } })
        ) {
        } message: {
            Text(model.problem ?? "")
        }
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
            AddButtons()
        }
    }
}
