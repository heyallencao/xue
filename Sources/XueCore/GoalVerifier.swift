import Foundation

public struct GoalExpectation: Equatable, Sendable {
    public enum Condition: Equatable, Sendable {
        case foregroundAppIs(String)
        case elementIsVisible(appID: String, elementID: String)
        case elementValueEquals(appID: String, elementID: String, expectedValue: String)
        /// R3 L3 effect evidence: an element matching `signature` (substring,
        /// case-insensitive over label/value) must appear in the verification
        /// observation AND must not appear in the pre-action baseline snapshot.
        case elementSignatureGained(appID: String, signature: String)
    }

    public let description: String
    public let condition: Condition

    public init(description: String, condition: Condition) {
        self.description = description
        self.condition = condition
    }

    /// R3 depth grading of the condition itself: L1 existence, L2 state, L3
    /// effect. Surfaced in tool diagnostics so the model sees how deep its
    /// verification plan actually is.
    public var verificationLevel: String {
        switch condition {
        case .foregroundAppIs, .elementIsVisible: return "L1"
        case .elementValueEquals: return "L2"
        case .elementSignatureGained: return "L3"
        }
    }
}

public protocol GoalVerifier: Sendable {
    func verify(_ expectation: GoalExpectation, against observation: ObservationResult) -> GoalResult
}

/// Verifies only facts explicitly present in the latest structured observation.
/// Missing evidence remains unconfirmed; it is never inferred as success.
public struct StructuredObservationVerifier: GoalVerifier {
    public init() {}

    /// Normalized signature strings for snapshot diffing: label/value text of
    /// every element, lowercased and trimmed. Signatures are compared as
    /// substrings, never by identifier (identifiers change across revisions).
    public static func signatureSet(of observation: DeviceObservation) -> Set<String> {
        var signatures = Set<String>()
        for element in observation.elements {
            for text in [element.label, element.value].compactMap({ $0 }) {
                let normalized = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
                if !normalized.isEmpty { signatures.insert(normalized) }
            }
        }
        return signatures
    }

    /// L3 diff verification against the pre-action baseline snapshot. A `nil`
    /// baseline means the diff cannot be established: the result is
    /// unconfirmed, never achieved.
    public func verify(
        _ expectation: GoalExpectation,
        against observation: ObservationResult,
        baselineSignatureSet: Set<String>?
    ) -> GoalResult {
        guard case let .elementSignatureGained(appID, signature) = expectation.condition else {
            return verify(expectation, against: observation)
        }
        let needle = signature.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else {
            return .unconfirmed(reason: "The verification condition carries an empty signature.")
        }
        guard case let .available(current) = observation else {
            return .unconfirmed(reason: "Goal could not be checked because the observation is unavailable.")
        }
        guard current.foregroundAppID == appID else {
            return .notAchieved(reason: "The foreground app does not match the target app.")
        }
        func containsNeedle(_ element: ObservedElement) -> Bool {
            [element.label, element.value].compactMap { $0?.lowercased() }.contains { $0.contains(needle) }
        }
        guard current.elements.contains(where: containsNeedle) else {
            return .notAchieved(reason: "The verification observation shows no element matching the expected signature.")
        }
        guard let baselineSignatureSet else {
            return .unconfirmed(reason: "缺少操作前基线快照，无法证明元素为本次操作新增；请在动作后带基线验证或改用状态级条件。")
        }
        if baselineSignatureSet.contains(where: { $0.contains(needle) }) {
            return .notAchieved(reason: "An element matching the signature already existed before the action, so the diff does not establish a newly gained item.")
        }
        return .achieved
    }

    public func verify(_ expectation: GoalExpectation, against observation: ObservationResult) -> GoalResult {
        switch observation {
        case .unavailable(.cancelled):
            return .unconfirmed(reason: "Goal could not be checked because observation was cancelled.")
        case let .unavailable(failure):
            return .unconfirmed(reason: "Goal could not be checked because observation is unavailable: \(failure).")
        case let .available(observation):
            switch expectation.condition {
            case let .foregroundAppIs(expectedAppID):
                guard observation.foregroundAppID == expectedAppID else {
                    return .notAchieved(reason: "The foreground app does not match the expected app.")
                }
                return .achieved
            case let .elementIsVisible(appID, elementID):
                guard observation.foregroundAppID == appID else {
                    return .notAchieved(reason: "The foreground app does not match the target app.")
                }
                guard let element = observation.elements.first(where: { $0.identifier == elementID }) else {
                    return .unconfirmed(reason: "The expected element is not present in the available observation.")
                }
                switch element.visibility {
                case .visible:
                    return .achieved
                case .notVisible:
                    return .notAchieved(reason: "The expected element is not visible.")
                case .unknown:
                    return .unconfirmed(reason: "The observation does not establish whether the expected element is visible.")
                }
            case let .elementValueEquals(appID, elementID, expectedValue):
                guard observation.foregroundAppID == appID else {
                    return .notAchieved(reason: "The foreground app does not match the target app.")
                }
                guard let element = observation.elements.first(where: { $0.identifier == elementID }) else {
                    return .unconfirmed(reason: "The expected element is not present in the available observation.")
                }
                guard let observedValue = element.value else {
                    return .unconfirmed(reason: "The expected element is present but its value is unavailable.")
                }
                guard observedValue == expectedValue else {
                    return .notAchieved(reason: "The observed element value does not match the expected value.")
                }
                return .achieved
            case .elementSignatureGained:
                // Without a baseline snapshot the diff ("newly gained") cannot
                // be proven; callers must use verify(_:against:baselineSignatureSet:).
                return .unconfirmed(reason: "缺少操作前基线快照，无法证明元素为本次操作新增；请在动作后带基线验证或改用状态级条件。")
            }
        }
    }
}
