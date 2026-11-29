import Foundation

public enum AuthorizationDecision: Equatable, Sendable {
    case allow
    case requireApproval
    case deny(reason: String)
}

/// Authorization is decided by trusted task policy and current observations,
/// never by an action field supplied by a model.
public protocol ActionAuthorizer: Sendable {
    func decision(for action: Action, using observation: DeviceObservation) -> AuthorizationDecision
}

/// Safe default until a task-scoped authorization policy is configured.
public struct DenyAllActionAuthorizer: ActionAuthorizer {
    public init() {}

    public func decision(for action: Action, using observation: DeviceObservation) -> AuthorizationDecision {
        .deny(reason: "No task authorization policy is configured.")
    }
}
