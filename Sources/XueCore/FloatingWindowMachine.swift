import Foundation

/// Pure state machine for the PiP conversation window (B2): the start / stop
/// / interruption transitions are decided here without touching AVKit so the
/// core checks can lock them. The app-side window maps the returned decisions
/// onto the real controller.
///
/// Two contract points the checks hold in place:
/// - A stop must revoke a start that was issued to the system but never
///   became active — a late "did start" otherwise lands on a torn-down
///   window and freezes the last frame.
/// - A pause caused by a system interruption (incoming call, Siri) must not
///   terminate the running task the way a deliberate user pause does.
public struct FloatingWindowMachine: Equatable, Sendable {
    public enum Decision: Equatable, Sendable {
        case issueStart
        case stopPictureInPicture
        case releasePlayback
        case requestTaskStop
    }

    public enum Event: Equatable, Sendable {
        case startRequested
        case startPossible
        case didStart
        case startFailed
        case userStopRequested
        case userPaused
        case systemInterruptionBegan
        case systemInterruptionEnded
        case didStop
    }

    public private(set) var isStarting = false
    public private(set) var isActive = false
    public private(set) var startIssued = false
    public private(set) var systemInterruptionActive = false

    public init() {}

    public mutating func send(_ event: Event) -> [Decision] {
        switch event {
        case .startRequested:
            guard !isActive else { return [] }
            isStarting = true
            return []
        case .startPossible:
            guard isStarting, !startIssued else { return [] }
            startIssued = true
            return [.issueStart]
        case .didStart:
            guard isStarting || startIssued else { return [] }
            isStarting = false
            isActive = true
            startIssued = false
            return []
        case .startFailed:
            isStarting = false
            var decisions: [Decision] = []
            if startIssued { decisions.append(.stopPictureInPicture) }
            startIssued = false
            decisions.append(.releasePlayback)
            return decisions
        case .userStopRequested:
            isStarting = false
            var decisions: [Decision] = []
            if isActive || startIssued {
                decisions.append(.stopPictureInPicture)
            }
            startIssued = false
            decisions.append(.releasePlayback)
            return decisions
        case .userPaused:
            guard !systemInterruptionActive else { return [] }
            return [.requestTaskStop]
        case .systemInterruptionBegan:
            systemInterruptionActive = true
            return []
        case .systemInterruptionEnded:
            systemInterruptionActive = false
            return []
        case .didStop:
            isActive = false
            startIssued = false
            return [.releasePlayback]
        }
    }
}
