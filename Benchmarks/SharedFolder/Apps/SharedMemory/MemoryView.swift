import SwiftUI
import UniformTypeIdentifiers
import Wax

struct MemoryView: View {
    let model: MemoryModel
    @State private var draft = ""
    @State private var query = ""
    @State private var isPickingFolder = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        NavigationStack {
            List {
                if let error = model.error {
                    Text(error).foregroundStyle(.red).accessibilityIdentifier("error")
                }
                own
                others
                search
                folder
            }
            .navigationTitle(model.appName)
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            await model.refresh()
        }
        .fileImporter(isPresented: $isPickingFolder, allowedContentTypes: [.folder]) { result in
            guard case .success(let url) = result else { return }
            Task { await model.join(url) }
        }
    }

    private var own: some View {
        Section("What \(model.appName) knows") {
            ForEach(model.facts) { fact in
                Toggle(isOn: Binding(
                    get: { model.sharing?.sharedIDs.contains(fact.id) == true },
                    set: { isShared in Task { await model.setShared(isShared, fact.id) } }
                )) {
                    Text(fact.text)
                }
                .disabled(model.sharing == nil)
                .contextMenu { forgetButton(fact.id) }
            }
            TextField("Something to remember", text: $draft)
                .accessibilityIdentifier("draft")
                .onSubmit {
                    let text = draft
                    draft = ""
                    Task { await model.learn(text) }
                }
        }
    }

    private var others: some View {
        Section("What other apps say") {
            ForEach(model.claims) { claim in
                VStack(alignment: .leading) {
                    Text(claim.text)
                    Text("Learned by \(claim.appName)").font(.caption).foregroundStyle(.secondary)
                }
                .contextMenu { forgetButton(claim.id) }
            }
        }
    }

    private var search: some View {
        Section("Search") {
            TextField("Question", text: $query)
                .accessibilityIdentifier("question")
                .onSubmit { Task { await model.search(query) } }
            ForEach(model.found) { item in
                Label(item.text, systemImage: item.isClaim ? "quote.bubble" : "brain")
            }
        }
    }

    private var folder: some View {
        Section {
            if let sharing = model.sharing {
                Text(sharing.problem ?? "Sharing through \(sharing.folder?.lastPathComponent ?? "a folder")")
                Button("Stop sharing") { Task { await model.leave() } }
            } else {
                Button("Share with other apps…") { isPickingFolder = true }
            }
            Button("Refresh") { Task { await model.refresh() } }
        } footer: {
            Text("Every app you give the folder can read what is switched on above.")
        }
    }

    private func forgetButton(_ id: MemoryID) -> some View {
        Button("Forget everywhere", systemImage: "trash", role: .destructive) {
            Task { await model.forget(id) }
        }
    }
}
