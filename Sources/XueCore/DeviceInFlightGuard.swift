import Foundation

/// Serializes daemon-bound device requests so an abandoned-but-still-running
/// worker never overlaps a new one — the historical testmanagerd wedge.
///
/// The lease is held from the moment the worker starts until the worker
/// itself finishes, NOT until the caller gives up waiting: a timed-out call
/// abandons its result but the request is still queued inside the daemon,
/// so follow-ups must wait (and be refused) instead of stacking more work.
/// Pure in-memory semantics with no I/O so checks can lock the lifecycle.
@objc public final class DeviceInFlightGuard: NSObject, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    /// True while some daemon request's worker may still be running.
    @objc public var isBusy: Bool {
        lock.withLock { count > 0 }
    }

    /// Registers a daemon request. Returns false (a no-op) while one is
    /// already in flight; otherwise the lease is taken and `end()` must be
    /// called exactly once — from the worker's own cleanup, even when the
    /// caller abandoned the result on timeout.
    @objc public func begin() -> Bool {
        lock.withLock {
            guard count == 0 else { return false }
            count = 1
            return true
        }
    }

    /// Releases the lease. Safe against unmatched calls: the count clamps
    /// at zero so a stray `end` can never disable the guard.
    @objc public func end() {
        lock.withLock {
            if count > 0 { count -= 1 }
        }
    }
}
