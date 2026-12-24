import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

package enum LockMode: Sendable {
    case shared
    case exclusive
}

/// Advisory whole-file lock backed by `flock`.
package final class FileLock {
    private let fd: Int32
    private let url: URL
    package private(set) var mode: LockMode
    private var isReleased = false
    private let releaseLock = NSLock()

    private init(fd: Int32, url: URL, mode: LockMode) {
        self.fd = fd
        self.url = url
        self.mode = mode
    }

    deinit {
        if !isReleased {
            while true {
                if flock(fd, LOCK_UN) == 0 { break }
                if errno == EINTR { continue }
                break
            }
            _ = close(fd)
        }
    }

    /// Upper bound on a blocking acquisition when the caller does not choose one. Another
    /// process holding the lock fails the wait with `WaxError.lockUnavailable` instead of
    /// hanging forever.
    package static let defaultAcquireTimeout: Duration = .seconds(30)

    /// Acquire, waiting at most `defaultAcquireTimeout`.
    package static func acquire(at url: URL, mode: LockMode) throws -> FileLock {
        try acquire(at: url, mode: mode, timeout: defaultAcquireTimeout)
    }

    /// Acquire, waiting at most `timeout`. Pass `nil` to wait indefinitely.
    package static func acquire(at url: URL, mode: LockMode, timeout: Duration?) throws -> FileLock {
        let fd = try openFile(at: url, mode: mode)
        do {
            _ = try lock(fd: fd, mode: mode, nonBlocking: false, timeout: timeout, url: url)
            return FileLock(fd: fd, url: url, mode: mode)
        } catch {
            _ = close(fd)
            throw error
        }
    }

    package static func acquireExclusiveOrCreate(at url: URL, timeout: Duration?) throws -> FileLock {
        let mode = LockMode.exclusive
        let fd = try openFile(at: url, mode: mode, createIfMissing: true)
        do {
            _ = try lock(fd: fd, mode: mode, nonBlocking: false, timeout: timeout, url: url)
            return FileLock(fd: fd, url: url, mode: mode)
        } catch {
            _ = close(fd)
            throw error
        }
    }

    package static func tryAcquire(at url: URL, mode: LockMode) throws -> FileLock? {
        let fd = try openFile(at: url, mode: mode)
        do {
            let acquired = try lock(fd: fd, mode: mode, nonBlocking: true)
            if acquired {
                return FileLock(fd: fd, url: url, mode: mode)
            }
            _ = close(fd)
            return nil
        } catch {
            _ = close(fd)
            throw error
        }
    }

    /// Convert to an exclusive lock, waiting at most `timeout` (`nil` waits indefinitely).
    ///
    /// `flock` conversion is not atomic. On Linux every failed `LOCK_EX | LOCK_NB` attempt
    /// while waiting drops the shared lock (macOS keeps it), so during the wait another
    /// process can take the file, including exclusively, and write to it, even when the
    /// shared lock is re-taken afterwards. Callers must not assume the file is unchanged
    /// across a failed upgrade. After a failure the shared lock is re-taken without
    /// blocking. If another process holds the file at that point, this lock is released
    /// and the error says so; otherwise it is still held in `.shared` mode.
    package func upgrade(timeout: Duration? = FileLock.defaultAcquireTimeout) throws {
        try ensureActive()
        if mode == .exclusive { return }
        do {
            _ = try Self.lock(fd: fd, mode: .exclusive, nonBlocking: false, timeout: timeout, url: url)
        } catch {
            if (try? Self.lock(fd: fd, mode: .shared, nonBlocking: true)) == true {
                throw error
            }
            try? release()
            throw WaxError.lockUnavailable(
                "upgrade failed and the shared lock on \(url.path) was lost; the lock is released: \(error)"
            )
        }
        mode = .exclusive
    }

    /// Convert to a shared lock, waiting at most `timeout` (`nil` waits indefinitely).
    package func downgrade(timeout: Duration? = FileLock.defaultAcquireTimeout) throws {
        try ensureActive()
        if mode == .shared { return }
        _ = try Self.lock(fd: fd, mode: .shared, nonBlocking: false, timeout: timeout, url: url)
        mode = .shared
    }

    package func release() throws {
        try releaseLock.withLock {
            if isReleased { return }

            var unlockError: WaxError?
            while true {
                if flock(fd, LOCK_UN) == 0 { break }
                if errno == EINTR { continue }
                unlockError = WaxError.lockUnavailable("unlock failed: \(stringError())")
                break
            }

            var closeError: WaxError?
            if close(fd) != 0, errno != EINTR {
                closeError = WaxError.io("close failed: \(stringError())")
            }

            isReleased = true

            if let error = unlockError ?? closeError {
                throw error
            }
        }
    }

    // MARK: - Helpers

    private static func openFile(
        at url: URL,
        mode: LockMode,
        createIfMissing: Bool = false
    ) throws -> Int32 {
        return try url.withUnsafeFileSystemRepresentation { path in
            guard let path else {
                throw WaxError.io("Invalid file path: \(url.path)")
            }
            let flags: Int32 = switch mode {
            case .shared: O_RDONLY
            case .exclusive: O_RDWR
            }
            let openFlags = flags | O_CLOEXEC | (createIfMissing ? O_CREAT : 0)
            let descriptor: Int32
            if createIfMissing {
                descriptor = open(path, openFlags, mode_t(StoreFilePermissions.ownerOnly))
            } else {
                descriptor = open(path, openFlags)
            }
            guard descriptor >= 0 else {
                #if os(iOS) || os(watchOS) || os(tvOS) || os(visionOS)
                if errno == EPERM {
                    throw WaxError.io(
                        "open failed for \(url.path): \(stringError()). Data Protection keeps the file "
                            + "sealed until the device is unlocked"
                    )
                }
                #endif
                throw WaxError.io("open failed for \(url.path): \(stringError())")
            }
            return descriptor
        }
    }

    private static func lock(
        fd: Int32,
        mode: LockMode,
        nonBlocking: Bool,
        timeout: Duration? = nil,
        url: URL? = nil
    ) throws -> Bool {
        var flags: Int32 = (mode == .exclusive) ? LOCK_EX : LOCK_SH
        if nonBlocking { flags |= LOCK_NB }

        let timeoutNanoseconds = timeout.flatMap(durationNanoseconds(_:))
        let useTimedPolling = !nonBlocking && timeoutNanoseconds != nil
        let pollIntervalMicros: useconds_t = 50_000
        let deadline: UInt64? = {
            guard let timeoutNanoseconds else { return nil }
            // A timeout too long to represent means wait without a deadline, not one already past.
            let (deadline, overflowed) = DispatchTime.now().uptimeNanoseconds
                .addingReportingOverflow(timeoutNanoseconds)
            return overflowed ? nil : deadline
        }()

        while true {
            let attemptFlags = useTimedPolling ? (flags | LOCK_NB) : flags
            if flock(fd, attemptFlags) == 0 {
                return true
            }
            let err = errno
            if err == EINTR { continue }
            if err == EWOULDBLOCK || err == EAGAIN {
                if nonBlocking {
                    return false
                }
                if let deadline, DispatchTime.now().uptimeNanoseconds >= deadline {
                    throw WaxError.lockUnavailable(lockTimeoutMessage(url: url, mode: mode, timeout: timeout))
                }
                usleep(pollIntervalMicros)
                continue
            }
            throw WaxError.lockUnavailable("flock failed: \(String(cString: strerror(err)))")
        }
    }

    private static func durationNanoseconds(_ duration: Duration) -> UInt64? {
        let components = duration.components
        guard components.seconds >= 0, components.attoseconds >= 0 else {
            return 0
        }

        let seconds = UInt64(components.seconds)
        let attoseconds = UInt64(components.attoseconds)
        let nanosFromAttoseconds = attoseconds / 1_000_000_000
        let (scaledSeconds, overflowedSeconds) = seconds.multipliedReportingOverflow(by: 1_000_000_000)
        if overflowedSeconds {
            return UInt64.max
        }
        let (total, overflowedTotal) = scaledSeconds.addingReportingOverflow(nanosFromAttoseconds)
        return overflowedTotal ? UInt64.max : total
    }

    private static func lockTimeoutMessage(url: URL?, mode: LockMode, timeout: Duration?) -> String {
        let modeLabel = switch mode {
        case .shared: "shared"
        case .exclusive: "exclusive"
        }
        let target = url?.path ?? "<unknown>"
        let timeoutLabel = timeout.map(formatDuration(_:)) ?? "the configured timeout"
        return "timed out waiting for \(modeLabel) lock on \(target) after \(timeoutLabel)"
    }

    private static func formatDuration(_ duration: Duration) -> String {
        let components = duration.components
        let seconds = Double(components.seconds) + (Double(components.attoseconds) / 1_000_000_000_000_000_000)
        if seconds == 0 {
            return "0s"
        }
        return String(format: "%.2fs", seconds)
    }

    private func ensureActive() throws {
        if releaseLock.withLock({ isReleased }) {
            throw WaxError.lockUnavailable("Lock already released for \(url.path)")
        }
    }

    private static func stringError() -> String {
        String(cString: strerror(errno))
    }

    private func stringError() -> String {
        Self.stringError()
    }
}

extension FileLock: @unchecked Sendable {}
