import Foundation
import Testing
@testable import Wax
@testable import WaxBroker

@Test
func memoryIDParseRoundTripsDurableWire() throws {
    let id = try BrokerMemoryID.parse("durable:42")
    #expect(id == .durable(frameID: 42))
    #expect(id.wire == "durable:42")
    #expect(id.horizon == .durable)
    #expect(id.sessionID == nil)
    #expect(id.frameID == 42)
}

@Test
func memoryIDParseRoundTripsWorkingWire() throws {
    let sessionID = UUID()
    let raw = "working:\(sessionID.uuidString):7"
    let id = try BrokerMemoryID.parse(raw)
    #expect(id == .working(sessionID: sessionID, frameID: 7))
    #expect(id.wire == raw)
    #expect(id.horizon == .working)
    #expect(id.sessionID == sessionID)
}

@Test
func memoryIDParseRoundTripsEpisodicWire() throws {
    let sessionID = UUID()
    let raw = "episodic:\(sessionID.uuidString):3"
    let id = try BrokerMemoryID.parse(raw)
    #expect(id == .episodic(sessionID: sessionID, frameID: 3))
    #expect(id.wire == raw)
}

@Test
func memoryIDParseRejectsDurableWithSessionToken() {
    let sessionID = UUID()
    #expect(throws: BrokerValidationError.self) {
        try BrokerMemoryID.parse("durable:\(sessionID.uuidString):1")
    }
}

@Test
func memoryIDParseRejectsWorkingWithoutSession() {
    #expect(throws: BrokerValidationError.self) {
        try BrokerMemoryID.parse("working:1")
    }
}

@Test
func memoryIDWireNeverEmitsUnknownSessionToken() {
    let sessionID = UUID()
    #expect(!BrokerMemoryID.working(sessionID: sessionID, frameID: 1).wire.contains("unknown"))
    #expect(!BrokerMemoryID.episodic(sessionID: sessionID, frameID: 1).wire.contains("unknown"))
    #expect(!BrokerMemoryID.durable(frameID: 9).wire.contains("unknown"))
}

@Test
func memoryIDParseRejectsUnknownSessionToken() {
    #expect(throws: BrokerValidationError.self) {
        try BrokerMemoryID.parse("working:unknown:1")
    }
    #expect(throws: BrokerValidationError.self) {
        try BrokerMemoryID.parse("episodic:unknown:1")
    }
}
