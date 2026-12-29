import AppKit
import Checks
import SwiftUI

/// Whether a language model writes notes about conversations.
struct NotesView: View {
    @Environment(Model.self) private var model
    @State private var state: NoteWriter.State?
    @State private var problem: String?
    @State private var isWorking = false
    @State private var perDay = 20

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("When you ask how something went over many weeks, or in what order, there is no room for all that was said. A few lines about each conversation say what it came to. \(writer) can write them when a conversation is over.")
            Toggle("Have \(writer) write notes, with your account", isOn: Binding(get: { state?.isOn == true }, set: { turn($0) }))
                .disabled(state == nil || state?.there == false && state?.isOn != true || isWorking)
            if state?.there == false { Text("Claude Code is not on this Mac.").foregroundStyle(.secondary) }
            Text("For that, \(writer) gets to read them. Nothing else is told about it, and it can do nothing but answer. If you forget something, Wax erases the notes about it as well, but it cannot erase what others keep of what they were sent.")
                .font(.callout).foregroundStyle(.secondary)
            if let state {
                if state.isOn {
                    Picker("At most", selection: Binding(get: { perDay }, set: { perDay = $0; turn(true) })) {
                        ForEach(Set([5, 20, 50, 200, perDay]).sorted(), id: \.self) { Text("\($0) requests a day").tag($0) }
                    }
                    .fixedSize()
                    .disabled(isWorking)
                }
                HStack(spacing: 12) {
                    Text(summary(state)).monospacedDigit()
                    if state.wanted > 0, state.there {
                        Button("Write \(min(state.wanted, 10)) Now") { change { try await $0.write(most: 10) } }
                            .disabled(isWorking)
                    }
                    if isWorking { ProgressView().controlSize(.small) }
                }
                if let trouble = state.trouble {
                    Text("The last time, this did not work: \(trouble)").foregroundStyle(.orange).textSelection(.enabled)
                }
            }
            if let problem { Text(problem).foregroundStyle(.red).textSelection(.enabled) }
        }
        .task(id: Shown(folder: model.folder, changes: model.changes)) { await look() }
    }

    private struct Shown: Equatable {
        let folder: URL
        let changes: Int
    }

    private var writer: String { state?.with.map { "“\($0)”" } ?? "Claude Code" }

    private func summary(_ state: NoteWriter.State) -> String {
        let written = state.written == 1 ? "There is 1 note" : "There are \(state.written.formatted()) notes"
        switch state.wanted {
        case 0: return written + ", and none is missing."
        case 1: return written + ", and 1 part of a conversation is without one."
        default: return written + ", and \(state.wanted.formatted()) parts of conversations are without one."
        }
    }

    private func turn(_ on: Bool) {
        let with = state?.with
        change { on ? try await $0.turnOn(perDay: perDay, with: with) : try await $0.turnOff() }
    }

    private func look() async {
        let folder = model.folder
        let (now, trouble): (NoteWriter.State?, String?)
        do { (now, trouble) = (try await NoteWriter(store: folder).state(), nil) } catch {
            (now, trouble) = (nil, error.localizedDescription)
        }
        // Perhaps another store was opened in the meantime.
        guard folder == model.folder else { return }
        state = now
        if let now { perDay = now.perDay }
        if !isWorking { problem = trouble }
    }

    private func change(_ change: @escaping (NoteWriter) async throws -> Void) {
        isWorking = true
        problem = nil
        Task {
            var trouble: String?
            do { try await change(NoteWriter(store: model.folder)) } catch { trouble = error.localizedDescription }
            await look()
            if let trouble { problem = trouble }
            isWorking = false
        }
    }
}
