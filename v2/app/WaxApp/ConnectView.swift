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

    private static let everything = "*"
    private let remove = "claude mcp remove --scope user wax"

    /// What came back when an agent asked.
    private struct Seen {
        let text: String
        let isProblem: Bool
        let took: Double
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                if let command = Agent.command?.path(percentEncoded: false) {
                    part("Claude Code") {
                        Text("Run this once in Terminal. Every session you start after that can look things up in this store, and save to it.")
                        if command.contains("/AppTranslocation/") {
                            Text("First move Wax to your Applications folder and open it there. Where it is now, it is gone after you quit it.")
                                .foregroundStyle(.orange)
                        }
                        // Claude Code does not replace a server that it knows already.
                        Copyable("\(remove) 2>/dev/null; claude mcp add --scope user wax -- \(server(command).map(quoted).joined(separator: " "))")
                        Text("If you move the app, run it again. This takes it away: `\(remove)`")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    part("What an agent sees") {
                        Text("This starts the same server and asks it as an agent would. Below is every word that the agent gets.")
                        trial
                    }
                    part("Other apps") {
                        Text("Claude Desktop, Cursor and many others take a list of servers like this one in their settings.")
                        Copyable(settings(server(command)))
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
                .disabled(isAsking || question.isEmpty)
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
        guard !isAsking, !question.isEmpty else { return }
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

    /// How to start the server for this store.
    private func server(_ command: String) -> [String] {
        let store = model.folder == Model.usualFolder ? [] : ["--store", model.folder.path(percentEncoded: false)]
        return [command] + store + ["mcp"]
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
