import Foundation
import PiSwiftAgent
import XueAgent
import XueCore

/// Cross-run device cancellation ownership (2026-11-19 review): every
/// DeviceAgentTools instance holds its own coordinator OperationOwner, so a
/// delayed stop from an old run cannot cancel a newer run's in-flight
/// observation on the shared coordinator. The host-wide emergency stop stays
/// owner-independent.
func runDeviceOwnershipChecks() async throws {
    func ownershipRequire(_ condition: Bool, _ message: String) throws {
        guard condition else { throw CheckFailure(message: message) }
    }
    let policy = OwnershipAllowAuthorizer()

    // Old instance finished, new instance is mid-observation: old.stop() must
    // leave the new observation alone.
    let gate = OwnershipGateDriver()
    let coordinator = ExecutionCoordinator(driver: gate, authorizer: policy)
    let old = DeviceAgentTools(coordinator: coordinator, authorizer: policy, modelIdentifier: "test-model")
    await old.resetForRun(taskDescription: "old-run")
    _ = await old.finish(status: .stopped(reason: "old run ended"))
    let fresh = DeviceAgentTools(coordinator: coordinator, authorizer: policy, modelIdentifier: "test-model")
    await fresh.resetForRun(taskDescription: "new-run")
    let observe = try OwnershipObserveTool(fresh)
    let observation = Task { try await observe.execute(UUID().uuidString, [:], nil, nil) }
    try await OwnershipWait("the new run's observation never reached the driver") {
        await gate.enteredObservations >= 1
    }
    // The delayed cancellation path: the previous run's fire-and-forget stop.
    await old.stop()
    await gate.release()
    let survived = try await observation.value
    try ownershipRequire(survived.text.contains("\"observed\""),
                         "a delayed stop from the finished run cancelled the new run's observation: \(survived.text)")
    try ownershipRequire(await fresh.terminalStatus == nil, "the new run inherited a terminal status from the old stop")

    // The owning instance's own stop still cancels its own in-flight observation.
    let scopedGate = OwnershipGateDriver()
    let scopedCoordinator = ExecutionCoordinator(driver: scopedGate, authorizer: policy)
    let scoped = DeviceAgentTools(coordinator: scopedCoordinator, authorizer: policy, modelIdentifier: "test-model")
    await scoped.resetForRun(taskDescription: "scoped-run")
    let scopedObserve = try OwnershipObserveTool(scoped)
    let scopedTask = Task { try await scopedObserve.execute(UUID().uuidString, [:], nil, nil) }
    try await OwnershipWait("the scoped observation never reached the driver") {
        await scopedGate.enteredObservations >= 1
    }
    await scoped.stop()
    let scopedResult = try await scopedTask.value
    try ownershipRequire(scopedResult.text.contains("stopped"),
                         "the owning instance's stop did not cancel its own observation: \(scopedResult.text)")
    try ownershipRequire(await scoped.terminalStatus != nil, "the owning stop did not record its terminal status")

    // The host-wide emergency stop remains owner-independent.
    let emergencyGate = OwnershipGateDriver()
    let emergencyCoordinator = ExecutionCoordinator(driver: emergencyGate, authorizer: policy)
    let emergency = DeviceAgentTools(coordinator: emergencyCoordinator, authorizer: policy, modelIdentifier: "test-model")
    await emergency.resetForRun(taskDescription: "emergency-run")
    let emergencyObserve = try OwnershipObserveTool(emergency)
    let emergencyTask = Task { try await emergencyObserve.execute(UUID().uuidString, [:], nil, nil) }
    try await OwnershipWait("the emergency observation never reached the driver") {
        await emergencyGate.enteredObservations >= 1
    }
    await emergencyCoordinator.stop()
    let emergencyResult = try await emergencyTask.value
    try ownershipRequire(emergencyResult.text.contains("stopped"),
                         "the host-wide emergency stop no longer cancels an active observation: \(emergencyResult.text)")

    print("Device ownership checks passed (delayed cross-run stop, scoped stop, emergency stop).")
}

private func OwnershipObserveTool(_ tools: DeviceAgentTools) throws -> AgentTool {
    guard let observe = tools.tools().first(where: { $0.name == "device_observe" }) else {
        throw CheckFailure(message: "device_observe was not advertised by the tools provider")
    }
    return observe
}

/// Presents an actor-isolated handle over a specific coordinator's gate driver,
/// so each scenario observes exactly its own driver's counters.

private func OwnershipWait(
    _ message: String,
    within seconds: Int = 5,
    condition: () async -> Bool
) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
    while !(await condition()) {
        guard ContinuousClock.now < deadline else { throw CheckFailure(message: message) }
        try await Task.sleep(for: .milliseconds(5))
    }
}

private struct OwnershipAllowAuthorizer: ActionAuthorizer {
    func decision(for action: Action, using observation: DeviceObservation) -> AuthorizationDecision {
        .allow
    }
}

/// Observes into a gate that only releases on demand; cancellation surfaces
/// as an unavailable observation, which the tool maps to a stopped result.
private actor OwnershipGateDriver: DeviceDriver {
    nonisolated let capabilities: Set<DeviceCapability> = Set(DeviceCapability.allCases)
    private(set) var enteredObservations = 0
    private var released = false

    func observe() async -> ObservationResult {
        enteredObservations += 1
        while !released {
            if Task.isCancelled { return .unavailable(.cancelled) }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return .available(DeviceObservation(
            deviceID: "phone", foregroundAppID: "reader", revision: 1,
            source: .accessibilityTree, elements: [ObservedElement(identifier: "target", value: "NBA")]
        ))
    }

    func currentContext() async throws -> DeviceContext {
        DeviceContext(deviceID: "phone", foregroundAppID: "reader", observationRevision: 1)
    }

    func perform(_ action: Action, using observation: DeviceObservation) async throws -> ActionReceipt {
        ActionReceipt(delivery: .sent)
    }

    func release() { released = true }
}

private extension AgentToolResult {
    var text: String {
        content.compactMap {
            if case .text(let text) = $0 { return text.text }
            return nil
        }.joined()
    }
}
