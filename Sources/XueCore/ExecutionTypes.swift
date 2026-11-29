import Foundation

public enum Delivery: Equatable, Sendable {
    case notSent
    case sent
    case unknown
}

public enum GoalResult: Equatable, Sendable {
    case achieved
    case notAchieved(reason: String)
    case unconfirmed(reason: String)
}

public enum ObservationResult: Equatable, Sendable {
    case available(DeviceObservation)
    case unavailable(ObservationFailure)
}

public enum ObservationSource: String, Equatable, Sendable {
    case accessibilityTree
    case screenshot
    case textRecognition
}

public enum ObservationFailure: Equatable, Sendable {
    case unsupported
    case cancelled
    case empty(source: ObservationSource)
    case failed(source: ObservationSource?, reason: String)
}

public struct DeviceObservation: Equatable, Sendable {
    public let deviceID: String
    public let foregroundAppID: String
    /// Strictly increasing, device-scoped sequence for each captured observation.
    public let revision: UInt64
    public let source: ObservationSource
    public let elements: [ObservedElement]
    public let screenshotData: Data?

    public init(
        deviceID: String,
        foregroundAppID: String,
        revision: UInt64,
        source: ObservationSource,
        elements: [ObservedElement],
        screenshotData: Data? = nil
    ) {
        self.deviceID = deviceID
        self.foregroundAppID = foregroundAppID
        self.revision = revision
        self.source = source
        self.elements = elements
        self.screenshotData = screenshotData
    }
}

public enum ElementFocusState: Equatable, Sendable {
    case focused
    case notFocused
    case unknown
}

/// Visibility evidence reported by the device adapter; presence in an observation
/// alone is not proof that an element is visible on screen.
public enum ElementVisibility: Equatable, Sendable {
    case visible
    case notVisible
    case unknown

    /// The device adapter's frame→visibility mapping, shared by every source
    /// so the verifier contract stays honest: a frame intersecting the screen
    /// IS visible evidence (a tree element there was judged achieved by
    /// `elementIsVisible`); a frame outside the screen is not visible; no
    /// frame at all leaves the question open.
    public static func fromFrame(hasFrame: Bool, intersectsScreen: Bool) -> ElementVisibility {
        if hasFrame {
            return intersectsScreen ? .visible : .notVisible
        }
        return .unknown
    }
}

public struct ObservedElement: Equatable, Sendable {
    public let identifier: String
    public let label: String?
    public let value: String?
    public let frame: ElementFrame?
    public let visibility: ElementVisibility
    public let focusState: ElementFocusState
    /// Reported by the device adapter for password/secret fields. Sensitive
    /// elements never reach a model request; keyword classification is only a
    /// supplementary guard.
    public let isSensitive: Bool

    public init(
        identifier: String,
        label: String? = nil,
        value: String? = nil,
        frame: ElementFrame? = nil,
        visibility: ElementVisibility = .unknown,
        focusState: ElementFocusState = .unknown,
        isSensitive: Bool = false
    ) {
        self.identifier = identifier
        self.label = label
        self.value = value
        self.frame = frame
        self.visibility = visibility
        self.focusState = focusState
        self.isSensitive = isSensitive
    }
}

public struct ElementFrame: Equatable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public enum DeviceCapability: String, CaseIterable, Sendable {
    case openApp
    case accessibilityRead
    case screenshot
    case tap
    case textInput
    case keyPress
    case scroll
    case swipe
}

public enum DeviceError: Error, Equatable, Sendable {
    case unsupported(DeviceCapability)
    case unavailable(String)
    case staleObservation
    case wrongForegroundApp(expected: String, actual: String)
    case stopped
    case busy
    case approvalRequired
    case focusNotConfirmed(elementID: String)
    case invalidAction(String)
    case unauthorized(String)
}

public struct Action: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case openApp(bundleID: String)
        case tap(elementID: String)
        /// A logical-screen point with a top-left origin in the current observation's coordinate space.
        case tapCoordinate(x: Double, y: Double)
        /// Composite: the executor resolves visible text (label/value, AX or
        /// OCR) to one element and taps it. Never reaches a driver directly.
        case tapText(text: String, exact: Bool)
        /// Composite: tap a back button or fall back to the left-edge swipe.
        case goBack
        case enterText(elementID: String, text: String)
        case pressKey(String)
        case scroll(direction: ScrollDirection, amount: Double)
        case swipe(from: ElementFrame, to: ElementFrame)
    }

    public let kind: Kind

    public init(kind: Kind) {
        self.kind = kind
    }

    public var requiredCapability: DeviceCapability {
        switch kind {
        case .openApp: .openApp
        case .tap, .tapCoordinate, .tapText, .goBack: .tap
        case .enterText: .textInput
        case .pressKey: .keyPress
        case .scroll: .scroll
        case .swipe: .swipe
        }
    }

    public var validationError: String? {
        switch kind {
        case let .tapCoordinate(x, y):
            guard x.isFinite, y.isFinite, x >= 0, y >= 0 else {
                return "Coordinate tap requires finite, non-negative screen points."
            }
        case let .tapText(text, _):
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return "tapText requires non-empty text."
            }
        default:
            break
        }
        return nil
    }
}

public enum ScrollDirection: String, Sendable {
    case up
    case down
    case left
    case right
}

public struct Approval: Equatable, Sendable {
    public let action: Action
    public let deviceID: String
    public let targetAppID: String
    public let observationRevision: UInt64
    public let targetFingerprint: String

    /// `targetFingerprint` must represent the trusted semantic target, not model-supplied text alone.
    public init(action: Action, observation: DeviceObservation, targetFingerprint: String) {
        self.action = action
        self.deviceID = observation.deviceID
        self.targetAppID = observation.foregroundAppID
        self.observationRevision = observation.revision
        self.targetFingerprint = targetFingerprint
    }

    /// The exact observation revision is retained for audit. Permission may be rechecked
    /// against a newer observation of the same device/app and semantic target after approval
    /// UI navigation; an older observation can never reuse the approval.
    public func permits(action candidate: Action, observation: DeviceObservation, targetFingerprint: String) -> Bool {
        action == candidate
            && deviceID == observation.deviceID
            && targetAppID == observation.foregroundAppID
            && observation.revision >= observationRevision
            && self.targetFingerprint == targetFingerprint
    }
}

public struct ActionReceipt: Equatable, Sendable {
    public let delivery: Delivery
    public let detail: String?

    public init(delivery: Delivery, detail: String? = nil) {
        self.delivery = delivery
        self.detail = detail
    }
}

public struct ExecutionReport: Equatable, Sendable {
    public let receipt: ActionReceipt
    public let result: GoalResult

    public init(receipt: ActionReceipt, result: GoalResult) {
        self.receipt = receipt
        self.result = result
    }
}
