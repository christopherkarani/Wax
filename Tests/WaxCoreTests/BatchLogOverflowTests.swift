import Foundation
import Testing
@testable import WaxCore

/// A batch larger than the write-ahead log is appended entry by entry, committing whenever
/// the log fills up.
private let smallLog: UInt64 = 64 * 1024

private func contents(_ count: Int) -> [Data] {
    (0..<count).map { Data("frame \($0)".utf8) }
}

@Test func aBatchLargerThanTheLogIsStoredWhole() async throws {
    try await TempFiles.withTempFile { url in
        let wax = try await Wax.create(at: url, walSize: smallLog)
        let batch = contents(1000)

        let ids = try await wax.putBatch(batch, options: batch.map { _ in FrameMetaSubset() })
        try await wax.commit()

        #expect(ids == Array(0..<1000))
        #expect(await wax.stats().frameCount == 1000)
        try await wax.close()

        let reopened = try await Wax.open(at: url)
        #expect(await reopened.stats().frameCount == 1000)
        #expect(try await reopened.frameContent(frameId: 0) == batch[0])
        #expect(try await reopened.frameContent(frameId: 999) == batch[999])
        try await reopened.close()
    }
}

/// The entries before the one that failed are in the log, so a commit has to store them.
@Test func aCommitStoresWhatABatchWroteBeforeItFailed() async throws {
    try await TempFiles.withTempFile { url in
        let wax = try await Wax.create(at: url, walSize: smallLog)
        let batch = contents(3)
        var options = batch.map { _ in FrameMetaSubset() }
        options[2].searchText = String(repeating: "x", count: Int(smallLog) * 2)

        await #expect(throws: WaxError.self) {
            try await wax.putBatch(batch, options: options)
        }
        try await wax.commit()

        let stats = await wax.stats()
        #expect(stats.pendingFrames == 0)
        #expect(stats.frameCount == 2)
        #expect(try await wax.frameContent(frameId: 1) == batch[1])
        try await wax.close()
    }
}
