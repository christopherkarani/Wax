import Foundation
import Testing
@testable import WaxCore

/// Creating a store syncs its empty TOC and footer before it writes the header. A process
/// killed in between used to leave a file that no later open could read.
@Suite struct InterruptedCreationTests {
    private static let walSize: UInt64 = 64 * 1024
    private static let headerRegion = 0..<Int(Constants.headerRegionSize)

    @Test func openFinishesAStoreWhoseHeaderWasNeverWritten() async throws {
        try await TempFiles.withTempFile { url in
            let whole = try await Self.newStoreBytes(at: url)
            var stopped = whole
            stopped.resetBytes(in: Self.headerRegion)
            try stopped.write(to: url)

            try await Self.expectOpensAndSaves(url)
            // The size the store was created with is kept.
            let header = try await Self.walSize(of: url)
            #expect(header == Self.walSize)
        }
    }

    @Test func openFinishesAStoreWhoseLengthAloneReachedTheDisk() async throws {
        try await TempFiles.withTempFile { url in
            let whole = try await Self.newStoreBytes(at: url)
            try Data(count: whole.count).write(to: url)
            try await Self.expectOpensAndSaves(url)
        }
    }

    @Test func openFinishesAnEmptyFile() async throws {
        try await TempFiles.withTempFile { url in
            try Data().write(to: url)
            try await Self.expectOpensAndSaves(url)
        }
    }

    /// A lost header on a store that holds something must stay an error, with every byte kept.
    @Test func aDamagedStoreWithDataIsLeftAlone() async throws {
        try await TempFiles.withTempFile { url in
            var logged = try await Self.newStoreBytes(at: url)
            logged.resetBytes(in: Self.headerRegion)
            logged[Int(Constants.walOffset) + 4_000] = 1
            try await Self.expectRefused(logged, at: url)

            try FileManager.default.removeItem(at: url)
            let wax = try await Wax.create(at: url, walSize: Self.walSize)
            _ = try await wax.put(Data("kept".utf8))
            try await wax.commit()
            try await wax.close()
            var committed = try Data(contentsOf: url)
            committed.resetBytes(in: Self.headerRegion)
            try await Self.expectRefused(committed, at: url)

            try await Self.expectRefused(Data(count: 100), at: url)
        }
    }

    @Test func openWithoutRepairLeavesAnUnfinishedStoreAlone() async throws {
        try await TempFiles.withTempFile { url in
            var stopped = try await Self.newStoreBytes(at: url)
            stopped.resetBytes(in: Self.headerRegion)
            try await Self.expectRefused(stopped, at: url, repair: false)
        }
    }

    private static func newStoreBytes(at url: URL) async throws -> Data {
        let wax = try await Wax.create(at: url, walSize: walSize)
        try await wax.close()
        return try Data(contentsOf: url)
    }

    private static func walSize(of url: URL) async throws -> UInt64 {
        let page = try Data(contentsOf: url).prefix(Int(Constants.headerPageSize))
        return try WaxHeaderPage.decodeWithChecksumValidation(from: Data(page)).walSize
    }

    private static func expectOpensAndSaves(_ url: URL) async throws {
        let opened = try await Wax.open(at: url)
        let id = try await opened.put(Data("first memory".utf8))
        try await opened.commit()
        try await opened.close()

        let reopened = try await Wax.open(at: url)
        #expect(try await reopened.frameContent(frameId: id) == Data("first memory".utf8))
        try await reopened.close()
    }

    private static func expectRefused(_ bytes: Data, at url: URL, repair: Bool = true) async throws {
        try bytes.write(to: url)
        await #expect(throws: WaxError.self) {
            _ = try await Wax.open(at: url, repair: repair)
        }
        #expect(try Data(contentsOf: url) == bytes)
    }
}
