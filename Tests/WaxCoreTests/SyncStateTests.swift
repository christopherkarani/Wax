import Foundation
import Testing
@testable import WaxCore

private func entry(_ id: UUID, _ text: String = "memory", sources: [UUID] = []) -> SyncRecord {
    .entry(SyncEntry(
        id: id,
        savedAtMs: 1_000,
        kind: sources.isEmpty ? nil : "fact",
        text: text,
        metadata: sources.isEmpty ? [:] : [SyncEntry.sourcesKey: sources.map(\.uuidString).joined(separator: "\n")]
    ))
}

private func merged(_ records: [SyncRecord]) throws -> SyncState {
    var state = SyncState()
    for record in records { _ = try state.merge(record) }
    return state
}

@Test func syncRecordsSurviveEncoding() throws {
    let records: [SyncRecord] = [
        .entry(SyncEntry(
            id: UUID(),
            savedAtMs: -5,
            kind: "fact",
            text: "Lives in Utrecht 🚲",
            metadata: ["b": "2", "a": "1"]
        )),
        .close(SyncClose(id: UUID(), target: UUID(), closedAtMs: .max, validToMs: 7)),
        .redact(SyncRedaction(target: UUID(), range: 3..<9)),
        .forget(UUID()),
    ]
    for record in records {
        let bytes = try record.encoded()
        #expect(try SyncRecord(encoded: bytes) == record)
        for length in 0..<bytes.count {
            #expect(throws: (any Error).self) { try SyncRecord(encoded: bytes.prefix(length)) }
        }
    }
}

@Test func forgetWinsWhicheverArrivesFirst() throws {
    let id = UUID()
    let forgetFirst = try merged([.forget(id), entry(id)])
    #expect(forgetFirst == (try merged([entry(id), .forget(id)])))
    #expect(forgetFirst.entries.isEmpty)
}

@Test func closeSurvivesForgettingTheReplacement() throws {
    let old = UUID(), new = UUID()
    // This device hears that the replacement is forgotten and never sees the replacement.
    let state = try merged([entry(old), .close(SyncClose(id: UUID(), target: old, closedAtMs: 9)), .forget(new)])
    #expect(state.currentIDs.isEmpty)
    #expect(state.closedAtMs(old) == 9)
}

@Test func factIsForgottenOnlyWithItsLastSource() throws {
    let first = UUID(), second = UUID(), fact = UUID(), factOfFact = UUID()
    let records = [entry(first), entry(second), entry(fact, sources: [first, second]), entry(factOfFact, sources: [fact])]
    #expect(try merged(records + [.forget(first)]).entries.keys.contains(fact))
    let both = try merged(records + [.forget(first), .forget(second)])
    #expect(both.entries.isEmpty)
    #expect(both.forgotten == [first, second, fact, factOfFact])
}

@Test func factWhoseSourceHasNotArrivedStays() throws {
    let fact = UUID()
    #expect(try merged([entry(fact, sources: [UUID()])]).currentIDs == [fact])
}

@Test func differentContentUnderOneIDEndsTheSameEverywhere() throws {
    let id = UUID()
    let records = [entry(id, "one"), entry(id, "two"), entry(id, "three")]
    let expected = try merged(records)
    #expect(try merged(records.reversed()) == expected)
    #expect(try merged([records[1], records[2], records[0]]) == expected)
}

@Test func cutsFromTwoDevicesCombineInAnyOrder() throws {
    let text = "Priya é in Utrecht"
    let first = SyncRedaction.applying([0..<5], to: text)
    let both = SyncRedaction.applying([12..<19], to: first)
    #expect(both == SyncRedaction.applying([0..<5], to: SyncRedaction.applying([12..<19], to: text)))
    #expect(!both.contains("Priya") && !both.contains("Utrecht"))
    #expect(both.utf8.count == text.utf8.count)
    // A range that ends inside é takes the whole character.
    #expect(SyncRedaction.applying([0..<7], to: text) == String(repeating: " ", count: 8) + " in Utrecht")
    #expect(SyncRedaction.applying([90..<99], to: text) == text)
}

@Test func anUncutCopyArrivingLateIsCut() throws {
    let id = UUID()
    var state = SyncState()
    _ = try state.merge(.redact(SyncRedaction(target: id, range: 0..<3)))
    let effects = try state.merge(entry(id, "Ada called"))
    guard case .insert(let stored) = effects.first else { Issue.record("not inserted"); return }
    #expect(stored.text == "    called")
}
