import Foundation

/// Shows ThreadSanitizer that work done on a dispatch queue happens before the task awaiting it
/// resumes. It misses that when a queue thread resumes a continuation, and reports the task's
/// next access to the same memory as a race.
///
/// Both sides call `mark()`: the worker once its work is done, the task once it resumes. Race-check
/// builds (`-DWAX_RACE_CHECK`, see `production_readiness_gates.sh race-check`) take a lock there,
/// which ThreadSanitizer follows. In every other build this is empty.
struct RaceCheckHandoff: Sendable {
    #if WAX_RACE_CHECK
    private let lock = NSLock()

    func mark() {
        lock.withLock {}
    }
    #else
    @inline(__always)
    func mark() {}
    #endif
}
