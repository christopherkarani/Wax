import AppKit
import Checks
import SwiftUI
import Wax

/// How to give the store to AI agents, and what they get to read from it.
struct ConnectView: View {
    @Environment(Model.self) private var model
    @State private var project = everything
    @State private var seen: Seen?
    @State private var isAsking = false

    private static let everything = "*"

    /// What came back when an agent asked.
    private struct Seen {
        let text: String
        let isProblem: Bool
        let took: Double
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                if let command = Command.url?.path(percentEncoded: false) {
                    if command.contains("/AppTranslocation/") {
                        Text("First move Wax to your Applications folder and open it there. Where it is now, it is gone after you quit it.")
                            .foregroundStyle(.orange)
                    } else {
                        Text("Once connected, an agent saves every conversation here by itself, and begins each new one with how the last ones about the same project ended, whichever agent they were with. It can look up more, save, correct and erase. Passwords and keys are left out, and so is anything you write between <private> and </private>.")
                        ForEach(Setup.Kind.allCases, id: \.self) { kind in
                            part(kind.name) { SetupView(kind: kind, wax: [command] + store) }
                        }
                    }
                    part("Notes about long conversations") { NotesView() }
                    part("What an agent sees") {
                        Text("This starts the same server and asks it as an agent would. Below is every word that the agent gets: what fits best, in the order in which it was said. Without a question, it gets how your latest conversations ended.")
                        trial
                    }
                    part("Other apps") {
                        Text("Claude Desktop, Cursor and many others take a list of servers like this one in their settings.")
                        Copyable(settings([command] + store + ["mcp"]))
                    }
                } else {
                    Text("The wax command is missing from this app. Build it again with app/build.sh.")
                }
            }
            .padding(16)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle("Connect")
        .task { if !model.toTry.isEmpty { await ask() } }
    }

    /// How to tell the command which store this is, if it would not know.
    private var store: [String] {
        model.folder == Model.usualFolder ? [] : ["--store", model.folder.path(percentEncoded: false)]
    }

    private func part(_ title: String, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.title3.weight(.semibold))
            content().fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var trial: some View {
        @Bindable var model = model
        HStack(spacing: 12) {
            TextField("Ask about anything in the store", text: $model.toTry)
                .textFieldStyle(.roundedBorder)
                .onSubmit { Task { await ask() } }
            Picker("Project", selection: $project) {
                Text("All projects").tag(Self.everything)
                ForEach(model.spaces.filter { !$0.name.isEmpty }, id: \.name) { Text($0.title).tag($0.name) }
            }
            .labelsHidden()
            .frame(maxWidth: 180)
            Button("Ask") { Task { await ask() } }
                .disabled(isAsking)
        }
        if let seen {
            Text(seen.text)
                .font(.callout.monospaced())
                .foregroundStyle(seen.isProblem ? AnyShapeStyle(.red) : AnyShapeStyle(.primary))
                .textSelection(.enabled)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10))
            Text("\(milliseconds(seen.took)), starting the server included")
                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
        }
    }

    private func ask() async {
        guard !isAsking else { return }
        isAsking = true
        defer { isAsking = false }
        let clock = ContinuousClock()
        let start = clock.now
        do {
            let agent = try Agent(store: model.folder, in: .homeDirectory)
            _ = try await agent.connect()
            let text = try await agent.call("recall", ["question": model.toTry, "project": project])
            seen = Seen(text: text, isProblem: false, took: (clock.now - start) / .milliseconds(1))
        } catch {
            seen = Seen(text: error.localizedDescription, isProblem: true, took: (clock.now - start) / .milliseconds(1))
        }
    }

    private func settings(_ server: [String]) -> String {
        struct Settings: Encodable {
            struct Server: Encodable {
                let command: String
                let args: [String]
            }
            let mcpServers: [String: Server]
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes, .sortedKeys]
        let settings = Settings(mcpServers: ["wax": .init(command: server[0], args: Array(server.dropFirst()))])
        return (try? encoder.encode(settings)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }
}

