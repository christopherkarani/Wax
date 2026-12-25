import Foundation
import WaxCore

/// Hands out the orchestrator behind a ``Memory``, and decides how long its file lock lives.
///
/// Pinned: one orchestrator, open until ``close()``. Otherwise the store is open only while
/// calls use it and for `idle` after the last one: the lease closes it, which commits and
/// releases the file lock, and the next call reopens it and sees what other processes wrote.
package actor StoreLease {
    package typealias Opener = @Sendable () async throws -> MemoryOrchestrator

    private nonisolated let pinned: MemoryOrchestrator?
    private let idle: Duration
    private let open: Opener
    /// Held while the store opens or closes, so the two never overlap.
    private let transition = AsyncMutex()
    private var current: MemoryOrchestrator?
    private var suspension: SuspensionGuard?
    private var activeUses = 0
    private var isClosed = false
    /// Set when the system is about to suspend the process: skip the idle wait.
    private var releasesWithoutDelay = false
    private var idleRelease: Task<Void, Never>?

    package init(pinned: MemoryOrchestrator) {
        self.pinned = pinned
        self.idle = .zero
        self.open = { pinned }
    }

    package init(idle: Duration, open: @escaping Opener) {
        self.pinned = nil
        self.idle = max(idle, .zero)
        self.open = open
    }

    deinit {
        idleRelease?.cancel()
    }

    package nonisolated func use<T: Sendable>(
        _ body: @Sendable (MemoryOrchestrator) async throws -> T
    ) async throws -> T {
        if let pinned { return try await body(pinned) }
        let orchestrator = try await beginUse()
        do {
            let value = try await body(orchestrator)
            await endUse()
            return value
        } catch {
            await endUse()
            throw error
        }
    }

    package func close() async throws {
        if let pinned {
            try await pinned.close()
            return
        }
        isClosed = true
        idleRelease?.cancel()
        try await closeCurrent(evenIfInUse: true)
    }

    /// Whether the store is open, and so holds its file lock. Tests only.
    package var isHoldingStoreForTesting: Bool {
        pinned != nil || current != nil
    }

    /// What an expiring background assertion does.
    package func releaseBeforeSuspension() async {
        releasesWithoutDelay = true
        await releaseIfUnused()
    }

    private func beginUse() async throws -> MemoryOrchestrator {
        // Counted before the first suspension, so a release that has not started yet is skipped.
        activeUses += 1
        idleRelease?.cancel()
        idleRelease = nil
        await transition.lock()
        do {
            guard !isClosed else { throw WaxError.io("memory store is closed") }
            let orchestrator: MemoryOrchestrator
            if let current {
                orchestrator = current
            } else {
                releasesWithoutDelay = false
                // Taken before the lock: the process must not be suspended while it holds it.
                let suspension = await SuspensionGuard.take { [weak self] in
                    Task { await self?.releaseBeforeSuspension() }
                }
                do {
                    orchestrator = try await open()
                } catch {
                    suspension.end()
                    throw error
                }
                current = orchestrator
                self.suspension = suspension
            }
            await transition.unlock()
            return orchestrator
        } catch {
            await transition.unlock()
            await endUse()
            throw error
        }
    }

    private func endUse() async {
        activeUses -= 1
        guard activeUses == 0, current != nil, !isClosed else { return }
        if releasesWithoutDelay {
            await releaseIfUnused()
            return
        }
        idleRelease?.cancel()
        idleRelease = Task { [weak self, idle] in
            do {
                try await Task.sleep(for: idle)
            } catch {
                return
            }
            await self?.releaseIfUnused()
        }
    }

    private func releaseIfUnused() async {
        do {
            try await closeCurrent(evenIfInUse: false)
        } catch {
            // The lock is released either way, and saves that did not commit stay in the
            // file's write-ahead log, which the next open replays.
            WaxDiagnostics.logSwallowed(
                error,
                context: "idle store release",
                fallback: "uncommitted saves are replayed by the next open"
            )
        }
    }

    private func closeCurrent(evenIfInUse: Bool) async throws {
        await transition.lock()
        guard let orchestrator = current, evenIfInUse || activeUses == 0 else {
            await transition.unlock()
            return
        }
        current = nil
        let suspension = self.suspension
        self.suspension = nil
        var closeError: (any Error)?
        do {
            try await orchestrator.close()
        } catch {
            closeError = error
        }
        suspension?.end()
        await transition.unlock()
        if let closeError { throw closeError }
    }
}

