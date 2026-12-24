import Foundation
import Testing
@testable import Wax
@testable import WaxBroker
import WaxCore

private func mode(of url: URL) throws -> Int {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    return try #require(attributes[.posixPermissions] as? NSNumber).intValue & 0o777
}

/// Stores written before 0.1.56 can be read by every account on the machine.
@Test func theBrokerMakesOlderStoresPrivate() async throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("wax-permissions-\(UUID().uuidString)", isDirectory: true)
    let sessions = root.appendingPathComponent("sessions", isDirectory: true)
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = root.appendingPathComponent("memory.wax")
    let session = sessions.appendingPathComponent("\(UUID().uuidString).wax")
    for url in [store, session] {
        try await Wax.create(at: url).close()
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o644)], ofItemAtPath: url.path)
    }

    var config = OrchestratorConfig.default
    config.enableVectorSearch = false
    config.liveSetRewriteSchedule = .disabled
    let service = try await AgentBrokerService(
        storePath: store.path,
        sessionRootPath: sessions.path,
        noEmbedder: true,
        embedderChoice: "auto",
        requireVector: false,
        orchestratorConfig: config
    )
    try await service.close()

    #expect(try mode(of: store) == 0o600)
    #expect(try mode(of: session) == 0o600)
}
