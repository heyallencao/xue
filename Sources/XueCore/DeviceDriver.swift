import Foundation

/// Current preflight context. `observationRevision` must match the most recent
/// snapshot from this device; each new observation snapshot must use a strictly
/// greater device-scoped revision. Text dispatch requires `focusedElementID` to
/// still match the target after any awaited preparation or connection work.
public struct DeviceContext: Equatable, Sendable {
    public let deviceID: String
    public let foregroundAppID: String
    public let observationRevision: UInt64
    public let focusedElementID: String?

    public init(
        deviceID: String,
        foregroundAppID: String,
        observationRevision: UInt64,
        focusedElementID: String? = nil
    ) {
        self.deviceID = deviceID
        self.foregroundAppID = foregroundAppID
        self.observationRevision = observationRevision
        self.focusedElementID = focusedElementID
    }
}

/// Platform boundary. Return `.unknown` if cancellation or a transport failure
/// occurs after an input may have reached the system. For segmented input or
/// gestures, check cancellation before every submission and never continue after
/// cancellation; report confirmed partial delivery as `.sent` with detail, and
/// uncertain delivery as `.unknown`. Throw only when input is known not to have
/// been submitted; the coordinator converts such errors to a `.notSent` receipt.
/// Adapters must report focus explicitly in observations; text input is dispatched
/// only when the addressed element is confirmed focused by the current observation.
public protocol DeviceDriver: Sendable {
    var capabilities: Set<DeviceCapability> { get }
    /// A quick status read while an in-flight operation awaits system permission.
    var awaitingSystemAuthorization: Bool { get async }
    func currentContext() async throws -> DeviceContext
    func observe() async -> ObservationResult
    func perform(_ action: Action, using observation: DeviceObservation) async throws -> ActionReceipt
}

public extension DeviceDriver {
    var awaitingSystemAuthorization: Bool { get async { false } }
}

/// Explicitly reports unsupported capabilities until a real iOS bridge exists.
/// This driver is for wiring the app and core; it is not evidence of device support.
public struct UnavailableDeviceDriver: DeviceDriver {
    public let capabilities: Set<DeviceCapability> = []

    public init() {}

    public func currentContext() async throws -> DeviceContext {
        throw DeviceError.unavailable("iOS automation bridge is not configured")
    }

    public func observe() async -> ObservationResult {
        .unavailable(.unsupported)
    }

    public func perform(_ action: Action, using observation: DeviceObservation) async throws -> ActionReceipt {
        throw DeviceError.unsupported(action.requiredCapability)
    }
}
