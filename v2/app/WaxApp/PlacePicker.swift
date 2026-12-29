import AppKit
import SwiftUI
import Wax

// What sharing with other devices and with other people has in common.

/// A folder, or the address of a server.
struct PlacePicker: View {
    @Binding var place: URL?
    let prompt: String
    @State private var isServer = false
    @State private var folder: URL?
    @State private var address = ""

    /// Begins with the folder that is there already.
    init(place: Binding<URL?>, prompt: String) {
        _place = place
        _folder = State(initialValue: place.wrappedValue)
        self.prompt = prompt
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Through", selection: $isServer) {
                Text("A Folder").tag(false)
                Text("A Wax Server").tag(true)
            }
            .pickerStyle(.segmented).fixedSize()
            if isServer {
                TextField("Address", text: $address, prompt: Text("https://wax.example.com"))
                    .textFieldStyle(.roundedBorder).font(.body.monospaced()).frame(maxWidth: 380)
                Text("If the server wants a key, put it in front, like https://key@wax.example.com.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                FolderPicker(folder: $folder, prompt: prompt)
            }
        }
        .onChange(of: isServer) { set() }
        .onChange(of: address) { set() }
        .onChange(of: folder) { set() }
    }

    private func set() {
        let url = URL(string: address.trimmingCharacters(in: .whitespaces))
        place = isServer ? url.flatMap { ["http", "https"].contains($0.scheme?.lowercased()) && $0.host() != nil ? $0 : nil } : folder
    }
}

struct FolderPicker: View {
    @Binding var folder: URL?
    let prompt: String

    var body: some View {
        HStack(spacing: 12) {
            Text(folder.map(short) ?? "No folder yet").font(.callout.monospaced())
                .foregroundStyle(folder == nil ? .secondary : .primary)
            Button("Choose…", action: choose).controlSize(.small)
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        (panel.canChooseFiles, panel.canChooseDirectories, panel.canCreateDirectories) = (false, true, true)
        (panel.message, panel.prompt) = (prompt, "Choose")
        if panel.runModal() == .OK { folder = panel.url }
    }
}

/// A folder in iCloud Drive, if the user has that.
var iCloudFolder: URL? {
    let drive = URL.homeDirectory.appending(path: "Library/Mobile Documents/com~apple~CloudDocs", directoryHint: .isDirectory)
    guard FileManager.default.fileExists(atPath: drive.path(percentEncoded: false)) else { return nil }
    return drive.appending(path: "Wax", directoryHint: .isDirectory)
}

var thisMac: String { Host.current().localizedName ?? "Mac" }

/// A folder as a person would name it, or an address.
func short(_ folder: URL) -> String {
    guard folder.isFileURL else { return folder.absoluteString }
    let path = folder.path(percentEncoded: false)
    let drive = URL.homeDirectory.appending(path: "Library/Mobile Documents/com~apple~CloudDocs/").path(percentEncoded: false)
    if path.hasPrefix(drive) { return "iCloud Drive/" + path.dropFirst(drive.count) }
    return (path as NSString).abbreviatingWithTildeInPath
}

extension Device {
    /// How far it is, in one line.
    var state: String {
        if isHere { return "This Mac" }
        if isUnreadable { return "What it has cannot be read now. Its file may still be on its way" }
        let left = [
            behind > 0 ? "\(behind.formatted()) to get" : nil,
            toForget > 0 ? "\(toForget.formatted()) to forget" : nil,
        ].compactMap(\.self)
        let heard = at.formatted(.relative(presentation: .named))
        return (left.isEmpty ? "Has everything" : left.joined(separator: ", ")) + ", last heard of \(heard)"
    }
}

extension Synced {
    var news: String {
        (sent + new + told + erased == 0
            ? "There was nothing new to send or to get" : "Sent \(sent.formatted()), got \(new.formatted())")
            + (told > 0 ? ", told the others to forget \(told.formatted())" : "")
            + (erased > 0 ? ", erased \(erased.formatted())" : "")
            + (waiting > 0 ? ". \(waiting.formatted()) files are still on their way" : "")
            + (damaged.isEmpty ? "" : ". Damaged files, which you can delete: " + damaged.map(\.lastPathComponent).formatted())
            + (isClean ? "" : ". Something that you had it forget may still be where it is shared")
    }
}
