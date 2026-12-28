import AppKit
import Checks
import SwiftUI
import Wax

/// How to give the store to AI agents, and what they get to read from it.
struct ConnectView: View {
    @Environment(Model.self) private var model
    @AppStorage("tried") private var question = ""
    @State private var project = everything
    @State private var seen: Seen?
    @State private var isAsking = false
    @State private var claude: ClaudeCode.State?
    @State private var problem: String?
    @State private var isChanging = false
    @State private var isReplacing = false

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
                    part("Claude Code") {
                        if command.contains("/AppTranslocation/") {
                            Text("First move Wax to your Applications folder and open it there. Where it is now, it is gone after you quit it.")
                                .foregroundStyle(.orange)
                        } else {
                            claudeCode(command)
                        }
                    }
                    part("What an agent sees") {
                        Text("This starts the same server and asks it as an agent would. Below is every word that the agent gets. Without a question, it gets how your latest conversations ended.")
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
        .task { if !question.isEmpty { await ask() } }
        .task(id: model.folder) { await look() }
        // Something else may have changed it in the meantime.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await look() }
        }
    }

    @ViewBuilder private func claudeCode(_ command: String) -> some View {
        if claude?.isConnected == true {
            Label("Connected. Conversations that begin from now on are saved in this store.", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        }
        if claude?.off == true {
            Text("All hooks are turned off in the settings of Claude Code, so it cannot save anything. Take disableAllHooks out of them.")
                .foregroundStyle(.orange)
        } else if claude?.elsewhere == true {
            Text("Claude Code is connected to another copy of Wax or to another store. Connect it to use this one instead.")
                .foregroundStyle(.orange)
        }
        Text("Once connected, Claude Code saves every conversation here by itself, and begins each new one with how the last ones about the same project ended. Its agent can look up more, save, correct and erase. Passwords and keys are left out, and so is anything you write between <private> and </private>.")
        if let other = claude?.other {
            Text("Claude Code already has something else called wax. Connecting puts this in its place:")
            Text(other).font(.callout.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
        }
        HStack(spacing: 12) {
            if claude?.isConnected != true {
                Button("Connect") {
                    if claude?.other == nil { change { try await $0.connect() } } else { isReplacing = true }
                }
                .buttonStyle(.borderedProminent)
                .disabled(claude?.there != true)
            }
            if claude?.any == true {
                Button("Disconnect") { change { try await $0.disconnect() } }
            }
            if isChanging { ProgressView().controlSize(.small) }
            if claude?.there == false { Text("Claude Code is not on this Mac.").foregroundStyle(.secondary) }
        }
        .disabled(isChanging)
        .confirmationDialog("Replace the other Wax in Claude Code?", isPresented: $isReplacing) {
            Button("Replace") { change { try await $0.connect(replacing: true) } }
        } message: {
            Text("Its memories stay where they are, but Claude Code no longer uses them.")
        }
        if let problem { Text(problem).foregroundStyle(.red).textSelection(.enabled) }
        DisclosureGroup("The same in Terminal") {
            VStack(alignment: .leading, spacing: 10) {
                Copyable((([command] + store).map(quoted) + ["connect claude-code"]).joined(separator: " "))
                Text("This adds four hooks to the settings of Claude Code, and a server called wax. With disconnect instead of connect, it takes them away again. If you move the app, connect again.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            .padding(.top, 6)
        }
    }

    private func look() async {
        let folder = model.folder
        let (state, trouble): (ClaudeCode.State?, String?)
        do { (state, trouble) = (try await setup.state(), nil) } catch { (state, trouble) = (nil, error.localizedDescription) }
        // Perhaps another store was opened in the meantime.
        guard folder == model.folder else { return }
        claude = state
        if !isChanging { problem = trouble }
    }

    private func change(_ change: @escaping (ClaudeCode) async throws -> Void) {
        isChanging = true
        problem = nil
        Task {
            do { try await change(setup) } catch { problem = error.localizedDescription }
            await look()
            isChanging = false
        }
    }

    private var setup: ClaudeCode { ClaudeCode(store: model.folder == Model.usualFolder ? nil : model.folder) }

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
        HStack(spacing: 12) {
            TextField("Ask about anything in the store", text: $question)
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
            let text = try await agent.call("recall", ["question": question, "project": project])
            seen = Seen(text: text, isProblem: false, took: (clock.now - start) / .milliseconds(1))
        } catch {
            seen = Seen(text: error.localizedDescription, isProblem: true, took: (clock.now - start) / .milliseconds(1))
        }
    }

    /// A word the way a shell wants it.
    private func quoted(_ word: String) -> String {
        let plain = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "/._-"))
        if word.unicodeScalars.allSatisfy(plain.contains) { return word }
        return "'" + word.replacing("'", with: "'\\''") + "'"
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

/// Something to paste elsewhere.
private struct Copyable: View {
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
