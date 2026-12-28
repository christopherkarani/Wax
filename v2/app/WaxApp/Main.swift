import SwiftUI

@main
struct Main: App {
    @State private var model = Model()

    var body: some Scene {
        Window("Wax", id: "wax") {
            ContentView()
                .environment(model)
                .frame(minWidth: 720, minHeight: 440)
                .task { await model.run() }
        }
        .defaultSize(width: 1000, height: 700)
        .commands {
            CommandGroup(replacing: .newItem) {
                AddButtons().environment(model)
                Divider()
                Button("Show Store in Finder") { model.showInFinder() }
            }
        }
    }
}

/// The ways to bring many memories in at once.
struct AddButtons: View {
    @Environment(Model.self) private var model

    var body: some View {
        Button("Import Claude Code Conversations") { model.importConversations(of: .claudeCode) }
        Button("Import Codex Conversations") { model.importConversations(of: .codex) }
        Button("Import from Wax 1") { model.importWax1() }
        Button("Add 40 Example Memories") { model.addExamples() }
    }
}
