import Foundation
import Testing
@testable import Wax
import WaxCore
import WaxTestSupport

private func textConfig(_ locking: Memory.FileLocking) -> Memory.Config {
    Memory.Config(enableVectorSearch: false, fileLocking: locking)
}

/// Long enough that no test reaches it: a release within a test then comes from what it did.
private let never = Duration.seconds(3_600)

/// Takes the store's lock as another process would. `flock` conflicts between two descriptors
/// of one process too.
private func lockIsFree(_ url: URL) throws -> Bool {
    try StoreLockProbe.tryExclusiveAccess(at: url)
}

private func waitUntilLockIsFree(_ url: URL) async throws -> Bool {
    for _ in 0..<1_000 {
        if try lockIsFree(url) { return true }
        try await Task.sleep(for: .milliseconds(20))
    }
    return false
}

@Test
func memoryHoldsItsLockUntilCloseByDefault() async throws {
    try await TempFiles.withTempFile { url in
        let memory = try await Memory(at: url, config: textConfig(.automatic))
        try await memory.remember("The gate code is 4417.")
        #expect(try !lockIsFree(url))
        try await memory.close()
        #expect(try lockIsFree(url))
    }
}

@Test
func whileInUseReleasesTheLockAndReopensOnTheNextCall() async throws {
    try await TempFiles.withTempFile { url in
        let memory = try await Memory(at: url, config: textConfig(.whileInUse(idle: .milliseconds(20))))
        let id = try await memory.save("The gate code is 4417.")
        #expect(try await waitUntilLockIsFree(url))

        let results = try await memory.recall("gate code")
        #expect(results.items.contains { $0.frameId == id })
        #expect(await memory.stats().frameCount > 0)
        try await memory.close()
        #expect(try lockIsFree(url))
    }
}

@Test
func whileInUseSeesWhatAnotherOwnerWroteInBetween() async throws {
    try await TempFiles.withTempFile { url in
        let app = try await Memory(at: url, config: textConfig(.whileInUse(idle: .milliseconds(20))))
        try await app.remember("The app saved a note about apricots.")

        // Waits for the app's idle release, as a widget's process would.
        let widget = try await Memory(at: url, config: textConfig(.whileOpen))
        #expect(try await !widget.recall("apricots").items.isEmpty)
        try await widget.remember("The widget saved a note about bananas.")
        try await widget.close()

        #expect(try await !app.recall("bananas").items.isEmpty)
        #expect(try await !app.recall("apricots").items.isEmpty)
        try await app.close()
    }
}

@Test
func whileInUseKeepsConcurrentCallsOnOneOpenStore() async throws {
    try await TempFiles.withTempFile { url in
        let memory = try await Memory(at: url, config: textConfig(.whileInUse(idle: .zero)))
        let ids = try await withThrowingTaskGroup(of: MemoryID.self) { group in
            for index in 0..<40 {
                group.addTask { try await memory.remember("Concurrent note number \(index).") }
            }
            return try await group.reduce(into: Set<MemoryID>()) { $0.insert($1) }
        }
        #expect(ids.count == 40)
        try await memory.close()

        let reopened = try await Memory(at: url, config: textConfig(.whileOpen))
        for index in [0, 19, 39] {
            let found = try await reopened.recall("Concurrent note number \(index)", options: .init(limit: 40))
            #expect(found.items.contains { $0.text.contains("number \(index).") })
        }
        try await reopened.close()
    }
}

@Test
func whileInUseThrowsAfterClose() async throws {
    try await TempFiles.withTempFile { url in
        let memory = try await Memory(at: url, config: textConfig(.whileInUse(idle: .milliseconds(20))))
        try await memory.close()
        await #expect(throws: WaxError.self) { try await memory.remember("too late") }
        #expect(try lockIsFree(url))
    }
}