/// Whether an agent uses the store, and buttons to change that.
private struct SetupView: View {
    let kind: Setup.Kind
    /// The words that start the command for the store.
    let wax: [String]
    @Environment(Model.self) private var model
    @State private var state: Setup.State?
    @State private var problem: String?
    @State private var isChanging = false
    @State private var isReplacing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if state?.isConnected == true, state?.asks != true {
                Label("Connected. Conversations that begin from now on are saved in this store.", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            }
            if state?.off == true {
                Text(kind == .codex
                    ? "All hooks are turned off in the settings of Codex, so it cannot save anything. Take hooks = false out of them."
                    : "All hooks are turned off in the settings of Claude Code, so it cannot save anything. Take disableAllHooks out of them.")
                    .foregroundStyle(.orange)
            } else if state?.elsewhere == true {
                Text("\(kind.name) is connected to another copy of Wax or to another store. Connect it to use this one instead.")
                    .foregroundStyle(.orange)
            } else if state?.asks == true {
                Text("One more step: start \(kind.name). It asks whether it may run the hooks of Wax. Choose to trust them, and it saves conversations from then on.")
                    .foregroundStyle(.orange)
            }
            if let other = state?.other {
                Text(
                    state?.isWax1 == true
                        ? "\(kind.name) still uses Wax 1. Connecting puts this in its place."
                        : "\(kind.name) already has something else called wax. Connecting puts this in its place.")
                DisclosureGroup("What it uses now") {
                    Text(other).font(.callout.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 6)
                }
            }
            HStack(spacing: 12) {
                if state?.isConnected != true {
                    Button("Connect") {
                        if state?.other == nil { change { try await $0.connect() } } else { isReplacing = true }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(state?.there != true)
                }
                if state?.any == true {
                    Button("Disconnect") { change { try await $0.disconnect() } }
                }
                if isChanging { ProgressView().controlSize(.small) }
                if state?.there == false { Text("\(kind.name) is not on this Mac.").foregroundStyle(.secondary) }
            }
            .disabled(isChanging)
            .confirmationDialog("Replace the other Wax in \(kind.name)?", isPresented: $isReplacing) {
                Button("Replace") { change { try await $0.connect(replacing: true) } }
            } message: {
                Text("Its memories stay where they are, but \(kind.name) no longer uses them.")
            }
            if let problem { Text(problem).foregroundStyle(.red).textSelection(.enabled) }
            DisclosureGroup("The same in Terminal") {
                VStack(alignment: .leading, spacing: 10) {
                    Copyable((wax.map(quoted) + ["connect", kind.rawValue]).joined(separator: " "))
                    Text("This adds hooks to the settings of \(kind.name), and a server called wax. With disconnect instead of connect, it takes them away again. If you move the app, connect again.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                .padding(.top, 6)
            }
        }
        .task(id: model.folder) { await look() }
        // Something else may have changed it in the meantime.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await look() }
        }
    }

    private var setup: Setup { Setup(kind, store: model.folder == Model.usualFolder ? nil : model.folder) }

    private func look() async {
        let folder = model.folder
        let (now, trouble): (Setup.State?, String?)
        do { (now, trouble) = (try await setup.state(), nil) } catch { (now, trouble) = (nil, error.localizedDescription) }
        // Perhaps another store was opened in the meantime.
        guard folder == model.folder else { return }
        state = now
        if !isChanging { problem = trouble }
    }

    private func change(_ change: @escaping (Setup) async throws -> Void) {
        isChanging = true
        problem = nil
        Task {
            var trouble: String?
            do { try await change(setup) } catch { trouble = error.localizedDescription }
            await look()
            if let trouble { problem = trouble }
            isChanging = false
        }
    }

    /// A word the way a shell wants it.
    private func quoted(_ word: String) -> String {
        let plain = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "/._-"))
        if word.unicodeScalars.allSatisfy(plain.contains) { return word }
        return "'" + word.replacing("'", with: "'\\''") + "'"
    }
}

/// Something to paste elsewhere.
struct Copyable: View {
    let text: String
    @State private var isCopied = false

    init(_ text: String) { self.text = text }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Text(text).font(.callout.monospaced()).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(isCopied ? "Copied" : "Copy", systemImage: isCopied ? "checkmark" : "doc.on.doc") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                isCopied = true
            }
            .labelStyle(.iconOnly)
            .help("Copy")
        }
        .padding(12)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10))
        .task(id: isCopied) {
            guard isCopied else { return }
            try? await Task.sleep(for: .seconds(2))
            isCopied = false
        }
    }
}
