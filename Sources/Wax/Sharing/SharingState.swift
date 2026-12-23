import Foundation
import WaxCore

/// What an app remembers about the folder it shares, in a file beside its store.
///
/// It stays out of the folder, where any app could change it: this is what decides which
/// memories leave the app. Losing it turns sharing off.
struct SharingState: Codable, Equatable, Sendable {
    struct SharedEntry: Codable, Equatable, Sendable {
        /// The version the person chose. Its later corrections are shared too.
        var id: MemoryID
        /// Every version this app has written to the folder.
        var writtenIDs: Set<MemoryID> = []
    }

    struct KnownApp: Codable, Equatable, Sendable {
        /// The key that signed its file when it was first seen. Another app that writes to the
        /// file cannot sign with it.
        var signer: String?
        /// An older copy put back would show what was forgotten since.
        var writtenAt: Date
        var isIgnored = false
    }

    var isOn = true
    /// See ``SharedFolder/bookmark(of:)``.
    var folder: Data
    var appName: String
    /// This app's own file in the folder.
    var fileName: String
    var signingKey: Data
    var lastWrittenAt: Date?
    var shared: [SharedEntry] = []
    /// What was forgotten here, for the other apps, by ID as the folder has it.
    var forgotten: [String: Date] = [:]
    /// What any app has said was forgotten. It never comes back, whatever a file says later.
    var forgottenElsewhere: Set<String> = []
    var apps: [String: KnownApp] = [:]
    /// When this store last had a claim of another app to show.
    var lastClaimAt: Date?

    static func load(from url: URL) throws -> SharingState? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try JSONDecoder().decode(SharingState.self, from: Data(contentsOf: url))
    }

    func save(to url: URL, protection: StoreFileProtection) throws {
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
        #if !os(iOS) && !os(watchOS) && !os(tvOS) && !os(visionOS)
        // It holds the signing key.
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        #endif
        try protection.apply(to: url)
    }
}
