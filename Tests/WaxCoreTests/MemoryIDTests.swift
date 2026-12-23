import Foundation
import Testing
@testable import WaxCore

private struct FixedGenerator: RandomNumberGenerator {
    var value: UInt64
    mutating func next() -> UInt64 { value }
}

@Test func memoryIDPutsTheTimeFirstInVersion7Layout() {
    var generator = FixedGenerator(value: .max)
    // The example time of RFC 9562, appendix A.6.
    let id = MemoryID(date: Date(timeIntervalSince1970: 1_645_557_742), using: &generator)
    #expect(id.description == "017f22e2-79b0-7000-bfff-ffffffffffff")
}

@Test func memoryIDsSortByCreationTimeWithinAMillisecond() {
    let start = Date(timeIntervalSince1970: 1_766_000_000)
    let ids = (0..<20).map { MemoryID(date: start.addingTimeInterval(Double($0) * 0.0001)) }
    #expect(ids == ids.sorted())
    #expect(Set(ids).count == ids.count)
}

@Test func successorsSortDirectlyAfterTheirID() throws {
    let id = try #require(MemoryID("017f22e2-79b0-7000-8000-0000000000ff"))
    #expect(id.successor.description == "017f22e2-79b0-7000-8000-000000000100")
    #expect(id < id.successor)
}

@Test func memoryIDClampsDatesOutsideItsRange() {
    var generator = FixedGenerator(value: 0)
    #expect(MemoryID(date: .distantPast, using: &generator).description == "00000000-0000-7000-8000-000000000000")
    #expect(
        MemoryID(date: Date(timeIntervalSince1970: 1e18), using: &generator).description
            == "ffffffff-ffff-7000-8000-000000000000"
    )
}

@Test func memoryIDRoundTripsThroughTextAndJSON() throws {
    let id = MemoryID()
    #expect(MemoryID(id.description) == id)
    #expect(MemoryID(id.description.uppercased()) == id)
    #expect(MemoryID("not an id") == nil)
    #expect(try JSONDecoder().decode([MemoryID].self, from: JSONEncoder().encode([id])) == [id])
}

/// The expected values were computed by a separate Python implementation. Changing them
/// breaks references held by existing stores.
@Test func derivedMemoryIDsNeverChange() {
    let id = MemoryID(
        derivedFromTimestampMs: 1_700_000_000_123,
        checksum: Data((0..<32).map { UInt8($0) }),
        metadata: ["source": "chat", "naïve": "é"]
    )
    #expect(id.description == "d4dc2f60-46ab-8914-a8d3-8042e69106c3")
    #expect(
        MemoryID(derivedFromTimestampMs: -1, checksum: Data(), metadata: [:]).description
            == "7d03d92a-3d3b-8e48-be52-6d192144b8f7"
    )
}

@Test func derivedMemoryIDSurvivesCompactionDroppingTheContent() {
    let metadata = ["wax.content.hash": "abc123"]
    for checksum in [Data([1, 2, 3]), SHA256Checksum.digest(Data())] {
        let id = MemoryID(derivedFromTimestampMs: 5, checksum: checksum, metadata: metadata)
        #expect(id.description == "b41d54f3-020e-84a0-8bd4-fa22a0d7dfa8")
    }
}

@Test func derivedMemoryIDsKeepFieldsApart() {
    func id(_ metadata: [String: String]) -> MemoryID {
        MemoryID(derivedFromTimestampMs: 1, checksum: Data([1]), metadata: metadata)
    }
    #expect(id(["ab": "c"]) != id(["a": "bc"]))
    #expect(id(["a": "b", "c": "d"]) != id(["a": "bcd"]))
}

@Test func memoryIDOfAFrameIsTheSameInAnotherStoreAndAfterReopen() async throws {
    let urls = [TempFiles.uniqueURL(), TempFiles.uniqueURL()]
    defer { urls.forEach { try? FileManager.default.removeItem(at: $0) } }
    let options = FrameMetaSubset(role: .document, metadata: Metadata(["source": "chat"]))

    var ids: [MemoryID] = []
    for (index, url) in urls.enumerated() {
        let wax = try await Wax.create(at: url)
        // Different frame numbers in the two stores.
        for filler in 0..<index {
            _ = try await wax.put(Data("filler \(filler)".utf8), timestampMs: 1)
        }
        let frameId = try await wax.put(Data("I live in Utrecht".utf8), options: options, timestampMs: 42)
        ids.append(MemoryID(document: try await wax.frameMetaIncludingPending(frameId: frameId)))
        try await wax.commit()
        ids.append(MemoryID(document: try await wax.frameMeta(frameId: frameId)))
        try await wax.close()

        let reopened = try await Wax.open(at: url)
        ids.append(MemoryID(document: try await reopened.frameMeta(frameId: frameId)))
        try await reopened.close()
    }
    #expect(Set(ids).count == 1)
}

@Test func memoryIDOfAFramePrefersTheStoredOne() async throws {
    let url = TempFiles.uniqueURL()
    defer { try? FileManager.default.removeItem(at: url) }
    let wax = try await Wax.create(at: url)
    let id = MemoryID()
    let frameId = try await wax.put(
        Data("stored".utf8),
        options: FrameMetaSubset(metadata: Metadata([MemoryID.metadataKey: id.description]))
    )
    #expect(MemoryID(document: try await wax.frameMetaIncludingPending(frameId: frameId)) == id)
    try await wax.close()
}
