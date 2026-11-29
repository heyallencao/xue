import Foundation

private enum ExecutionCancellation: Error {
    case beforeDelivery
    case duringDelivery
}

private enum ExecutionFailure: Error {
    case inputNotSent
}

public actor ExecutionCoordinator {
    /// Host-issued identity for one run sharing this device coordinator. Keep the
    /// same owner for its observations and inputs, and replace it on every reset.
    public struct OperationOwner: Hashable, Sendable {
        private let identifier = UUID()
        public init() {}
    }

    public nonisolated let capabilities: Set<DeviceCapability>
    private let driver: any DeviceDriver
    private let authorizer: any ActionAuthorizer
    private let verifier: any GoalVerifier
    private var busy = false
    private var observing = false
    private var lastObservedRevisionByDevice: [String: UInt64] = [:]
    private var lastConsumedRevisionByDevice: [String: UInt64] = [:]
    private var inFlight: Task<ActionReceipt, Error>?
    private var observationInFlight: Task<ObservationResult, Never>?
    private var executionOwner: OperationOwner?
    private var observationOwner: OperationOwner?

    public init(
        driver: any DeviceDriver,
        authorizer: any ActionAuthorizer = DenyAllActionAuthorizer(),
        verifier: any GoalVerifier = StructuredObservationVerifier()
    ) {
        self.driver = driver
        self.capabilities = driver.capabilities
        self.authorizer = authorizer
        self.verifier = verifier
    }

    public var isBusy: Bool { busy || observing }

    public var awaitingSystemAuthorization: Bool {
        get async { await driver.awaitingSystemAuthorization }
    }

    /// Permission state is meaningful only for the run currently using the driver.
    public func awaitingSystemAuthorization(owner: OperationOwner) async -> Bool {
        guard ownsActiveOperation(owner) else { return false }
        let waiting = await driver.awaitingSystemAuthorization
        return waiting && ownsActiveOperation(owner)
    }

    private func ownsActiveOperation(_ owner: OperationOwner) -> Bool {
        (busy && executionOwner == owner) || (observing && observationOwner == owner)
    }

    public func observe(owner: OperationOwner? = nil) async -> ObservationResult {
        guard !busy, !observing else {
            return .unavailable(.failed(source: nil, reason: "A device operation is already in progress."))
        }
        observing = true
        defer { observing = false }
        return await observeCancellably(owner: owner)
    }

    /// Keep one coordinator per device and reuse it; mutual exclusion and consumed
    /// revision tracking are instance-scoped. Callers must observe again after this
    /// call before planning another operation. `targetFingerprint` must come from trusted
    /// task and observation state, not a model-supplied label alone.
    public func execute(
        _ action: Action,
        using observation: DeviceObservation,
        targetFingerprint: String,
        expectation: GoalExpectation? = nil,
        approval: Approval? = nil,
        owner: OperationOwner? = nil
    ) async throws -> ExecutionReport {
        guard !busy, !observing else { throw DeviceError.busy }
        guard !Task.isCancelled else { throw DeviceError.stopped }
        if let validationError = action.validationError {
            throw DeviceError.invalidAction(validationError)
        }
        if let consumedRevision = lastConsumedRevisionByDevice[observation.deviceID], observation.revision <= consumedRevision {
            throw DeviceError.staleObservation
        }
        if let newerObservedRevision = lastObservedRevisionByDevice[observation.deviceID], observation.revision < newerObservedRevision {
            throw DeviceError.staleObservation
        }
        if case let .enterText(elementID, _) = action.kind {
            guard observation.elements.first(where: { $0.identifier == elementID })?.focusState == .focused else {
                throw DeviceError.focusNotConfirmed(elementID: elementID)
            }
        }
        switch authorizer.decision(for: action, using: observation) {
        case .allow:
            break
        case let .deny(reason):
            throw DeviceError.unauthorized(reason)
        case .requireApproval:
            guard let approval,
                  approval.permits(action: action, observation: observation, targetFingerprint: targetFingerprint)
            else { throw DeviceError.approvalRequired }
        }
        guard driver.capabilities.contains(action.requiredCapability) else {
            throw DeviceError.unsupported(action.requiredCapability)
        }

        lastConsumedRevisionByDevice[observation.deviceID] = observation.revision
        busy = true
        executionOwner = owner
        defer {
            busy = false
            executionOwner = nil
            inFlight = nil
        }

        let operation = Task {
            let context: DeviceContext
            do {
                context = try await driver.currentContext()
            } catch {
                if Task.isCancelled { throw ExecutionCancellation.beforeDelivery }
                throw error
            }
            guard !Task.isCancelled else { throw ExecutionCancellation.beforeDelivery }
            guard context.deviceID == observation.deviceID else {
                throw DeviceError.staleObservation
            }
            guard context.foregroundAppID == observation.foregroundAppID else {
                throw DeviceError.wrongForegroundApp(
                    expected: observation.foregroundAppID,
                    actual: context.foregroundAppID
                )
            }
            guard context.observationRevision == observation.revision else {
                throw DeviceError.staleObservation
            }
            if case let .enterText(elementID, _) = action.kind, context.focusedElementID != elementID {
                throw DeviceError.focusNotConfirmed(elementID: elementID)
            }
            guard !Task.isCancelled else { throw ExecutionCancellation.beforeDelivery }
            do {
                return try await driver.perform(action, using: observation)
            } catch {
                if Task.isCancelled { throw ExecutionCancellation.duringDelivery }
                throw ExecutionFailure.inputNotSent
            }
        }
        inFlight = operation

        do {
            let receipt = try await withTaskCancellationHandler {
                try await operation.value
            } onCancel: {
                operation.cancel()
            }
            let result: GoalResult
            if let expectation {
                let postActionObservation = await observeCancellably(owner: owner)
                if case let .available(current) = postActionObservation {
                    if current.deviceID != observation.deviceID {
                        result = .unconfirmed(reason: "Post-action observation came from a different device.")
                    } else if current.revision <= observation.revision {
                        result = .unconfirmed(reason: "Post-action observation is not newer than the action context.")
                    } else {
                        result = verifier.verify(expectation, against: postActionObservation)
                    }
                } else {
                    result = verifier.verify(expectation, against: postActionObservation)
                }
            } else {
                switch receipt.delivery {
                case .notSent:
                    result = .unconfirmed(reason: "The action was not delivered; observe and reauthorize before retrying.")
                case .sent:
                    result = .unconfirmed(reason: "Delivery does not prove the requested goal was achieved; observe and verify it.")
                case .unknown:
                    result = .unconfirmed(reason: "Delivery is unknown; do not resend automatically.")
                }
            }
            return ExecutionReport(receipt: receipt, result: result)
        } catch ExecutionCancellation.beforeDelivery {
            return ExecutionReport(
                receipt: ActionReceipt(delivery: .notSent, detail: "Stopped before the device input was submitted."),
                result: .unconfirmed(reason: "No input was submitted; observe and reauthorize before retrying.")
            )
        } catch ExecutionFailure.inputNotSent {
            return ExecutionReport(
                receipt: ActionReceipt(delivery: .notSent, detail: "The device adapter did not submit the input."),
                result: .unconfirmed(reason: "The action was not delivered; observe and reauthorize before retrying.")
            )
        } catch ExecutionCancellation.duringDelivery {
            return ExecutionReport(
                receipt: ActionReceipt(delivery: .unknown, detail: "Stopped during device operation; delivery could not be confirmed."),
                result: .unconfirmed(reason: "The operation was stopped after it started; observe before taking another action.")
            )
        } catch is CancellationError {
            return ExecutionReport(
                receipt: ActionReceipt(delivery: .unknown, detail: "Stopped during device operation; delivery could not be confirmed."),
                result: .unconfirmed(reason: "The operation was stopped after it started; observe before taking another action.")
            )
        }
    }

    private func observeCancellably(owner: OperationOwner?) async -> ObservationResult {
        guard driver.capabilities.contains(.accessibilityRead) || driver.capabilities.contains(.screenshot) else {
            return .unavailable(.unsupported)
        }
        let operation = Task<ObservationResult, Never> { [self] in
            let result = await observeFromDriver()
            guard !Task.isCancelled else {
                return .unavailable(.cancelled)
            }
            return result
        }
        observationInFlight = operation
        observationOwner = owner
        defer {
            observationInFlight = nil
            observationOwner = nil
        }
        return await withTaskCancellationHandler {
            await operation.value
        } onCancel: {
            operation.cancel()
        }
    }

    private func observeFromDriver() async -> ObservationResult {
        let result = await driver.observe()
        guard case let .available(observation) = result else { return result }
        let sourceCapability: DeviceCapability
        switch observation.source {
        case .accessibilityTree:
            sourceCapability = .accessibilityRead
        case .screenshot, .textRecognition:
            sourceCapability = .screenshot
        }
        guard driver.capabilities.contains(sourceCapability) else { return .unavailable(.unsupported) }
        let priorRevision = [
            lastObservedRevisionByDevice[observation.deviceID],
            lastConsumedRevisionByDevice[observation.deviceID]
        ]
        .compactMap { $0 }
        .max()
        if let priorRevision, observation.revision <= priorRevision {
            return .unavailable(.failed(
                source: observation.source,
                reason: "The device observation revision did not increase."
            ))
        }
        // Housekeeping (B4): the coordinator is documented one-per-device, but
        // a device id can change across re-provisioning; stale per-device
        // revision state must not accumulate unbounded. Resetting on overflow
        // is always safe — stale-revision checks then simply start fresh.
        if lastObservedRevisionByDevice.count > 8 || lastConsumedRevisionByDevice.count > 8 {
            lastObservedRevisionByDevice = [:]
            lastConsumedRevisionByDevice = [:]
        }
        lastObservedRevisionByDevice[observation.deviceID] = observation.revision
        return result
    }

    /// Run cancellation must present its owner. A delayed stop from another run
    /// cannot cancel the device work that has since acquired this coordinator.
    public func stop(owner: OperationOwner) {
        if executionOwner == owner { inFlight?.cancel() }
        if observationOwner == owner { observationInFlight?.cancel() }
    }

    /// Host-wide emergency stop, irrespective of run ownership. Run adapters must
    /// use stop(owner:). A system input already submitted cannot be withdrawn.
    public func stop() {
        inFlight?.cancel()
        observationInFlight?.cancel()
    }
}