@Test
func expiringBackgroundTimeReleasesAnIdleStoreAtOnce() async throws {
    try await TempFiles.withTempFile { url in
        let lease = StoreLease(idle: never) {
            try await MemoryOrchestrator(at: url, config: TestHelpers.defaultMemoryConfig(vector: false))
        }
        try await lease.use { _ = try await $0.remember("saved just before suspension") }
        #expect(await lease.isHoldingStoreForTesting)

        await lease.releaseBeforeSuspension()
        #expect(await !lease.isHoldingStoreForTesting)
        #expect(try lockIsFree(url))

        // The next use goes back to waiting for the idle time.
        try await lease.use { _ in }
        #expect(await lease.isHoldingStoreForTesting)
        try await lease.close()
    }
}

@Test
func expiringBackgroundTimeReleasesABusyStoreWhenItsCallEnds() async throws {
    try await TempFiles.withTempFile { url in
        let lease = StoreLease(idle: never) {
            try await MemoryOrchestrator(at: url, config: TestHelpers.defaultMemoryConfig(vector: false))
        }
        try await lease.use { orchestrator in
            await lease.releaseBeforeSuspension()
            #expect(await lease.isHoldingStoreForTesting)
            _ = try await orchestrator.remember("still open while in use")
        }
        #expect(await !lease.isHoldingStoreForTesting)
        #expect(try lockIsFree(url))
        try await lease.close()
    }
}

@Test
func automaticLockingReleasesOnlyAppGroupStores() {
    let group = URL(fileURLWithPath: "/private/var/mobile/Containers/Shared/AppGroup/0A1B/memory.wax")
    let own = URL(fileURLWithPath: "/var/mobile/Containers/Data/Application/0A1B/Documents/memory.wax")
    let mac = URL(fileURLWithPath: "/Users/me/Library/Group Containers/group.me/memory.wax")

    #expect(Memory.FileLocking.automatic.idleRelease(for: group) == .seconds(1))
    #expect(Memory.FileLocking.automatic.idleRelease(for: own) == nil)
    #expect(Memory.FileLocking.automatic.idleRelease(for: mac) == nil)
    #expect(Memory.FileLocking.whileOpen.idleRelease(for: group) == nil)
    #expect(Memory.FileLocking.whileInUse(idle: .seconds(5)).idleRelease(for: own) == .seconds(5))
}

/// Plays the system's side of an expiring activity.
private final class FakeActivity: @unchecked Sendable {
    private let lock = NSLock()
    private var refusals: Int
    private var requests = 0
    private var granted: (@Sendable (Bool) -> Void)?

    init(refusals: Int) {
        self.refusals = refusals
    }

    var requestCount: Int { lock.withLock { requests } }

    var activity: SuspensionGuard.Activity {
        { block in
            let refuses = self.lock.withLock {
                self.requests += 1
                guard self.refusals == 0 else {
                    self.refusals -= 1
                    return true
                }
                self.granted = block
                return false
            }
            Thread.detachNewThread { block(refuses) }
        }
    }

    func expire() {
        guard let block = lock.withLock({ granted }) else { return }
        Thread.detachNewThread { block(true) }
    }
}

@Test
func suspensionGuardWaitsUntilTheSystemGrantsIt() async {
    let system = FakeActivity(refusals: 3)
    let suspension = await SuspensionGuard.take(
        activity: system.activity,
        retryDelay: .milliseconds(1)
    ) { Issue.record("a refusal is not an expiration") }
    #expect(system.requestCount == 4)
    suspension.end()
}

@Test
func suspensionGuardGoesAheadWhenTheSystemKeepsRefusing() async {
    let system = FakeActivity(refusals: .max)
    let suspension = await SuspensionGuard.take(
        activity: system.activity,
        attempts: 5,
        retryDelay: .milliseconds(1)
    ) { Issue.record("a refusal is not an expiration") }
    #expect(system.requestCount == 5)
    suspension.end()
}

@Test
func suspensionGuardReportsExpiration() async {
    let system = FakeActivity(refusals: 0)
    let (expirations, continuation) = AsyncStream.makeStream(of: Void.self)
    let suspension = await SuspensionGuard.take(activity: system.activity) { continuation.yield() }
    system.expire()
    var iterator = expirations.makeAsyncIterator()
    #expect(await iterator.next() != nil)
    suspension.end()
}
