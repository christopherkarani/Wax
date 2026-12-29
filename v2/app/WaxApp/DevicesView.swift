import AppKit
import SwiftUI
import Wax

/// The same memories on every device of the user.
struct DevicesView: View {
    @Environment(Model.self) private var model
    @State private var sharing: Sharing?
    @State private var isKnown = false
    /// What came of it, if the user asked to share now.
    @State private var news: String?
    @State private var isBusy = false
    @State private var isStopping = false
    @State private var isCodeShown = false
    @State private var toRemove: Device?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                if let sharing {
                    shared(sharing)
                } else if isKnown {
                    Text("Your memories can be the same on every Mac you use. They travel through a folder that a service such as iCloud Drive, Dropbox or Syncthing keeps the same everywhere, or through a small Wax server that you or a friend runs. All of it is encrypted, so neither can read them.")
                    StartView(isBusy: $isBusy) { sharing = $0 }
                    JoinView(isBusy: $isBusy) { sharing = $0 }
                }
            }
            .padding(16)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle("Devices")
        .task(id: model.wax != nil) {
            while !Task.isCancelled {
                if !isBusy { await look() }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    @ViewBuilder private func shared(_ sharing: Sharing) -> some View {
        if let trouble = sharing.trouble {
            Label(trouble, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).textSelection(.enabled)
        }
        VStack(alignment: .leading, spacing: 10) {
            Text("Devices").font(.title3.weight(.semibold))
            ForEach(sharing.devices) { device in
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(name(of: device, in: sharing))
                        Text(device.state).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if !device.isHere {
                        Button("Remove…") { toRemove = device }.controlSize(.small)
                    }
                }
                .padding(12)
                .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10))
            }
            HStack(spacing: 12) {
                Button("Share Now") { share() }.disabled(isBusy)
                if isBusy { ProgressView().controlSize(.small) }
                if let news { Text(news).foregroundStyle(.secondary) }
            }
            Text("This also happens by itself, a few seconds after something is new while this app is open, and after every answer of a connected agent.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .confirmationDialog(
            "Remove \(toRemove?.name ?? "") from the list?", isPresented: Binding(get: { toRemove != nil }, set: { if !$0 { toRemove = nil } }),
            presenting: toRemove
        ) { device in
            Button("Remove", role: .destructive) { change { try await $0.remove(device) } }
        } message: { _ in
            Text("It keeps its memories and the code, so it is on the list again if it comes back. If someone else has it now, stop sharing on all your devices, \(sharing.place.isFileURL ? "delete the folder " : "")and start again. That gives you a new code.")
        }
        VStack(alignment: .leading, spacing: 10) {
            Text("Add a Device").font(.title3.weight(.semibold))
            Text("Open Wax there, choose the same \(sharing.place.isFileURL ? "folder" : "server") on this page, and enter this code. Whoever has both can read your memories.")
            if isCodeShown {
                Copyable(sharing.code)
            } else {
                Button("Show Code") { isCodeShown = true }
            }
            HStack(spacing: 12) {
                Text(short(sharing.place)).font(.callout.monospaced()).textSelection(.enabled)
                if sharing.place.isFileURL {
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([sharing.place]) }
                        .controlSize(.small)
                }
            }
        }
        Button("Stop Sharing…") { isStopping = true }
            .disabled(isBusy)
            .confirmationDialog("Stop sharing on this Mac?", isPresented: $isStopping) {
                Button("Stop Sharing", role: .destructive) { stop() }
            } message: {
                Text(
                    sharing.place.isFileURL
                        ? "All memories stay here, in the folder and on your other devices."
                        : "All memories stay here and on your other devices. If there is no other one, the server deletes what it has.")
            }
    }

    /// Another one with the name of this Mac may be from before a backup was restored, or is a clone.
    private func name(of device: Device, in sharing: Sharing) -> String {
        !device.isHere && device.name == sharing.name ? "\(device.name) (another copy)" : device.name
    }

    private func look() async {
        guard let wax = model.wax else { return }
        do { (sharing, isKnown) = (try await wax.sharing(), true) } catch {}
    }

    private func share() {
        isBusy = true
        news = nil
        Task {
            // Nil if it did not work, which the window says, and also if there was no time for all of it.
            if let done = await model.attempt({ try await $0.sync() }) {
                news = done?.news ?? "There is more to share. It goes on by itself."
            }
            await look()
            isBusy = false
        }
    }

    private func stop() {
        change {
            if try await !$0.stopSharing() {
                news = "The server could not be reached. It hears of this later, while Wax is open."
            }
        }
    }

    private func change(_ work: @escaping (WaxStore) async throws -> Void) {
        isBusy = true
        news = nil
        Task {
            await model.attempt(work)
            await look()
            isBusy = false
        }
    }
}

/// Where to begin on the first device.
private struct StartView: View {
    @Environment(Model.self) private var model
    @Binding var isBusy: Bool
    let done: (Sharing) -> Void
    @State private var place = iCloudFolder

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Share from This Mac").font(.title3.weight(.semibold))
            Text("Begin here on the first of your devices. You get a code for the others.")
            PlacePicker(place: $place, prompt: "It needs a folder of its own.")
            Button("Start Sharing") {
                guard let place else { return }
                isBusy = true
                Task {
                    if let new = await model.attempt({ try await $0.share(through: place, as: thisMac) }) { done(new) }
                    isBusy = false
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(isBusy || place == nil)
        }
    }
}

/// Where to go on with the others.
private struct JoinView: View {
    @Environment(Model.self) private var model
    @Binding var isBusy: Bool
    let done: (Sharing) -> Void
    @State private var place = iCloudFolder
    @State private var code = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Join Another Device").font(.title3.weight(.semibold))
            Text("Another device shares its memories already. Both keep all they have.")
            PlacePicker(place: $place, prompt: "Choose the same folder as there.")
            HStack(spacing: 12) {
                TextField("Code", text: $code, prompt: Text("The code from the other device"))
                    .textFieldStyle(.roundedBorder).font(.body.monospaced()).frame(maxWidth: 380)
                    .onSubmit(join)
                Button("Join", action: join).disabled(isBusy || place == nil || code.isEmpty)
            }
        }
    }

    private func join() {
        guard let place, !code.isEmpty, !isBusy else { return }
        isBusy = true
        Task {
            if let new = await model.attempt({ try await $0.join(place, code: code, as: thisMac) }) { done(new) }
            isBusy = false
        }
    }
}