/// Keeps iOS from suspending the process until ``end()``. Works in apps and app extensions.
///
/// iOS terminates a process (`0xdead10cc`) that is suspended while it holds a lock on a file
/// in an app group container. When the system runs out of patience, `onExpiration` runs and has a
/// few seconds to release the lock. macOS and Linux do not suspend, so there it is granted at once.
final class SuspensionGuard: Sendable {
    /// Calls the block with `false` and lets it run for as long as the process must stay awake,
    /// then with `true`, concurrently, when time runs out. A first call with `true` is a refusal.
    typealias Activity = @Sendable (_ block: @escaping @Sendable (_ expired: Bool) -> Void) -> Void

    static let systemActivity: Activity? = {
        #if os(iOS) || os(watchOS) || os(tvOS) || os(visionOS)
        return { block in
            ProcessInfo.processInfo.performExpiringActivity(
                withReason: "Wax memory store in use",
                using: block
            )
        }
        #else
        return nil
        #endif
    }()

    private let state = State()

    /// Waits for the system to grant the activity.
    ///
    /// It refuses when the process is about to be suspended. Waiting then is safe, because the
    /// store's lock is not held yet: the process is suspended here and asks again once it runs.
    /// After `attempts` refusals the caller goes ahead unprotected, so that a system that
    /// never grants the activity cannot block the store for good.
    static func take(
        activity: Activity? = systemActivity,
        attempts: Int = 100,
        retryDelay: Duration = .milliseconds(100),
        onExpiration: @escaping @Sendable () -> Void
    ) async -> SuspensionGuard {
        let suspension = SuspensionGuard()
        guard let activity else { return suspension }
        for _ in 0..<attempts {
            if await suspension.request(activity, onExpiration: onExpiration) { break }
            do {
                try await Task.sleep(for: retryDelay)
            } catch {
                break
            }
        }
        return suspension
    }

    private func request(
        _ activity: Activity,
        onExpiration: @escaping @Sendable () -> Void
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            let answer = Answer(continuation)
            // The system considers the activity running for as long as the block does, so the
            // block parks its own background thread until the store is released.
            activity { [state] expired in
                guard expired else {
                    answer.give(true)
                    state.wait()
                    return
                }
                if answer.give(false) { return }
                onExpiration()
                state.wait(until: Date(timeIntervalSinceNow: 4))
            }
        }
    }

    func end() {
        state.end()
    }

    deinit {
        state.end()
    }

    /// Resumes the continuation with the first answer only.
    private final class Answer: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Bool, Never>?

        init(_ continuation: CheckedContinuation<Bool, Never>) {
            self.continuation = continuation
        }

        /// True when this was the first answer.
        @discardableResult
        func give(_ granted: Bool) -> Bool {
            let first = lock.withLock {
                defer { continuation = nil }
                return continuation
            }
            first?.resume(returning: granted)
            return first != nil
        }
    }

    /// Shared with the activity block, which must not retain the guard: `deinit` ends it.
    private final class State: @unchecked Sendable {
        private let condition = NSCondition()
        private var ended = false

        func end() {
            condition.lock()
            ended = true
            condition.broadcast()
            condition.unlock()
        }

        func wait(until deadline: Date = .distantFuture) {
            condition.lock()
            while !ended, condition.wait(until: deadline) {}
            condition.unlock()
        }
    }
}
