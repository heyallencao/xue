import Foundation

/// What the user sees when the runner asks for approval. Summaries are
/// trusted, concise, and never raw model text or input text.
public struct ApprovalPrompt: Sendable {
    public let actionSummary: String
    public let targetAppID: String
    public let targetSummary: String

    public init(actionSummary: String, targetAppID: String, targetSummary: String) {
        self.actionSummary = actionSummary
        self.targetAppID = targetAppID
        self.targetSummary = targetSummary
    }
}

public struct SensitiveUploadPrompt: Sendable {
    public let findings: [SensitiveContentClassifier.Finding]
    public let explanation: String

    public init(findings: [SensitiveContentClassifier.Finding], explanation: String) {
        self.findings = findings
        self.explanation = explanation
    }
}

/// App-provided interaction points. Implementations may wait for the user;
/// the runner is paused while waiting and submits no input.
public protocol TextTaskInteractionHandler: Sendable {
    /// Return true to approve the exact prompt; false rejects and the action
    /// is never executed.
    func decide(_ prompt: ApprovalPrompt) async -> Bool
    /// Restore the approved app after host UI navigation, before a fresh read.
    /// False reports a restoration failure, separately from the user's decision.
    func resumeAfterApproval(in targetAppID: String) async -> Bool
    /// Called when sensitive content cannot be excluded automatically. Return
    /// true only after the user explicitly confirmed this data transfer.
    func confirmSensitiveUpload(_ prompt: SensitiveUploadPrompt) async -> Bool
}

public extension TextTaskInteractionHandler {
    func resumeAfterApproval(in targetAppID: String) async -> Bool { true }
}

/// Default handler: refuses everything. Used until the app wires real UI.
public struct DenyingInteractionHandler: TextTaskInteractionHandler {
    public init() {}

    public func decide(_ prompt: ApprovalPrompt) async -> Bool { false }

    public func confirmSensitiveUpload(_ prompt: SensitiveUploadPrompt) async -> Bool { false }
}
