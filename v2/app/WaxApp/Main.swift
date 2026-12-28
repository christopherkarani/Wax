import SwiftUI

@main
enum Start {
    @MainActor static func main() {
        // For most Macs "wax" and "Wax" are the same name, but who starts `MacOS/wax` wants the command.
        if let name = CommandLine.arguments.first, URL(filePath: name).lastPathComponent == "wax" {
            let command = Bundle.main.bundleURL.appending(path: "Contents/Helpers/wax").path
            var arguments = CommandLine.arguments.map { strdup($0) } + [nil]
            execv(command, &arguments)
            perror(command)
            exit(1)
        }
        TheApp.main()
    }
}

struct TheApp: App {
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
