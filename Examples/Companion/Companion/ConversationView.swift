import SwiftUI
import Wax
import WaxUI

struct ConversationView: View {
    @State private var companion = Companion()
    @State private var draft = ""
    @State private var showsMemories = false

    var body: some View {
        NavigationStack {
            List(companion.lines) { line in
                Text(line.text)
                    .foregroundStyle(line.isPerson ? .secondary : .primary)
                    .listRowSeparator(.hidden)
            }
            .listStyle(.plain)
            .overlay {
                if companion.lines.isEmpty {
                    ContentUnavailableView(
                        "Tell me about you",
                        systemImage: "bubble.left.and.text.bubble.right",
                        description: Text("I'll still know it next time.")
                    )
                }
            }
            .navigationTitle("Companion")
            .toolbar {
                Button("What you know about me", systemImage: "person.text.rectangle") { showsMemories = true }
            }
            .safeAreaInset(edge: .bottom) {
                TextField("Say something", text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(send)
                    .disabled(companion.isAnswering)
                    .padding()
            }
            .sheet(isPresented: $showsMemories) { MemoriesSheet() }
        }
    }

    private func send() {
        let message = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { return }
        draft = ""
        Task { await companion.send(message) }
    }
}

private struct MemoriesSheet: View {
    @State private var memory: Memory?

    var body: some View {
        NavigationStack {
            if let memory {
                MemoryScreen(memory)
            } else {
                ProgressView()
            }
        }
        .task { memory = try? await AppMemory.shared.value }
    }
}
