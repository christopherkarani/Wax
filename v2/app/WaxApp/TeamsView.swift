import AppKit
import SwiftUI
import Wax

/// What the user shares with other people.
struct TeamsView: View {
    @Environment(Model.self) private var model

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                Text("In a team, people share some of what they remember. Agents of all members find it, with the name of who said it. Nothing of yours is in a team until you put it there: choose the team under Memories to write something for it, or “Share with” in the menu of a memory. It is encrypted on its way.")
                ForEach(model.teams) { TeamView(team: $0) }
                BeginTeamView()
                JoinTeamView()
            }
            .padding(16)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle("Teams")
    }
}

/// One team: who is in it, and what can be done.
private struct TeamView: View {
    @Environment(Model.self) private var model
    @AppStorage("section") private var section = Section.teams
    let team: Team
    @State private var sharing: Sharing?
    @State private var news: String?
    @State private var isBusy = false
    @State private var trouble: String?
    @State private var isLeaving = false
    /// Why it may be too early to leave.
    @State private var unsent: String?
    @State private var isRenewing = false
    @State private var isRenewed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(team.name).font(.title3.weight(.semibold))
            if let trouble = trouble ?? sharing?.trouble {
                Label(trouble, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).textSelection(.enabled)
            }
            VStack(alignment: .leading, spacing: 8) {
                ForEach(sharing?.devices ?? []) { device in
                    HStack {
                        Text(device.isHere ? "\(device.name) (you)" : device.name)
                        Spacer()
                        Text(device.state).font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let sharing {
                    Text("Through \(short(sharing.place))").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
            .padding(12)
            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10))
            HStack(spacing: 12) {
                Button("Copy Invitation") { invite() }
                    .help("Give it only to who is to join, because whoever has it can read all that is in the team.")
                Button("Show Memories") {
                    model.shown = .team(team)
                    section = .memories
                }
                Button("Share Now") { share() }
                Menu("More") {
                    Button("Keep Somebody Out…") { isRenewing = true }
                    Button("Leave…", role: .destructive) { isLeaving = true }
                }
                .fixedSize()
                if isBusy { ProgressView().controlSize(.small) }
            }
            .disabled(isBusy)
            if let news { Text(news).foregroundStyle(.secondary) }
        }
        .confirmationDialog("Leave \(team.name)?", isPresented: $isLeaving) {
            Button("Leave", role: .destructive) { leave() }
        } message: {
            Text("What the team has is erased on this Mac. The others keep it, also what you shared. Your own memories stay.")
        }
        .confirmationDialog(
            "Leave \(team.name) anyway?", isPresented: Binding { unsent != nil } set: { if !$0 { unsent = nil } },
            presenting: unsent
        ) { _ in
            Button("Leave Anyway", role: .destructive) { leave(anyway: true) }
        } message: {
            Text("You are still in it, because \($0). If you leave now, that is lost.")
        }
        .sheet(isPresented: $isRenewing) {
            RenewView(team: team, place: sharing?.place) { copy($0, "The new invitation is copied. Give it to everybody who is to stay.") }
        }
        .task(id: model.changes) {
            while !Task.isCancelled {
                do {
                    let now = try await team.sharing()
                    if !Task.isCancelled { (sharing, trouble) = (now, nil) }
                } catch {
                    if !Task.isCancelled { trouble = error.localizedDescription }
                }
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private func leave(anyway: Bool = false) {
        isBusy = true
        news = nil
        Task {
            unsent = await model.leave(team, anyway: anyway)
            isBusy = false
        }
    }

    private func invite() {
        work { _ in try await team.invitation() } then: { invitation in
            let place = sharing?.place
            let more = place?.isFileURL == true ? " Also share the folder \(short(place!)) with them." : ""
            copy(invitation, "The invitation is copied. Whoever has it can read all that is in the team.\(more)")
        }
    }

    private func copy(_ invitation: String, _ then: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(invitation, forType: .string)
        news = then
    }

    private func share() {
        work { _ in try await team.sync() } then: {
            news = $0?.news ?? "There is more to share. It goes on by itself."
        }
    }

    private func work<T: Sendable>(_ what: @escaping (WaxStore) async throws -> T, then: @escaping (T) -> Void) {
        isBusy = true
        news = nil
        Task {
            if let done = await model.attempt(what) { then(done) }
            isBusy = false
        }
    }
}

/// Another code, and in a folder also another place, so that whoever does not get it is out.
private struct RenewView: View {
    @Environment(Model.self) private var model
    @Environment(\.dismiss) private var dismiss
    let team: Team
    let done: (String) -> Void
    @State private var place: URL?
    @State private var isBusy = false

    init(team: Team, place: URL?, done: @escaping (String) -> Void) {
        (self.team, self.done) = (team, done)
        // A server can stay the same.
        _place = State(initialValue: place?.isFileURL == false ? place : nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Keep Somebody Out of \(team.name)").font(.headline)
            Text("The team goes on with a new code. Everybody who is to stay needs the new invitation. Whoever does not get it keeps what is in the team now, and can still see what each of the others saves until that one has joined again. After that, nothing new.")
                .fixedSize(horizontal: false, vertical: true)
            if let place, !place.isFileURL {
                Text("Through \(short(place))").font(.callout.monospaced())
            } else {
                Text("It needs another folder, which only those who stay can open.")
                FolderPicker(folder: $place, prompt: "Choose an empty folder.")
            }
            if let problem = model.problem { Text(problem).font(.callout).foregroundStyle(.red) }
            HStack {
                Spacer()
                if isBusy { ProgressView().controlSize(.small) }
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Go On with a New Code") {
                    guard let place else { return }
                    isBusy = true
                    Task {
                        if let new = await model.attempt({ _ in try await team.renew(through: place) }) {
                            done(new)
                            dismiss()
                        }
                        isBusy = false
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(isBusy || place == nil)
            }
        }
        .padding(20)
        .frame(width: 520)
    }
}

private struct BeginTeamView: View {
    @Environment(Model.self) private var model
    @State private var name = ""
    @State private var me = NSFullUserName()
    @State private var place: URL?
    @State private var isBusy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Begin a Team").font(.title3.weight(.semibold))
            TextField("Name", text: $name, prompt: Text("What the team is called")).frame(maxWidth: 380)
            TextField("You", text: $me, prompt: Text("What the others call you")).frame(maxWidth: 380)
            PlacePicker(place: $place, prompt: "Choose an empty folder that you share with the others, for example in iCloud Drive or Dropbox.")
            Button("Begin") {
                guard let place else { return }
                isBusy = true
                Task {
                    if await model.attempt({ try await $0.beginTeam(name, as: me, through: place) }) != nil { name = "" }
                    isBusy = false
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(isBusy || place == nil || isBlank(name) || isBlank(me))
        }
        .textFieldStyle(.roundedBorder)
    }
}

private struct JoinTeamView: View {
    @Environment(Model.self) private var model
    @State private var invitation = ""
    @State private var me = NSFullUserName()
    @State private var folder: URL?
    @State private var isBusy = false
    @State private var moves: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Join a Team").font(.title3.weight(.semibold))
            TextField("Invitation", text: $invitation, prompt: Text("The invitation, which begins with wax-team-"))
                .font(.body.monospaced()).frame(maxWidth: 380)
            TextField("You", text: $me, prompt: Text("What the others call you")).frame(maxWidth: 380)
            HStack(spacing: 12) {
                FolderPicker(folder: $folder, prompt: "Choose the folder that the others share with you.")
                Text("Only if the team shares through a folder").font(.caption).foregroundStyle(.secondary)
            }
            Button("Join") { join() }
                .disabled(isBusy || isBlank(invitation) || isBlank(me))
        }
        .textFieldStyle(.roundedBorder)
        .confirmationDialog(
            "Go to another place with this team?",
            isPresented: Binding { moves != nil } set: { if !$0 { moves = nil } }, presenting: moves
        ) { _ in
            Button("Go There", role: .destructive) { join(anyway: true) }
        } message: { why in
            Text(why.prefix(1).uppercased() + why.dropFirst() + ".")
        }
    }

    private func join(anyway: Bool = false) {
        isBusy = true
        Task {
            let done = await model.join(invitation, as: me, folder: folder, anyway: anyway)
            if done.joined { (invitation, folder) = ("", nil) }
            moves = done.moves
            isBusy = false
        }
    }
}

private func isBlank(_ text: String) -> Bool {
    text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
}

/// Where a memory is copied to a team from.
struct ShareView: View {
    @Environment(Model.self) private var model
    @Environment(\.dismiss) private var dismiss
    let memory: Memory
    let team: Team
    @State private var others: [String] = []
    @State private var hasSecrets = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Share with \(team.name)").font(.headline)
            // All of it, because all of it will be seen.
            ScrollView {
                Text(memory.text ?? "").textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 240)
            HStack(spacing: 8) {
                if !memory.space.isEmpty, memory.space != "~" {
                    Label(Space.title(of: memory.space), systemImage: "folder")
                }
                Text(memory.at, format: .dateTime.year().month().day())
            }
            .font(.caption).foregroundStyle(.secondary)
            if hasSecrets {
                Label("There seems to be a password or a key in it.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
            Text(
                "Everybody in the team will find this, with the project and the day\(others.isEmpty ? "" : " (\(others.formatted()))"). If you forget it later, it goes away for the whole team."
            )
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let problem = model.problem { Text(problem).font(.callout).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Share") {
                    Task { if await model.attempt({ try await $0.share([memory.id], with: team) }) != nil { dismiss() } }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 520)
        .task { hasSecrets = (try? await model.wax?.hasSecrets(memory.text ?? "")) ?? false }
        .task { others = Set((try? await team.sharing())?.devices.filter { !$0.isHere }.map(\.name) ?? []).sorted() }
    }
}
