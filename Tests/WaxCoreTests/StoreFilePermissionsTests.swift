import Foundation
import Testing
@testable import WaxCore

private func mode(of url: URL) throws -> Int {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    return try #require(attributes[.posixPermissions] as? NSNumber).intValue & 0o777
}

private func setMode(_ mode: Int, of url: URL) throws {
    try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: mode)], ofItemAtPath: url.path)
}

@Test func onlyTheOwnerCanReadANewStore() async throws {
    try await TempFiles.withTempFile { url in
        let wax = try await Wax.create(at: url)
        try await wax.close()
        #expect(try mode(of: url) == 0o600)
    }
}

@Test(arguments: [(0o644, 0o600), (0o640, 0o640), (0o600, 0o600), (0o664, 0o664)])
func onlyThePermissionsWaxUsedToSetAreTightened(before: Int, after: Int) throws {
    try TempFiles.withTempFile { url in
        try Data("store".utf8).write(to: url)
        try setMode(before, of: url)
        try StoreFilePermissions.tightenFormerDefault(at: url)
        #expect(try mode(of: url) == after)
    }
}

@Test func tighteningAMissingStoreDoesNothing() throws {
    try TempFiles.withTempFile { url in
        try StoreFilePermissions.tightenFormerDefault(at: url)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }
}

/// Compaction writes a new file and moves it over the store. An owner who shares the store
/// with a group on purpose keeps it shared.
@Test(arguments: [nil, "previous.wax"] as [String?])
func replacingAStoreKeepsThePermissionsItsOwnerChose(backupName: String?) throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("store.wax")
    let replacement = directory.appendingPathComponent("candidate.wax")
    try Data("old".utf8).write(to: url)
    try setMode(0o640, of: url)
    try Data("new".utf8).write(to: replacement)
    try setMode(0o600, of: replacement)

    try FileReplacement.replaceItem(at: url, with: replacement, backupName: backupName)

    #expect(try Data(contentsOf: url) == Data("new".utf8))
    #expect(try mode(of: url) == 0o640)
}
