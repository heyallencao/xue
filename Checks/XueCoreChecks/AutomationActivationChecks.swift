import XueCore

/// Five groups, callable by the checks executable without device or timing dependencies.
enum AutomationActivationChecks {
    static func pendingBecomesEnabledOnSameInstance() async throws {
        let activation = AutomationActivation()
        let observer = activation
        try check(observer === activation, "the observer must keep the original request instance")
        try check(observer.state == .pending, "a new request must be pending")
        let worker = Task.detached { activation.complete(enabled: true) }
        let cleanup = await worker.value
        try check(!cleanup, "completion alone must not grant session cleanup")
        try check(observer.state == .enabled, "the original pending instance must expose the worker's enabled result")
        try check(!activation.complete(enabled: false), "duplicate completion must not grant cleanup")
        try check(observer.state == .enabled, "duplicate completion must not replace the first result")
    }

    static func failedCompletionCannotRetry() throws {
        let activation = AutomationActivation()
        try check(!activation.complete(enabled: false), "failure alone must not grant session cleanup")
        try check(activation.state == .failed, "an unsuccessful worker must report failed")
        try check(!activation.complete(enabled: true), "duplicate success must not grant cleanup")
        try check(activation.state == .failed, "a failed request must not retry or become enabled")
        try check(activation.cancel(), "cancelling a completed failure must grant cleanup")
        try check(activation.state == .cancelled, "cancellation must override a failed result")
        try check(!activation.cancel(), "repeated cancel after failure must not grant cleanup again")
    }

    static func cancelBeforeCompleteKeepsLateResultCancelled() throws {
        for enabled in [true, false] {
            let activation = AutomationActivation()
            try check(!activation.cancel(), "cancel must defer cleanup while the worker is running")
            try check(activation.state == .cancelled, "cancel must be immediately visible before completion")
            try check(!activation.cancel(), "repeated cancel must still defer cleanup while the worker runs")
            try check(activation.complete(enabled: enabled), "the worker ending after cancel must take cleanup ownership")
            try check(activation.state == .cancelled, "a late worker result (enabled: \(enabled)) must not revive a cancelled request")
            try check(!activation.complete(enabled: !enabled), "repeated completion must not grant cleanup again")
            try check(!activation.cancel(), "cancel after worker cleanup must not grant cleanup again")
            try check(activation.state == .cancelled, "duplicate calls must preserve cancellation")
        }
    }

    static func completeBeforeCancelGrantsCleanupOnce() throws {
        for enabled in [true, false] {
            let activation = AutomationActivation()
            try check(!activation.complete(enabled: enabled), "completion before cancel must not grant cleanup")
            try check(activation.state == (enabled ? .enabled : .failed), "completion must expose its actual result")
            try check(!activation.complete(enabled: !enabled), "duplicate completion before cancel must not grant cleanup")
            try check(activation.state == (enabled ? .enabled : .failed), "duplicate completion must preserve the first result")
            try check(activation.cancel(), "the first cancel after worker completion must take cleanup ownership")
            for _ in 0..<8 {
                try check(!activation.cancel(), "only the first cancel may take cleanup ownership")
                try check(!activation.complete(enabled: true), "completion after cleanup must not grant cleanup again")
                try check(activation.state == .cancelled, "a completed request must stay cancelled")
            }
        }
    }

    static func concurrentCancelAndCompleteGrantCleanupOnce() async throws {
        for iteration in 0..<100 {
            let activation = AutomationActivation()
            let cleanupCount = await withTaskGroup(of: Bool.self) { group in
                for index in 0..<16 {
                    group.addTask { activation.cancel() }
                    group.addTask { activation.complete(enabled: index.isMultiple(of: 2)) }
                }
                var count = 0
                for await ownsCleanup in group where ownsCleanup { count += 1 }
                return count
            }
            try check(cleanupCount == 1, "race \(iteration): expected exactly one cleanup owner, got \(cleanupCount)")
            try check(activation.state == .cancelled, "race \(iteration): cancellation must override every worker result")
            try check(!activation.cancel(), "race \(iteration): cancel after the race must not grant cleanup")
            try check(!activation.complete(enabled: true), "race \(iteration): completion after the race must not grant cleanup")
        }
    }

    private static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure(description: message) }
    }

    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }
}
