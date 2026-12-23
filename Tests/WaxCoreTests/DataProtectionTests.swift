import Foundation
import Testing
@testable import WaxCore

// The simulator reports no protection class for files, so these need a device.
#if (os(iOS) || os(watchOS) || os(tvOS) || os(visionOS)) && !targetEnvironment(simulator)
@Test func waxFileSetsCompleteProtection() async throws {
    let url = TempFiles.uniqueURL()
    defer { try? FileManager.default.removeItem(at: url) }

    let wax = try await Wax.create(at: url)
    try await wax.close()

    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    let protection = attributes[.protectionKey] as? FileProtectionType
    #expect(protection == .complete)
}

/// Stores written before the class was configurable are `.complete`; opening converts them.
@Test func openingConvertsTheProtectionOfAnExistingFile() async throws {
    let url = TempFiles.uniqueURL()
    defer { try? FileManager.default.removeItem(at: url) }
    func protection() throws -> FileProtectionType? {
        try FileManager.default.attributesOfItem(atPath: url.path)[.protectionKey] as? FileProtectionType
    }

    try await Wax.create(at: url).close()
    try #require(try protection() == .complete)

    let options = WaxOptions(fileProtection: .completeUntilFirstUserAuthentication)
    try await Wax.open(at: url, options: options).close()
    #expect(try protection() == .completeUntilFirstUserAuthentication)
}
#endif

@Test func waxFileIsReadableAfterCreate() async throws {
    let url = TempFiles.uniqueURL()
    defer { try? FileManager.default.removeItem(at: url) }

    let wax = try await Wax.create(at: url)
    try await wax.close()

    #expect(FileManager.default.isReadableFile(atPath: url.path))
}
