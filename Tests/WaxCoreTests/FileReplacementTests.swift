import Foundation
import Testing
@testable import WaxCore

@Test(arguments: [nil, "previous.wax"] as [String?])
func replacingAFileLeavesTheNewOneAndTheBackupAskedFor(backupName: String?) throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("store.wax")
    let replacement = directory.appendingPathComponent("candidate.wax")
    try Data("old".utf8).write(to: url)
    try Data("new".utf8).write(to: replacement)

    try FileReplacement.replaceItem(at: url, with: replacement, backupName: backupName)

    #expect(try Data(contentsOf: url) == Data("new".utf8))
    let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
    #expect(Set(names) == Set(["store.wax", backupName].compactMap { $0 }))
    if let backupName {
        #expect(try Data(contentsOf: directory.appendingPathComponent(backupName)) == Data("old".utf8))
    }
}
