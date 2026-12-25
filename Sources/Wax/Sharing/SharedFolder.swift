import Foundation
import WaxCore

/// Files in a folder that a person picked and other apps write to.
struct SharedFolder: Sendable {
    let url: URL
    private let access: Access

    /// Keeps the sandbox's permission for the folder while it is in use.
    private final class Access: Sendable {
        let url: URL
        let isScoped: Bool

        init(_ url: URL) {
            self.url = url
            #if canImport(Darwin)
            isScoped = url.startAccessingSecurityScopedResource()
            #else
            isScoped = false
            #endif
        }

        deinit {
            #if canImport(Darwin)
            if isScoped { url.stopAccessingSecurityScopedResource() }
            #endif
        }
    }

    init(url: URL) {
        self.url = url
        self.access = Access(url)
    }

    // MARK: Remembering the folder

    /// Finds the folder again after a relaunch, also when it was renamed. On platforms without
    /// bookmarks, its path.
    static func bookmark(of url: URL) throws -> Data {
        #if os(macOS)
        // Only a sandboxed app can make a security-scoped one, and only it needs one.
        return try (try? url.bookmarkData(options: .withSecurityScope)) ?? url.bookmarkData()
        #elseif canImport(Darwin)
        return try url.bookmarkData()
        #else
        return Data(url.path.utf8)
        #endif
    }

    /// - Returns: The folder, and a new bookmark when the old one should be replaced.
    static func resolve(_ bookmark: Data) throws -> (folder: SharedFolder, renewed: Data?) {
        #if canImport(Darwin)
        var isStale = false
        #if os(macOS)
        let url = try (try? URL(resolvingBookmarkData: bookmark, options: .withSecurityScope, bookmarkDataIsStale: &isStale))
            ?? URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &isStale)
        #else
        let url = try URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &isStale)
        #endif
        let folder = SharedFolder(url: url)
        return (folder, isStale ? try? Self.bookmark(of: url) : nil)
        #else
        return (SharedFolder(url: URL(fileURLWithPath: String(decoding: bookmark, as: UTF8.self), isDirectory: true)), nil)
        #endif
    }

    // MARK: Files

    /// A folder in the Trash is not: a bookmark follows it there, but the person threw it away.
    var isAvailable: Bool {
        guard Set(url.pathComponents).isDisjoint(with: [".Trash", ".Trashes"]) else { return false }
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    /// Names of the bundles in the folder. A link is not one: it could point anywhere.
    func bundleNames() throws -> [String] {
        try FileManager.default.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ).filter { item in
            guard item.pathExtension == PortableBundle.fileExtension,
                  let values = try? item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
            return values.isDirectory == true && values.isSymbolicLink != true
        }.map(\.lastPathComponent).sorted()
    }

    /// Changes when any file of the bundle does.
    func fingerprint(of bundle: String) -> [String: FileStamp] {
        var stamps: [String: FileStamp] = [:]
        let paths = PortableBundle.writtenPaths + ["items/episode.jsonl"]
        for path in paths {
            let file = fileURL(path, in: bundle)
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path) else { continue }
            stamps[path] = FileStamp(
                modified: attributes[.modificationDate] as? Date,
                bytes: (attributes[.size] as? NSNumber)?.intValue,
                file: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
            )
        }
        return stamps
    }

    struct FileStamp: Equatable, Sendable {
        var modified: Date?
        var bytes: Int?
        var file: UInt64?
    }

    func read(_ bundle: String) throws -> PortableBundle.Contents {
        // Files are replaced one by one, so a read can fall between two of them.
        for _ in 0..<2 {
            if let contents = try? readOnce(bundle) { return contents }
            usleep(20_000)
        }
        return try readOnce(bundle)
    }

    private func readOnce(_ bundle: String) throws -> PortableBundle.Contents {
        try PortableBundle.read { path in
            let file = fileURL(path, in: bundle)
            // Neither a file nor its directory may be a link out of the bundle.
            for item in Set([file, file.deletingLastPathComponent()])
            where (try? FileManager.default.destinationOfSymbolicLink(atPath: item.path)) != nil {
                return nil
            }
            guard isDownloaded(file),
                  let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
                  attributes[.type] as? FileAttributeType == .typeRegular else { return nil }
            guard ((attributes[.size] as? NSNumber)?.intValue ?? 0) <= PortableBundle.maxFileBytes else {
                throw PortableBundle.ReadError.tooLarge
            }
            return try coordinate(reading: file) { try Data(contentsOf: $0) }
        }
    }

    /// Writes the files in order, and removes record files that are no longer part of the bundle.
    func write(_ files: [(path: String, data: Data)], to bundle: String) throws {
        let directory = url.appendingPathComponent(bundle, isDirectory: true)
        try coordinate(writing: directory) { directory in
            for sub in ["items", "audit"] {
                try FileManager.default.createDirectory(
                    at: directory.appendingPathComponent(sub, isDirectory: true),
                    withIntermediateDirectories: true
                )
            }
            for (path, data) in files {
                try data.write(to: directory.appendingPathComponent(path), options: .atomic)
            }
            // Anything else in there is not listed in the manifest.
            let written = Set(files.map(\.path))
            for sub in ["items", "audit"] {
                for name in try FileManager.default.contentsOfDirectory(atPath: directory.appendingPathComponent(sub).path)
                where !written.contains("\(sub)/\(name)") {
                    try FileManager.default.removeItem(at: directory.appendingPathComponent("\(sub)/\(name)"))
                }
            }
        }
    }

    private func fileURL(_ path: String, in bundle: String) -> URL {
        url.appendingPathComponent(bundle, isDirectory: true).appendingPathComponent(path)
    }

    /// iCloud Drive can list a file before its contents are here. Asks for them and does not
    /// wait: a search must work without a connection.
    private func isDownloaded(_ file: URL) -> Bool {
        #if canImport(Darwin)
        let values = try? file.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
        guard values?.isUbiquitousItem == true, values?.ubiquitousItemDownloadingStatus != .current else { return true }
        try? FileManager.default.startDownloadingUbiquitousItem(at: file)
        // An older copy is complete too; its checksums decide.
        return values?.ubiquitousItemDownloadingStatus == .downloaded
        #else
        return true
        #endif
    }

    private func coordinate<T>(reading item: URL, _ body: (URL) throws -> T) throws -> T {
        #if canImport(Darwin)
        var result: Result<T, any Error>?
        var failure: NSError?
        NSFileCoordinator().coordinate(readingItemAt: item, options: .withoutChanges, error: &failure) { url in
            result = Result { try body(url) }
        }
        if let failure { throw failure }
        guard let result else { throw CocoaError(.fileReadUnknown) }
        return try result.get()
        #else
        return try body(item)
        #endif
    }

    private func coordinate(writing item: URL, _ body: (URL) throws -> Void) throws {
        #if canImport(Darwin)
        var result: Result<Void, any Error>?
        var failure: NSError?
        NSFileCoordinator().coordinate(writingItemAt: item, options: .forMerging, error: &failure) { url in
            result = Result { try body(url) }
        }
        if let failure { throw failure }
        guard let result else { throw CocoaError(.fileWriteUnknown) }
        try result.get()
        #else
        try body(item)
        #endif
    }
}
