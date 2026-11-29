import Foundation

@objc public enum AutomationActivationState: Int {
    case pending, enabled, failed, cancelled
}

/// One system enable request, already pending at creation; no retry or reset.
/// NSLock serializes every state read and transition, including cleanup ownership.
/// Cancellation is permanent and takes precedence over the worker's result.
///
/// Both methods return cleanup ownership, NOT success or a state-change flag:
/// exactly the call that first makes cancellation AND worker completion true
/// returns true. Its caller must invalidate the session after the method returns
/// (outside the lock). Until both events occur, every call returns false.
@objc public final class AutomationActivation: NSObject, @unchecked Sendable {
    private let lock = NSLock()
    private var workerState: AutomationActivationState = .pending
    private var isCancelled = false

    @objc public override init() {
        super.init()
    }

    /// A synchronized snapshot; cancelled requests never become enabled again.
    @objc public var state: AutomationActivationState {
        lock.withLock {
            isCancelled ? .cancelled : workerState
        }
    }

    /// Marks the worker's actual end. Only the first result is recorded.
    /// Returns true only if cancellation already happened; repeated calls return
    /// false. Completion without cancellation leaves cleanup for a later cancel.
    @objc public func complete(enabled: Bool) -> Bool {
        lock.withLock {
            guard workerState == .pending else { return false }
            workerState = enabled ? .enabled : .failed
            return isCancelled
        }
    }

    /// Permanently cancels the request without claiming that the worker ended.
    /// Returns true only on the first cancel if the worker already completed;
    /// otherwise complete must take cleanup ownership when the worker ends.
    @objc public func cancel() -> Bool {
        lock.withLock {
            guard !isCancelled else { return false }
            isCancelled = true
            return workerState != .pending
        }
    }
}
