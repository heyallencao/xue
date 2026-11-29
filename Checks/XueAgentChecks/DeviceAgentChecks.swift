import Foundation
import PiSwiftAI
import PiSwiftAgent
import XueAgent
import XueCore

/// Check-only policy: every action needs approval. Model arguments never grant
/// permission to execute an action.
private struct RequireDeviceApprovalAuthorizer: ActionAuthorizer {
    func decision(for action: Action, using observation: DeviceObservation) -> AuthorizationDecision {
        .requireApproval
    }
}

/// Invoked by the executable's main entry point; all device work uses controlled
/// drivers. These checks never connect to a phone, BridgeProbe, or a model service.
func runDeviceAgentChecks() async throws {
    try await DeviceCheckTaskNavigationAuthorization()
    try await DeviceCheckFullAccessMode()
    try await DeviceCheckTaskRedactedScreenAuthorization()
    try await DeviceCheckCompositeActions()
    try await DeviceCheckWaitFor()
    try await DeviceCheckUnsupported()
    try await DeviceCheckApprovalDenialAndPolicy()
    try await DeviceCheckReapprovalUsesNewestObservation()
    try await DeviceCheckGeometryChangeRequiresReapproval()
    try await DeviceCheckApprovalChurnIsBounded()
    try await DeviceCheckApprovalReturnFailure()
    try await DeviceCheckCoordinateApprovalIgnoresUnrelatedPixels()
    try await DeviceCheckFocusChanges()
    try await DeviceCheckStaleObservations()
    try await DeviceCheckUnknownDeliveryIsTerminal()
    try await DeviceCheckRepeatedNotSentSelfChecksThenStops()
    try await DeviceCheckAppLaunchRefusedGradesImmediately()
    try await DeviceCheckObservationFailureCarriesStageCode()
    try await DeviceCheckFreshIndependentVerification()
    try await DeviceCheckUploadFiltering()
    try await DeviceCheckPostActionUploadDenial()
    try await DeviceCheckCancellationReachesDriver()
    try await DeviceCheckStoppedApprovalAndLateReply()
    try await DeviceCheckCancelledSensitiveConfirmation()
    try await DeviceCheckHistoryAndActionBudget()
    try await DeviceCheckBatchOrderedExecution()
    try await DeviceCheckBatchExpectationStopsPartially()
    try await DeviceCheckBatchNotSentContinuesRunGate()
    try await DeviceCheckBatchApprovalPerStep()
    try await DeviceCheckBatchStopInterruptsMidBatch()
    try await DeviceCheckBatchValidation()
    try await DeviceCheckBatchBudgetCountsEachStep()
    try await DeviceCheckStallLadderEscalatesAndStops()
    try await DeviceCheckStallResetsWhenApproachChanges()
    try await DeviceCheckIrreversibleGateRequiresStatePlan()
    try await DeviceCheckIrreversibleGateAcceptsEffectPlan()
    try await DeviceCheckIrreversibleGateIndependentOfFullAccess()
    try await DeviceCheckIrreversibleGateInBatchPrevalidation()
    try await DeviceCheckRecoveryInjectionDeduplicatesAndReappears()
    try await DeviceCheckRecoveryInjectedOnActionResult()
    try await DeviceCheckBatchTapTextCannotBypassVerificationGate()
    print("Device tool checks passed (39 controlled behavior groups).")
}

private func DeviceCheckTaskNavigationAuthorization() async throws {
    let policy = TaskNavigationAuthorizer()
    for label in ["NBA", "首页", "返回", "最新篮球消息"] {
        try DeviceCheckRequire(policy.decision(for: Action(kind: .tap(elementID: "target")), using: DeviceCheckObservation(1, label: label)) == .allow, "ordinary navigation required approval")
    }
    let valueLabelled = DeviceObservation(deviceID: "phone", foregroundAppID: "reader", revision: 1, source: .accessibilityTree, elements: [ObservedElement(identifier: "target", value: "NBA")])
    try DeviceCheckRequire(policy.decision(for: Action(kind: .tap(elementID: "target")), using: valueLabelled) == .allow, "value-labelled navigation required approval")
    for label in ["发送", "确认付款", "删除", "修改账号", "保存", "Buy now", "Confirm", "Submit"] {
        try DeviceCheckRequire(policy.decision(for: Action(kind: .tap(elementID: "target")), using: DeviceCheckObservation(1, label: label)) == .requireApproval, "consequential action bypassed approval")
    }
    // System alert buttons: granting permissions stays behind approval, but
    // dismissing must not — "不允许" contains "允许", "don't allow" contains
    // "allow", so dismissal prefixes are matched first.
    for label in ["允许", "授权", "允许通知", "Allow", "好"] {
        try DeviceCheckRequire(policy.decision(for: Action(kind: .tap(elementID: "target")), using: DeviceCheckObservation(1, label: label)) == .requireApproval, "an alert permission grant bypassed approval (\(label))")
    }
    for label in ["不允许", "不允许通知", "不同意", "暂不", "以后再说", "取消", "Don't Allow", "Not Now"] {
        try DeviceCheckRequire(policy.decision(for: Action(kind: .tap(elementID: "target")), using: DeviceCheckObservation(1, label: label)) == .allow, "dismissing an alert required approval (\(label))")
    }
    try DeviceCheckRequire(policy.decision(for: Action(kind: .tapCoordinate(x: 20, y: 20)), using: DeviceCheckObservation(1, label: "NBA")) == .allow, "coordinates on a known navigation target required approval")
    try DeviceCheckRequire(policy.decision(for: Action(kind: .tapCoordinate(x: 20, y: 20)), using: DeviceCheckObservation(1, label: "付款")) == .requireApproval, "coordinates bypassed a consequential target")
    try DeviceCheckRequire(policy.decision(for: Action(kind: .tapCoordinate(x: 900, y: 900)), using: DeviceCheckObservation(1)) == .requireApproval, "unbound coordinates bypassed target checks")
    let sensitive = policy.decision(for: Action(kind: .enterText(elementID: "password", text: "test")), using: DeviceCheckSensitiveObservation(1))
    guard case .deny = sensitive else { throw DeviceCheckFailure("sensitive input was not denied") }
    let secureKeypad = DeviceObservation(deviceID: "phone", foregroundAppID: "lock-screen", revision: 1, source: .accessibilityTree, elements: [ObservedElement(identifier: "secret", isSensitive: true), ObservedElement(identifier: "digit", label: "1")])
    guard case .deny = policy.decision(for: Action(kind: .tap(elementID: "digit")), using: secureKeypad) else {
        throw DeviceCheckFailure("secure keypad digit was allowed through navigation policy")
    }

    let driver = DeviceCheckDriver(observations: [
        DeviceCheckObservation(1, label: "NBA"), DeviceCheckObservation(2, label: "新闻"), DeviceCheckObservation(3, label: "最新消息")
    ])
    let interaction = DeviceCheckInteraction()
    let tools = DeviceAgentTools(coordinator: ExecutionCoordinator(driver: driver, authorizer: policy), authorizer: policy, interaction: interaction, modelIdentifier: "test-model")
    await tools.resetForRun(taskDescription: "Read basketball news")
    _ = try await DeviceCheckInvoke(tools, "device_observe")
    let first = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(1))
    let second = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(2))
    try DeviceCheckRequire(try DeviceCheckDelivery(first) == "sent" && DeviceCheckDelivery(second) == "sent", "navigation sequence did not execute")
    try DeviceCheckRequire(await driver.executions.count == 2, "navigation did not reach driver twice")
    try DeviceCheckRequire(await interaction.approvalPrompts.isEmpty, "ordinary task required per-step approvals")

    // Alert flow end to end: dismissing a permission dialog executes without
    // prompting; granting waits for the user approval, re-observes, and then
    // executes on the fresh observation.
    func alertObservation(_ revision: UInt64) -> DeviceObservation {
        DeviceObservation(
            deviceID: "phone", foregroundAppID: "reader", revision: revision, source: .accessibilityTree,
            elements: [
                ObservedElement(identifier: "alert-title", label: "「阅读」想给您发送通知", frame: ElementFrame(x: 10, y: 10, width: 300, height: 60), visibility: .visible, focusState: .notFocused),
                ObservedElement(identifier: "alert-allow", label: "允许", frame: ElementFrame(x: 10, y: 80, width: 140, height: 40), visibility: .visible, focusState: .notFocused),
                ObservedElement(identifier: "alert-deny", label: "不允许", frame: ElementFrame(x: 160, y: 80, width: 140, height: 40), visibility: .visible, focusState: .notFocused)
            ]
        )
    }
    let denyDriver = DeviceCheckDriver(observations: [alertObservation(1)])
    let denyInteraction = DeviceCheckInteraction()
    let denyTools = DeviceAgentTools(coordinator: ExecutionCoordinator(driver: denyDriver, authorizer: policy), authorizer: policy, interaction: denyInteraction, modelIdentifier: "test-model")
    await denyTools.resetForRun(taskDescription: "Handle the alert")
    _ = try await DeviceCheckInvoke(denyTools, "device_observe")
    let denied = try await DeviceCheckInvoke(denyTools, "device_act", DeviceCheckAction(1, action: ["kind": "tap", "elementID": "alert-deny"]))
    try DeviceCheckRequire(try DeviceCheckDelivery(denied) == "sent", "dismissing a permission alert did not execute")
    try DeviceCheckRequire(await denyInteraction.approvalPrompts.isEmpty, "dismissing a permission alert prompted for approval")

    let grantDriver = DeviceCheckDriver(observations: [alertObservation(1), alertObservation(2), alertObservation(3)])
    let grantInteraction = DeviceCheckInteraction(approvals: [true])
    let grantTools = DeviceAgentTools(coordinator: ExecutionCoordinator(driver: grantDriver, authorizer: policy), authorizer: policy, interaction: grantInteraction, modelIdentifier: "test-model")
    await grantTools.resetForRun(taskDescription: "Handle the alert")
    _ = try await DeviceCheckInvoke(grantTools, "device_observe")
    let granted = try await DeviceCheckInvoke(grantTools, "device_act", DeviceCheckAction(1, action: ["kind": "tap", "elementID": "alert-allow"]))
    try DeviceCheckRequire(try DeviceCheckDelivery(granted) == "sent", "an approved permission grant did not execute")
    try DeviceCheckRequire(await grantInteraction.approvalPrompts.count == 1, "granting a permission alert bypassed the approval prompt")
    let grantExecutions = await grantDriver.executions
    try DeviceCheckRequire(grantExecutions.count == 1 && grantExecutions[0].observation.revision >= 2, "an approved grant executed on a stale observation")
}

private func DeviceCheckTaskRedactedScreenAuthorization() async throws {
    let policy = TaskNavigationAuthorizer()
    let driver = DeviceCheckDriver(observations: [DeviceCheckSensitiveObservation(1), DeviceCheckSensitiveObservation(2)])
    let interaction = DeviceCheckInteraction()
    let tools = DeviceAgentTools(coordinator: ExecutionCoordinator(driver: driver, authorizer: policy), authorizer: policy, interaction: interaction, includeScreenshot: true, redactedScreenContentAuthorized: true, modelIdentifier: "test-model")
    await tools.resetForRun(taskDescription: "Read public content")
    for _ in 0..<2 {
        let result = try await DeviceCheckInvoke(tools, "device_observe")
        try DeviceCheckRequire(try DeviceCheckStatus(result) == "observed", "task-authorized redacted observation failed")
        try DeviceCheckRequire(!DeviceCheckText(result).contains("PRIVATE-OBSERVED-VALUE"), "sensitive value escaped filtering")
        try DeviceCheckRequire(DeviceCheckImages(result).isEmpty, "sensitive screen image escaped filtering")
    }
    try DeviceCheckRequire(await interaction.sensitivePrompts.isEmpty, "redacted screen authorization prompted on every page")
}

private func DeviceCheckCompositeActions() async throws {
    let policy = TaskNavigationAuthorizer()
    // tapText: resolves against a fresh capture and executes as a tap.
    let driver = DeviceCheckDriver(observations: [
        DeviceCheckObservation(1, label: "Home"),
        DeviceCheckObservation(2, label: "NBA"),
        DeviceCheckObservation(3, label: "Page")
    ])
    let interaction = DeviceCheckInteraction()
    let tools = DeviceAgentTools(coordinator: ExecutionCoordinator(driver: driver, authorizer: policy), authorizer: policy, interaction: interaction, modelIdentifier: "test-model")
    await tools.resetForRun(taskDescription: "Open NBA")
    _ = try await DeviceCheckInvoke(tools, "device_observe")
    let result = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(1, action: ["kind": "tapText", "text": "NBA"]))
    try DeviceCheckRequire(try DeviceCheckDelivery(result) == "sent", "tapText did not execute")
    let executions = await driver.executions
    try DeviceCheckRequire(executions.count == 1 && executions[0].action == Action(kind: .tap(elementID: "target")), "tapText did not resolve to a tap")
    try DeviceCheckRequire(executions[0].observation.revision == 2, "tapText executed against a stale capture")
    try DeviceCheckRequire(await interaction.approvalPrompts.isEmpty, "tapText on a navigation label required approval")

    // Ambiguous match: multiple candidates in ONE capture resolve to nothing
    // and stay recoverable without executing anything.
    func ambiguousObservation(_ revision: UInt64) -> DeviceObservation {
        DeviceObservation(deviceID: "phone", foregroundAppID: "shop", revision: revision, source: .accessibilityTree, elements: [
            ObservedElement(identifier: "first", label: "NBA", frame: ElementFrame(x: 10, y: 10, width: 100, height: 40)),
            ObservedElement(identifier: "second", label: "NBA", frame: ElementFrame(x: 10, y: 80, width: 100, height: 40))
        ])
    }
    let ambiguous = DeviceCheckDriver(observations: [
        DeviceCheckObservation(1, label: "Home"),
        ambiguousObservation(2),
        DeviceCheckObservation(3, label: "Page")
    ])
    let ambiguousTools = DeviceAgentTools(coordinator: ExecutionCoordinator(driver: ambiguous, authorizer: policy), authorizer: policy, modelIdentifier: "test-model")
    await ambiguousTools.resetForRun(taskDescription: "Open NBA")
    _ = try await DeviceCheckInvoke(ambiguousTools, "device_observe")
    let ambiguousResult = try await DeviceCheckInvoke(ambiguousTools, "device_act", DeviceCheckAction(1, action: ["kind": "tapText", "text": "NBA"]))
    try DeviceCheckRequire(try DeviceCheckStatus(ambiguousResult) == "targetUnavailable", "ambiguous tapText did not refuse")
    try DeviceCheckRequire(await ambiguous.executions.isEmpty, "ambiguous tapText reached the driver")

    // goBack: taps a single back button; without one, performs the edge swipe.
    let backDriver = DeviceCheckDriver(observations: [
        DeviceCheckObservation(1, label: "Home"),
        DeviceCheckObservation(2, label: "返回", identifier: "back-btn"),
        DeviceCheckObservation(3, label: "Home")
    ])
    let backTools = DeviceAgentTools(coordinator: ExecutionCoordinator(driver: backDriver, authorizer: policy), authorizer: policy, modelIdentifier: "test-model")
    await backTools.resetForRun(taskDescription: "Go back")
    _ = try await DeviceCheckInvoke(backTools, "device_observe")
    let backResult = try await DeviceCheckInvoke(backTools, "device_act", DeviceCheckAction(1, action: ["kind": "goBack"]))
    try DeviceCheckRequire(try DeviceCheckDelivery(backResult) == "sent", "goBack with a back button did not execute")
    let backExecutions = await backDriver.executions
    try DeviceCheckRequire(backExecutions.count == 1 && backExecutions[0].action == Action(kind: .tap(elementID: "back-btn")), "goBack did not tap the back button")

    let swipeDriver = DeviceCheckDriver(observations: [
        DeviceCheckObservation(1, label: "Home"),
        DeviceCheckObservation(2, label: "Content"),
        DeviceCheckObservation(3, label: "Home")
    ])
    let swipeTools = DeviceAgentTools(coordinator: ExecutionCoordinator(driver: swipeDriver, authorizer: policy), authorizer: policy, modelIdentifier: "test-model")
    await swipeTools.resetForRun(taskDescription: "Go back without a button")
    _ = try await DeviceCheckInvoke(swipeTools, "device_observe")
    let swipeResult = try await DeviceCheckInvoke(swipeTools, "device_act", DeviceCheckAction(1, action: ["kind": "goBack"]))
    try DeviceCheckRequire(try DeviceCheckDelivery(swipeResult) == "sent", "goBack edge swipe did not execute")
    let swipeExecutions = await swipeDriver.executions
    try DeviceCheckRequire(swipeExecutions.count == 1, "goBack fallback executed nothing")
    guard case .swipe = swipeExecutions[0].action.kind else {
        throw DeviceCheckFailure("goBack fallback was not the edge swipe")
    }
}

private func DeviceCheckWaitFor() async throws {
    let policy = TaskNavigationAuthorizer()
    // Appears: matched on the second poll; the exported revision is usable
    // for a subsequent device_act without another observe.
    let driver = DeviceCheckDriver(observations: [
        DeviceCheckObservation(1, label: "Loading"),
        DeviceCheckObservation(2, label: "Other"),
        DeviceCheckObservation(3, label: "NBA"),
        DeviceCheckObservation(4, label: "NBA Page")
    ])
    let tools = DeviceAgentTools(coordinator: ExecutionCoordinator(driver: driver, authorizer: policy), authorizer: policy, modelIdentifier: "test-model")
    await tools.resetForRun(taskDescription: "Wait for content")
    _ = try await DeviceCheckInvoke(tools, "device_observe")
    let matched = try await DeviceCheckInvoke(tools, "device_wait_for", ["text": AnyCodable("NBA"), "timeoutSeconds": AnyCodable(2)])
    try DeviceCheckRequire(try DeviceCheckStatus(matched) == "matched", "wait_for did not report the match")
    let revision = try DeviceCheckRevision(matched)
    let act = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(UInt64(revision!)!))
    try DeviceCheckRequire(try DeviceCheckDelivery(act) == "sent", "device_act could not use the wait_for revision")

    // Gone: waits until the text disappears from a non-empty screen.
    let goneDriver = DeviceCheckDriver(observations: [
        DeviceCheckObservation(1, label: "Loading"),
        DeviceCheckObservation(2, label: "NBA"),
        DeviceCheckObservation(3, label: "Other"),
        DeviceCheckObservation(4, label: "Loaded")
    ])
    let goneTools = DeviceAgentTools(coordinator: ExecutionCoordinator(driver: goneDriver, authorizer: policy), authorizer: policy, modelIdentifier: "test-model")
    await goneTools.resetForRun(taskDescription: "Wait for loader to leave")
    _ = try await DeviceCheckInvoke(goneTools, "device_observe")
    let gone = try await DeviceCheckInvoke(goneTools, "device_wait_for", ["text": AnyCodable("NBA"), "gone": AnyCodable(true), "timeoutSeconds": AnyCodable(2)])
    try DeviceCheckRequire(try DeviceCheckStatus(gone) == "matched", "wait_for gone did not detect the disappearance")
}

private func DeviceCheckUnsupported() async throws {
    let policy = RequireDeviceApprovalAuthorizer()
    let coordinator = ExecutionCoordinator(driver: UnavailableDeviceDriver(), authorizer: policy)
    let tools = DeviceAgentTools(coordinator: coordinator, authorizer: policy, modelIdentifier: "test-model")
    await tools.resetForRun(taskDescription: "Observe the device")
    let result = try await DeviceCheckInvoke(tools, "device_observe")
    try DeviceCheckRequire(try DeviceCheckStatus(result) == "unsupported", "Unavailable driver did not report unsupported")
    try DeviceCheckRequire(result.terminate == true && result.isError == true, "Unsupported device did not end the run")
    try DeviceCheckRequire(try DeviceCheckBody(result)["observation"] == nil, "Unsupported device invented an observation")
    try DeviceCheckRequire(DeviceCheckImages(result).isEmpty, "Unsupported device invented an image")
    try DeviceCheckRequire(await tools.steps.isEmpty, "Unsupported device invented an action")
    try DeviceCheckRequire(tools.tools().allSatisfy { $0.executionMode == .sequential }, "Device tools did not declare sequential execution")
    try DeviceCheckRequire(!tools.tools().contains { $0.name == "device_act" }, "unavailable driver advertised device actions")

    let limited = DeviceCheckDriver(observations: [DeviceCheckObservation(1)], capabilities: [.accessibilityRead, .tap])
    let interaction = DeviceCheckInteraction(approvals: [true])
    let limitedTools = DeviceAgentTools(coordinator: ExecutionCoordinator(driver: limited, authorizer: policy), authorizer: policy, interaction: interaction, modelIdentifier: "test-model")
    await limitedTools.resetForRun(taskDescription: "Read the page")
    let schema = limitedTools.tools().first { $0.name == "device_act" }!.parameters.mapValues(\.jsonValue)
    let schemaText = String(decoding: try JSONSerialization.data(withJSONObject: schema), as: UTF8.self)
    try DeviceCheckRequire(!schemaText.contains("pressKey") && !schemaText.contains("enterText"), "schema advertised unimplemented input kinds")
    _ = try await DeviceCheckInvoke(limitedTools, "device_observe")
    let unsupported = try await DeviceCheckInvoke(limitedTools, "device_act", DeviceCheckAction(1, action: ["kind": "pressKey", "key": "HOME"]))
    try DeviceCheckRequire(try DeviceCheckStatus(unsupported) == "unsupported", "unimplemented input did not report unsupported")
    try DeviceCheckRequire(await interaction.approvalPrompts.isEmpty, "unimplemented input asked for pointless approval")
    try DeviceCheckRequire(await limited.executions.isEmpty, "unimplemented input reached driver")
}

private func DeviceCheckApprovalDenialAndPolicy() async throws {
    let policy = RequireDeviceApprovalAuthorizer()
    let driver = DeviceCheckDriver(observations: [DeviceCheckObservation(1)])
    let interaction = DeviceCheckInteraction(approvals: [false])
    let tools = DeviceAgentTools(
        coordinator: ExecutionCoordinator(driver: driver, authorizer: policy),
        authorizer: policy,
        interaction: interaction,
        modelIdentifier: "test-model"
    )
    await tools.resetForRun(taskDescription: "Tap the target")
    _ = try await DeviceCheckInvoke(tools, "device_observe")
    let result = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(1))
    try DeviceCheckRequire(try DeviceCheckStatus(result) == "approvalDenied", "User rejection was not honored")
    try DeviceCheckRequire(await driver.executions.isEmpty, "Rejected action reached the driver")
    try DeviceCheckRequire(await interaction.approvalPrompts.count == 1, "Rejection did not pass through interaction")

    let deniedDriver = DeviceCheckDriver(observations: [DeviceCheckObservation(1)])
    let deniedPolicy = DeviceCheckDenyPolicy()
    let deniedTools = DeviceAgentTools(
        coordinator: ExecutionCoordinator(driver: deniedDriver, authorizer: deniedPolicy),
        authorizer: deniedPolicy,
        modelIdentifier: "test-model"
    )
    await deniedTools.resetForRun(taskDescription: "Tap the target")
    _ = try await DeviceCheckInvoke(deniedTools, "device_observe")
    let claimedApproval = DeviceCheckAction(1, action: ["kind": "tap", "elementID": "target", "approved": true])
    let denied = try await DeviceCheckInvoke(deniedTools, "device_act", claimedApproval)
    try DeviceCheckRequire(try DeviceCheckStatus(denied) == "policyDenied", "Model-supplied approval bypassed host policy")
    try DeviceCheckRequire(await deniedDriver.executions.isEmpty, "Host-denied action reached the driver")
    try DeviceCheckRequire(!DeviceCheckText(denied).contains("RAW-POLICY-REASON"), "Raw policy error entered the tool result")
}

private func DeviceCheckReapprovalUsesNewestObservation() async throws {
    let policy = RequireDeviceApprovalAuthorizer()
    let driver = DeviceCheckDriver(observations: [
        DeviceCheckObservation(1, app: "shop", label: "Open"),
        DeviceCheckObservation(2, app: "mail", label: "Archive"),
        DeviceCheckObservation(3, app: "mail", label: "Archive"),
        DeviceCheckObservation(4, app: "mail", label: "Archived")
    ])
    let interaction = DeviceCheckInteraction(approvals: [true, true])
    let tools = DeviceAgentTools(
        coordinator: ExecutionCoordinator(driver: driver, authorizer: policy),
        authorizer: policy,
        interaction: interaction,
        modelIdentifier: "test-model"
    )
    await tools.resetForRun(taskDescription: "Tap the approved target")
    _ = try await DeviceCheckInvoke(tools, "device_observe")
    let result = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(1))
    let executions = await driver.executions
    let prompts = await interaction.approvalPrompts
    try DeviceCheckRequire(executions.count == 1 && executions[0].observation.revision == 3, "Reapproval executed an older snapshot or never executed")
    try DeviceCheckRequire(prompts.map(\.targetAppID) == ["shop", "mail"], "Changed foreground app was not reapproved")
    try DeviceCheckRequire(prompts[0].targetSummary != prompts[1].targetSummary, "Changed semantic target was not shown for reapproval")
    try DeviceCheckRequire(try DeviceCheckRevision(result) == "4", "Action did not return the newest post-action observation")
    try DeviceCheckRequire(try DeviceCheckDelivery(result) == "sent", "Approved action did not preserve actual delivery")
}

private func DeviceCheckGeometryChangeRequiresReapproval() async throws {
    let policy = RequireDeviceApprovalAuthorizer()
    let driver = DeviceCheckDriver(observations: [
        DeviceCheckObservation(1, frameX: 10),
        DeviceCheckObservation(2, frameX: 80),
        DeviceCheckObservation(3, frameX: 80),
        DeviceCheckObservation(4, frameX: 80)
    ])
    let interaction = DeviceCheckInteraction(approvals: [true, true])
    let tools = DeviceAgentTools(
        coordinator: ExecutionCoordinator(driver: driver, authorizer: policy),
        authorizer: policy,
        interaction: interaction,
        modelIdentifier: "test-model"
    )
    await tools.resetForRun(taskDescription: "Tap a point after approval")
    _ = try await DeviceCheckInvoke(tools, "device_observe")
    _ = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(1, action: ["kind": "tapCoordinate", "x": 20, "y": 20]))
    try DeviceCheckRequire(await interaction.approvalPrompts.count == 2, "Geometry change reused a coordinate approval")
    let executions = await driver.executions
    try DeviceCheckRequire(executions.count == 1 && executions[0].observation.revision == 3, "Coordinate action did not reobserve after reapproval")
}

private func DeviceCheckApprovalChurnIsBounded() async throws {
    let policy = RequireDeviceApprovalAuthorizer()
    let driver = DeviceCheckDriver(observations: [
        DeviceCheckObservation(1, label: "A"), DeviceCheckObservation(2, label: "B"), DeviceCheckObservation(3, label: "C")
    ])
    let interaction = DeviceCheckInteraction(approvals: [true, true, true])
    let tools = DeviceAgentTools(
        coordinator: ExecutionCoordinator(driver: driver, authorizer: policy),
        authorizer: policy,
        interaction: interaction,
        modelIdentifier: "test-model",
        maxApprovalAttempts: 2
    )
    await tools.resetForRun(taskDescription: "Tap a stable target")
    _ = try await DeviceCheckInvoke(tools, "device_observe")
    let result = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(1))
    try DeviceCheckRequire(try DeviceCheckStatus(result) == "approvalBudgetExhausted", "Approval churn did not stop at its bound")
    try DeviceCheckRequire(await driver.executions.isEmpty, "A changing target executed without stable approval")
    try DeviceCheckRequire(await interaction.approvalPrompts.count == 2, "Approval bound counted incorrectly")
}

private func DeviceCheckFullAccessMode() async throws {
    let policy = TaskNavigationAuthorizer(fullAccessEnabled: true)
    for label in ["发送", "删除", "允许", "购买"] {
        try DeviceCheckRequire(policy.decision(for: Action(kind: .tap(elementID: "target")),
            using: DeviceCheckObservation(1, label: label)) == .allow, "full access still required a consequential-action approval")
    }
    try DeviceCheckRequire(policy.decision(for: Action(kind: .tapCoordinate(x: 200, y: 300)),
        using: DeviceCheckObservation(1)) == .allow, "full access still required coordinate approval")
    let secure = DeviceObservation(deviceID: "phone", foregroundAppID: "shop", revision: 1,
        source: .accessibilityTree, elements: [ObservedElement(identifier: "password", label: "密码", isSensitive: true)])
    guard case .deny = policy.decision(for: Action(kind: .enterText(elementID: "password", text: "fixture")), using: secure) else {
        throw DeviceCheckFailure("full access bypassed the sensitive-field input restriction")
    }
    let driver = DeviceCheckDriver(observations: [
        DeviceCheckObservation(1, label: "确认"), DeviceCheckObservation(2, label: "发送"), DeviceCheckObservation(3, label: "确认")
    ])
    let interaction = DeviceCheckInteraction()
    let tools = DeviceAgentTools(coordinator: ExecutionCoordinator(driver: driver, authorizer: policy),
        authorizer: policy, interaction: interaction, modelIdentifier: "test-model")
    await tools.resetForRun(taskDescription: "Execute the explicitly authorized task")
    _ = try await DeviceCheckInvoke(tools, "device_observe")
    let allowed = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(1))
    try DeviceCheckRequire(try DeviceCheckDelivery(allowed) == "sent", "the coordinator did not share the full-access policy")
    try DeviceCheckRequire(await interaction.approvalPrompts.isEmpty, "full access showed an action approval")
    // R3: the verification gate precedes approvals — full access removes
    // approvals, not the duty to verify an irreversible action.
    let gated = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(2))
    try DeviceCheckRequire(try DeviceCheckStatus(gated) == "needsVerificationPlan" && gated.terminate != true,
                           "full access bypassed the irreversible-action gate")
    policy.fullAccessEnabled = false
    _ = try await DeviceCheckInvoke(tools, "device_observe")
    let denied = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(3))
    try DeviceCheckRequire(try DeviceCheckStatus(denied) == "approvalDenied", "turning full access off did not restore confirmations")
    let prompts = await interaction.approvalPrompts
    let executions = await driver.executions
    try DeviceCheckRequire(prompts.count == 1 && executions.count == 1,
                           "the confirmation-mode action bypassed its refusal")
}

private func DeviceCheckApprovalReturnFailure() async throws {
    let policy = RequireDeviceApprovalAuthorizer()
    let driver = DeviceCheckDriver(observations: [DeviceCheckObservation(1), DeviceCheckObservation(2)])
    let interaction = DeviceCheckInteraction(approvals: [true], restoreAllowed: false)
    let tools = DeviceAgentTools(coordinator: ExecutionCoordinator(driver: driver, authorizer: policy),
        authorizer: policy, interaction: interaction, modelIdentifier: "test-model")
    await tools.resetForRun(taskDescription: "Return to the approved app before input")
    _ = try await DeviceCheckInvoke(tools, "device_observe")
    let result = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(1))
    try DeviceCheckRequire(try DeviceCheckStatus(result) == "approvalReturnFailed", "a failed app return became an approval denial or churn")
    try DeviceCheckRequire(await driver.executions.isEmpty, "a failed app restoration still dispatched input")
    try DeviceCheckRequire(await driver.observationCount == 1, "failed restoration read the approval UI as the target")
    try DeviceCheckRequire(await interaction.resumedAppIDs == ["shop"], "restoration was not bound to the approved app")
}

private func DeviceCheckCoordinateApprovalIgnoresUnrelatedPixels() async throws {
    func observation(_ revision: UInt64) -> DeviceObservation {
        let base = DeviceCheckObservation(revision)
        return DeviceObservation(deviceID: base.deviceID, foregroundAppID: base.foregroundAppID,
            revision: revision, source: base.source,
            elements: base.elements + [ObservedElement(identifier: "clock", label: "tick-\(revision)",
                frame: ElementFrame(x: 200, y: 500, width: 100, height: 40))],
            screenshotData: Data([UInt8(revision)]))
    }
    let policy = RequireDeviceApprovalAuthorizer()
    let driver = DeviceCheckDriver(observations: [observation(1), observation(2), observation(3)])
    let interaction = DeviceCheckInteraction(approvals: [true])
    let tools = DeviceAgentTools(coordinator: ExecutionCoordinator(driver: driver, authorizer: policy),
        authorizer: policy, interaction: interaction, includeScreenshot: true, modelIdentifier: "test-model")
    await tools.resetForRun(taskDescription: "Tap the stable approved target")
    _ = try await DeviceCheckInvoke(tools, "device_observe")
    let result = try await DeviceCheckInvoke(tools, "device_act",
        DeviceCheckAction(1, action: ["kind": "tapCoordinate", "x": 20, "y": 20]))
    try DeviceCheckRequire(try DeviceCheckDelivery(result) == "sent", "unrelated changing pixels invalidated coordinate approval")
    try DeviceCheckRequire(await interaction.approvalPrompts.count == 1, "clock or PiP changes caused repeated approval")
    try DeviceCheckRequire(await interaction.resumedAppIDs == ["shop"], "the host did not restore before reobservation")
    let executions = await driver.executions
    try DeviceCheckRequire(executions.count == 1 && executions[0].observation.revision == 2,
                           "the stable approval did not use a fresh target observation")
}

private func DeviceCheckFocusChanges() async throws {
    let policy = RequireDeviceApprovalAuthorizer()
    let driver = DeviceCheckDriver(observations: [
        DeviceCheckObservation(1, focus: .focused), DeviceCheckObservation(2, focus: .notFocused)
    ])
    let tools = DeviceAgentTools(
        coordinator: ExecutionCoordinator(driver: driver, authorizer: policy),
        authorizer: policy,
        interaction: DeviceCheckInteraction(approvals: [true]),
        modelIdentifier: "test-model"
    )
    await tools.resetForRun(taskDescription: "Enter test text")
    _ = try await DeviceCheckInvoke(tools, "device_observe")
    let textAction: [String: Any] = ["kind": "enterText", "elementID": "target", "text": "test"]
    let result = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(1, action: textAction))
    try DeviceCheckRequire(try DeviceCheckStatus(result) == "focusNotConfirmed", "Approval-time focus loss was not rejected")
    try DeviceCheckRequire(await driver.executions.isEmpty, "Text was sent after focus changed during approval")

    let allow = DeviceCheckAllowPolicy()
    let context = DeviceContext(deviceID: "phone", foregroundAppID: "shop", observationRevision: 1, focusedElementID: "other")
    let preflightDriver = DeviceCheckDriver(observations: [DeviceCheckObservation(1, focus: .focused)], contextOverride: context)
    let preflightTools = DeviceAgentTools(
        coordinator: ExecutionCoordinator(driver: preflightDriver, authorizer: allow),
        authorizer: allow,
        modelIdentifier: "test-model"
    )
    await preflightTools.resetForRun(taskDescription: "Enter test text")
    _ = try await DeviceCheckInvoke(preflightTools, "device_observe")
    let preflightResult = try await DeviceCheckInvoke(preflightTools, "device_act", DeviceCheckAction(1, action: textAction))
    try DeviceCheckRequire(try DeviceCheckStatus(preflightResult) == "focusNotConfirmed", "Coordinator preflight focus check was bypassed")
    try DeviceCheckRequire(await preflightDriver.executions.isEmpty, "Text reached driver.perform after preflight focus loss")
}

private func DeviceCheckStaleObservations() async throws {
    let allow = DeviceCheckAllowPolicy()
    let driver = DeviceCheckDriver(observations: [DeviceCheckObservation(1), DeviceCheckObservation(2)])
    let tools = DeviceAgentTools(coordinator: ExecutionCoordinator(driver: driver, authorizer: allow), authorizer: allow, modelIdentifier: "test-model")
    await tools.resetForRun(taskDescription: "Use current observations")
    _ = try await DeviceCheckInvoke(tools, "device_observe")
    _ = try await DeviceCheckInvoke(tools, "device_observe")
    let result = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(1))
    try DeviceCheckRequire(try DeviceCheckStatus(result) == "staleObservation", "Old model-provided revision was accepted")
    try DeviceCheckRequire(await driver.executions.isEmpty, "Stale model revision reached the device")

    let sharedDriver = DeviceCheckDriver(observations: [DeviceCheckObservation(1), DeviceCheckObservation(2)])
    let sharedCoordinator = ExecutionCoordinator(driver: sharedDriver, authorizer: allow)
    let sharedTools = DeviceAgentTools(coordinator: sharedCoordinator, authorizer: allow, modelIdentifier: "test-model")
    await sharedTools.resetForRun(taskDescription: "Respect shared coordinator state")
    _ = try await DeviceCheckInvoke(sharedTools, "device_observe")
    _ = await sharedCoordinator.observe()
    let invalidated = try await DeviceCheckInvoke(sharedTools, "device_act", DeviceCheckAction(1))
    try DeviceCheckRequire(try DeviceCheckStatus(invalidated) == "staleObservation", "Shared coordinator's newest revision was bypassed")
    try DeviceCheckRequire(await sharedDriver.executions.isEmpty, "Externally invalidated observation reached driver.perform")

    let approvalPolicy = RequireDeviceApprovalAuthorizer()
    let regressedDriver = DeviceCheckDriver(observations: [DeviceCheckObservation(5), DeviceCheckObservation(4)])
    let regressedTools = DeviceAgentTools(
        coordinator: ExecutionCoordinator(driver: regressedDriver, authorizer: approvalPolicy),
        authorizer: approvalPolicy,
        interaction: DeviceCheckInteraction(approvals: [true]),
        modelIdentifier: "test-model"
    )
    await regressedTools.resetForRun(taskDescription: "Do not use a snapshot older than approval")
    _ = try await DeviceCheckInvoke(regressedTools, "device_observe")
    let regressed = try await DeviceCheckInvoke(regressedTools, "device_act", DeviceCheckAction(5))
    try DeviceCheckRequire(regressed.terminate == true && regressed.isError == true, "Regressed approval observation did not stop the run")
    try DeviceCheckRequire(await regressedDriver.executions.isEmpty, "An observation older than approval was used")
}

private func DeviceCheckUnknownDeliveryIsTerminal() async throws {
    let allow = DeviceCheckAllowPolicy()
    let driver = DeviceCheckDriver(
        observations: [DeviceCheckObservation(1), DeviceCheckObservation(2)],
        receipts: [ActionReceipt(delivery: .unknown, detail: "RAW-DEVICE-DETAIL")]
    )
    let tools = DeviceAgentTools(coordinator: ExecutionCoordinator(driver: driver, authorizer: allow), authorizer: allow, modelIdentifier: "test-model")
    await tools.resetForRun(taskDescription: "Do not replay uncertain input")
    _ = try await DeviceCheckInvoke(tools, "device_observe")
    let result = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(1))
    try DeviceCheckRequire(try DeviceCheckDelivery(result) == "unknown" && result.terminate == true, "Unknown delivery was not immediately terminal")
    _ = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(1))
    _ = try await DeviceCheckInvoke(tools, "device_observe")
    try DeviceCheckRequire(await driver.executions.count == 1, "Unknown input was replayed in the same run")
    try DeviceCheckRequire(await driver.observationCount == 1, "Run continued observing after unknown delivery")
    let record = await tools.finish(status: .completed)
    if case .completed = record.status { throw DeviceCheckFailure("Unknown delivery became completed") }
    try DeviceCheckRequire(record.steps.count == 1 && !DeviceCheckText(result).contains("RAW-DEVICE-DETAIL"), "Unknown receipt leaked raw adapter details")
}

private func DeviceCheckObservationFailureCarriesStageCode() async throws {
    // The driver's fixed stage code must survive the tools' failure mapping so
    // "读不了屏" is diagnosable instead of a single generic sentence.
    let allow = DeviceCheckAllowPolicy()
    let driver = DeviceCheckDriver(observations: [])
    let tools = DeviceAgentTools(coordinator: ExecutionCoordinator(driver: driver, authorizer: allow), authorizer: allow, modelIdentifier: "test-model")
    await tools.resetForRun(taskDescription: "Carry the stage code")
    let result = try await DeviceCheckInvoke(tools, "device_observe")
    try DeviceCheckRequire(try DeviceCheckStatus(result) == "observationUnavailable" && result.terminate == true, "An observation failure did not stop the run")
    try DeviceCheckRequire(DeviceCheckText(result).contains("RAW-OBSERVATION-ERROR"), "The observation failure lost the driver's stage code")
    try DeviceCheckRequire(DeviceCheckText(result).contains("无法获取可信的当前观察"), "The observation failure lost the fixed summary copy")
}

private func DeviceCheckRepeatedNotSentSelfChecksThenStops() async throws {
    // The second consecutive notSent pays one automatic self-check: a fresh
    // observation goes back to the model (non-terminal) with guidance to
    // change approach; only a third consecutive failure stops the run.
    let allow = DeviceCheckAllowPolicy()
    let driver = DeviceCheckDriver(
        observations: [DeviceCheckObservation(1), DeviceCheckObservation(2), DeviceCheckObservation(3), DeviceCheckObservation(4)],
        receipts: [ActionReceipt(delivery: .notSent), ActionReceipt(delivery: .notSent), ActionReceipt(delivery: .notSent)]
    )
    let tools = DeviceAgentTools(coordinator: ExecutionCoordinator(driver: driver, authorizer: allow), authorizer: allow, modelIdentifier: "test-model")
    await tools.resetForRun(taskDescription: "Bound not-sent retries")
    _ = try await DeviceCheckInvoke(tools, "device_observe")
    let first = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(1))
    try DeviceCheckRequire(first.terminate != true && (try DeviceCheckRevision(first)) == "2", "First notSent did not require/provide a fresh observation")
    let second = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(2))
    try DeviceCheckRequire(try DeviceCheckStatus(second) == "actionNotSentRetry" && second.terminate != true, "Second notSent did not return a non-terminal self-check")
    try DeviceCheckRequire((try DeviceCheckRevision(second)) == "3", "The notSent self-check did not carry a fresh observation")
    try DeviceCheckRequire(DeviceCheckText(second).contains("不要重复同一动作"), "The self-check result lost its change-approach guidance")
    let third = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(3))
    try DeviceCheckRequire(try DeviceCheckStatus(third) == "repeatedNotSent" && third.terminate == true, "Third consecutive notSent did not stop")
    _ = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(3))
    try DeviceCheckRequire(await driver.executions.count == 3, "The notSent gate did not stop further dispatches")
    try DeviceCheckRequire(await driver.observationCount == 3, "The notSent gate stop continued the run")
}

private func DeviceCheckAppLaunchRefusedGradesImmediately() async throws {
    // A refused launch (adapter detail, e.g. an uninstalled bundleID) is the
    // system's definitive answer: grade immediately with an actionable,
    // sanitized reason instead of burning the generic notSent retry window,
    // and never leak the raw adapter detail into model or user text.
    let allow = DeviceCheckAllowPolicy()
    let driver = DeviceCheckDriver(
        observations: [DeviceCheckObservation(1), DeviceCheckObservation(2)],
        receipts: [ActionReceipt(delivery: .notSent, detail: "launch refused/com.example.missing-4")]
    )
    let tools = DeviceAgentTools(coordinator: ExecutionCoordinator(driver: driver, authorizer: allow), authorizer: allow, modelIdentifier: "test-model")
    await tools.resetForRun(taskDescription: "Uninstalled target app")
    _ = try await DeviceCheckInvoke(tools, "device_observe")
    let refused = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(1, action: ["kind": "openApp", "bundleID": "com.example.missing"]))
    try DeviceCheckRequire(try DeviceCheckStatus(refused) == "appLaunchRefused" && refused.terminate == true, "Refused launch did not grade immediately")
    let text = DeviceCheckText(refused)
    try DeviceCheckRequire(text.contains("目标 App 的启动请求被系统拒绝"), "Launch refusal lost its actionable reason")
    try DeviceCheckRequire(!text.contains("com.example.missing") && !text.contains("refused/"), "Launch refusal leaked raw adapter detail")
    try DeviceCheckRequire(await driver.executions.count == 1, "Refused launch was retried")
    let record = await tools.finish(status: .completed)
    if case .unconfirmed(let reason) = record.status {
        try DeviceCheckRequire(reason.contains("目标 App 的启动请求被系统拒绝"), "Terminal status lost the graded launch reason")
    } else {
        throw DeviceCheckFailure("Refused launch did not finish unconfirmed")
    }
}

private func DeviceCheckFreshIndependentVerification() async throws {
    let allow = DeviceCheckAllowPolicy()
    let driver = DeviceCheckDriver(observations: [
        DeviceCheckObservation(1, visibility: .visible),
        DeviceCheckObservation(2, visibility: .notVisible),
        DeviceCheckObservation(3, visibility: .unknown),
        DeviceCheckObservation(4, visibility: .visible)
    ])
    let tools = DeviceAgentTools(coordinator: ExecutionCoordinator(driver: driver, authorizer: allow), authorizer: allow, modelIdentifier: "test-model")
    await tools.resetForRun(taskDescription: "Verify visibility")
    _ = try await DeviceCheckInvoke(tools, "device_observe")
    let expectation = DeviceCheckExpectation(["type": "elementIsVisible", "appID": "shop", "elementID": "target"])
    let notAchieved = try await DeviceCheckInvoke(tools, "device_verify", ["expectation": AnyCodable(expectation)])
    try DeviceCheckRequire(try DeviceCheckGoal(notAchieved) == "notAchieved", "Verifier reused a historical visible observation")
    try DeviceCheckRequire(try DeviceCheckRevision(notAchieved) == "2", "Verification did not take a fresh observation")
    let unknown = try await DeviceCheckInvoke(tools, "device_verify", ["expectation": AnyCodable(expectation)])
    try DeviceCheckRequire(try DeviceCheckGoal(unknown) == "unconfirmed", "Unknown visibility was inferred as success")
    let achieved = try await DeviceCheckInvoke(tools, "device_verify", ["expectation": AnyCodable(expectation)])
    try DeviceCheckRequire(try DeviceCheckGoal(achieved) == "achieved" && achieved.terminate == true, "Fresh evidence did not independently finish the goal")
    try DeviceCheckRequire(await tools.verifiedResult == .achieved, "Verified final goal was not exposed to runtime")
    try DeviceCheckRequire(await driver.executions.isEmpty, "Verification sent input")
    let record = await tools.finish(status: .completed)
    try DeviceCheckRequire(record.status == .completed, "Independently verified goal did not finish completed")

    // A process fallback is the observed identity, not an alias for the bundleID.
    // A wrong bundleID must remain recoverable and explain how to correct it,
    // even when the requested element is present and visibly matches.
    for kind in ["foregroundAppIs", "elementIsVisible", "elementValueEquals"] {
        let pidDriver = DeviceCheckDriver(observations: (1...3).map {
            DeviceCheckObservation(UInt64($0), app: "pid-2391", label: "CONTROLLED-LABEL", value: "CONTROLLED-VALUE")
        })
        let pidTools = DeviceAgentTools(coordinator: ExecutionCoordinator(driver: pidDriver, authorizer: allow), authorizer: allow, modelIdentifier: "test-model")
        await pidTools.resetForRun(taskDescription: "Verify a process fallback")
        let observed = try await DeviceCheckInvoke(pidTools, "device_observe")
        let observation = try DeviceCheckBody(observed)["observation"] as? [String: Any]
        guard let observedAppID = observation?["foregroundAppID"] as? String else {
            throw DeviceCheckFailure("Observation did not export its foreground identity")
        }
        var condition: [String: Any] = ["type": kind, "appID": "com.apple.Preferences"]
        if kind != "foregroundAppIs" { condition["elementID"] = "target" }
        if kind == "elementValueEquals" { condition["expectedValue"] = "CONTROLLED-VALUE" }
        let mismatch = try await DeviceCheckInvoke(pidTools, "device_verify", ["expectation": AnyCodable(DeviceCheckExpectation(condition))])
        try DeviceCheckRequire(try DeviceCheckGoal(mismatch) == "notAchieved" && mismatch.terminate == false, "BundleID was aliased to a process fallback or prevented correction")
        try DeviceCheckRequire(await pidTools.terminalStatus == nil, "App mismatch terminated the run before correction")
        let goal = try DeviceCheckBody(mismatch)["goalResult"] as? [String: Any]
        let reason = goal?["reason"] as? String ?? ""
        try DeviceCheckRequire(reason.contains("foregroundAppID") && reason.contains("pid-") && reason.contains("不要用 bundleID 替代") && reason.contains("openApp"), "App mismatch did not explain how to correct verification identity")
        try DeviceCheckRequire(!reason.contains("CONTROLLED-LABEL") && !reason.contains("CONTROLLED-VALUE") && !reason.contains("MODEL-EXPECTATION-DESCRIPTION") && !reason.contains("com.apple.Preferences"), "App mismatch feedback leaked raw target content")
        condition["appID"] = observedAppID
        let corrected = try await DeviceCheckInvoke(pidTools, "device_verify", ["expectation": AnyCodable(DeviceCheckExpectation(condition))])
        try DeviceCheckRequire(try DeviceCheckGoal(corrected) == "achieved" && corrected.terminate == true, "Exact observed process identity failed verification")
        try DeviceCheckRequire(try DeviceCheckRevision(corrected) == "3", "Corrected verification did not capture fresh evidence")
        try DeviceCheckRequire(await pidDriver.executions.isEmpty, "Identity correction sent device input")
    }
}

private func DeviceCheckUploadFiltering() async throws {
    let allow = DeviceCheckAllowPolicy()
    let sensitive = DeviceCheckSensitiveObservation(1)
    let deniedDriver = DeviceCheckDriver(observations: [sensitive])
    let deniedInteraction = DeviceCheckInteraction(sensitive: [false])
    let denied = DeviceAgentTools(
        coordinator: ExecutionCoordinator(driver: deniedDriver, authorizer: allow), authorizer: allow,
        interaction: deniedInteraction, includeScreenshot: true, modelIdentifier: "test-model"
    )
    await denied.resetForRun(taskDescription: "Observe permitted content")
    let rejection = try await DeviceCheckInvoke(denied, "device_observe")
    try DeviceCheckRequire(try DeviceCheckStatus(rejection) == "sensitiveUploadDenied", "Sensitive upload refusal was bypassed")
    try DeviceCheckRequire(try DeviceCheckBody(rejection)["observation"] == nil, "Upload refusal returned an observation tree")
    try DeviceCheckRequire(DeviceCheckImages(rejection).isEmpty, "Upload refusal returned an image")
    try DeviceCheckRequire(await deniedInteraction.sensitivePrompts.count == 1, "Sensitive upload was not confirmed through host interaction")

    let approvedDriver = DeviceCheckDriver(observations: [sensitive, DeviceCheckSensitiveObservation(2)])
    let approved = DeviceAgentTools(
        coordinator: ExecutionCoordinator(driver: approvedDriver, authorizer: allow), authorizer: allow,
        interaction: DeviceCheckInteraction(sensitive: [true, true]), includeScreenshot: true, modelIdentifier: "test-model"
    )
    await approved.resetForRun(taskDescription: "Observe permitted content")
    let filtered = try await DeviceCheckInvoke(approved, "device_observe")
    let observation = try DeviceCheckBody(filtered)["observation"] as? [String: Any]
    let elements = observation?["elements"] as? [[String: Any]]
    try DeviceCheckRequire(elements?.compactMap { $0["identifier"] as? String } == ["target"], "Sensitive element was not excluded from actual tool content")
    try DeviceCheckRequire(DeviceCheckImages(filtered).isEmpty, "Confirmed sensitive content enabled a screenshot")
    try DeviceCheckRequire(!DeviceCheckText(filtered).contains("PRIVATE-OBSERVED-VALUE"), "Sensitive value reached model-visible content")
    let secretGuess = DeviceCheckExpectation([
        "type": "elementValueEquals", "appID": "shop", "elementID": "password", "expectedValue": "PRIVATE-OBSERVED-VALUE"
    ])
    let guess = try await DeviceCheckInvoke(approved, "device_verify", ["expectation": AnyCodable(secretGuess)])
    try DeviceCheckRequire(try DeviceCheckGoal(guess) == "unconfirmed", "Verifier became an oracle for filtered secret values")

    let largeRevision: UInt64 = 9_007_199_254_740_993
    for includeScreenshot in [false, true] {
        let bytes = Data("CONTROLLED-PNG-BYTES".utf8)
        let imageDriver = DeviceCheckDriver(observations: [DeviceCheckObservation(largeRevision, screenshot: bytes)])
        let imageTools = DeviceAgentTools(
            coordinator: ExecutionCoordinator(driver: imageDriver, authorizer: allow), authorizer: allow,
            includeScreenshot: includeScreenshot, modelIdentifier: "test-model"
        )
        await imageTools.resetForRun(taskDescription: "Observe screenshot preference")
        let imageResult = try await DeviceCheckInvoke(imageTools, "device_observe")
        let images = DeviceCheckImages(imageResult)
        try DeviceCheckRequire(images.count == (includeScreenshot ? 1 : 0), "Screenshot opt-in was ignored")
        if includeScreenshot {
            try DeviceCheckRequire(images[0].mimeType == "image/png" && images[0].data == bytes.base64EncodedString(), "Allowed screenshot did not use image content")
        }
        try DeviceCheckRequire(try DeviceCheckRevision(imageResult) == String(largeRevision), "Observation revision lost UInt64 precision")
    }

    let invalidDriver = DeviceCheckDriver(observations: [DeviceCheckObservation(1)])
    let invalidTools = DeviceAgentTools(
        coordinator: ExecutionCoordinator(driver: invalidDriver, authorizer: allow), authorizer: allow,
        includeScreenshot: true, modelIdentifier: "sk-not-a-model"
    )
    await invalidTools.resetForRun(taskDescription: "Reject invalid model identifier")
    let invalid = try await DeviceCheckInvoke(invalidTools, "device_observe")
    try DeviceCheckRequire(try DeviceCheckStatus(invalid) == "invalidModelIdentifier", "ModelRequestBuilder identifier gate was bypassed")
    try DeviceCheckRequire(try DeviceCheckBody(invalid)["observation"] == nil, "Invalid model identifier returned screen content")
}

private func DeviceCheckPostActionUploadDenial() async throws {
    let allow = DeviceCheckAllowPolicy()
    let driver = DeviceCheckDriver(observations: [
        DeviceCheckObservation(1, screenshot: Data("PRIOR-SCREENSHOT".utf8)), DeviceCheckSensitiveObservation(2)
    ])
    let tools = DeviceAgentTools(
        coordinator: ExecutionCoordinator(driver: driver, authorizer: allow), authorizer: allow,
        interaction: DeviceCheckInteraction(sensitive: [false]), includeScreenshot: true, modelIdentifier: "test-model"
    )
    await tools.resetForRun(taskDescription: "Stop when a new sensitive screen is refused")
    _ = try await DeviceCheckInvoke(tools, "device_observe")
    let result = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(1))
    try DeviceCheckRequire(try DeviceCheckDelivery(result) == "sent", "Upload refusal hid already-confirmed delivery")
    try DeviceCheckRequire(try DeviceCheckStatus(result) == "sensitiveUploadDenied" && result.terminate == true, "Post-action upload refusal did not end run")
    try DeviceCheckRequire(try DeviceCheckBody(result)["observation"] == nil, "Upload refusal returned a stale or sensitive tree")
    try DeviceCheckRequire(DeviceCheckImages(result).isEmpty, "Upload refusal returned a stale screenshot")
    try DeviceCheckRequire(await tools.steps.count == 1, "Upload refusal lost the actual action receipt")
}

private func DeviceCheckCancellationReachesDriver() async throws {
    for phase in [DeviceCheckGatePoint.observe, .context, .perform] {
        let gate = DeviceCheckGate()
        let allow = DeviceCheckAllowPolicy()
        let driver = DeviceCheckDriver(observations: [DeviceCheckObservation(1), DeviceCheckObservation(2)], gatePoint: phase, gate: gate)
        let tools = DeviceAgentTools(coordinator: ExecutionCoordinator(driver: driver, authorizer: allow), authorizer: allow, modelIdentifier: "test-model")
        await tools.resetForRun(taskDescription: "Cancel controlled device work")
        if phase != .observe { _ = try await DeviceCheckInvoke(tools, "device_observe") }
        let token = CancellationToken()
        let request = Task {
            try await DeviceCheckInvoke(tools, phase == .observe ? "device_observe" : "device_act", phase == .observe ? [:] : DeviceCheckAction(1), signal: token)
        }
        await gate.waitForStart()
        if phase == .perform {
            let overlap = try await DeviceCheckInvoke(tools, "device_observe")
            try DeviceCheckRequire(try DeviceCheckStatus(overlap) == "deviceBusy", "Overlapping tool did not fail without input")
            try DeviceCheckRequire(await driver.observationCount == 1, "Overlapping tool entered coordinator.observe")
        }
        token.cancel()
        let result = try await request.value
        try DeviceCheckRequire(result.terminate == true, "Cancellation did not terminate the active tool")
        try DeviceCheckRequire(await gate.cancelled, "Pi cancellation did not reach the Swift driver task")
        switch phase {
        case .perform:
            try DeviceCheckRequire(try DeviceCheckDelivery(result) == "unknown", "Stop during delivery did not preserve uncertainty")
        case .context:
            try DeviceCheckRequire(try DeviceCheckDelivery(result) == "notSent", "Stop before delivery did not report notSent")
            try DeviceCheckRequire(await driver.executions.isEmpty, "Cancelled preflight submitted input")
        case .observe:
            try DeviceCheckRequire(await driver.executions.isEmpty, "Cancelled observation submitted input")
            try DeviceCheckRequire(try DeviceCheckBody(result)["observation"] == nil, "Cancelled observation exported stale data")
        }
        let count = await driver.executions.count
        _ = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(1))
        try DeviceCheckRequire(await driver.executions.count == count, "Cancelled run permitted another input")
        let record = await tools.finish(status: .completed)
        if case .completed = record.status { throw DeviceCheckFailure("Cancelled work became completed") }
    }
}

private func DeviceCheckStoppedApprovalAndLateReply() async throws {
    let policy = RequireDeviceApprovalAuthorizer()
    let gate = DeviceCheckGate(cooperative: false)
    let driver = DeviceCheckDriver(observations: [DeviceCheckObservation(1), DeviceCheckObservation(2)])
    let interaction = DeviceCheckInteraction(approvals: [true], approvalGate: gate)
    let tools = DeviceAgentTools(
        coordinator: ExecutionCoordinator(driver: driver, authorizer: policy), authorizer: policy,
        interaction: interaction, modelIdentifier: "test-model"
    )
    await tools.resetForRun(taskDescription: "Stop an approval wait")
    _ = try await DeviceCheckInvoke(tools, "device_observe")
    let token = CancellationToken()
    let request = Task { try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(1), signal: token) }
    await gate.waitForStart()
    await tools.stop()
    let stopped = try await request.value
    try DeviceCheckRequire(stopped.terminate == true && (try DeviceCheckDelivery(stopped)) == "notSent", "Stop did not release an uncooperative approval wait")
    try DeviceCheckRequire(await driver.executions.isEmpty, "Stopped approval submitted input")
    await tools.resetForRun(taskDescription: "Start a new run")
    token.cancel()
    await gate.release()
    let next = try await DeviceCheckInvoke(tools, "device_observe")
    try DeviceCheckRequire(try DeviceCheckStatus(next) == "observed", "Old cancellation or approval contaminated the next run")
    try DeviceCheckRequire(await tools.terminalStatus == nil, "Old approval ended the next run")
    try DeviceCheckRequire(await driver.executions.isEmpty, "Late approval replayed old input")
}

private func DeviceCheckCancelledSensitiveConfirmation() async throws {
    let allow = DeviceCheckAllowPolicy()
    let gate = DeviceCheckGate(cooperative: false)
    let driver = DeviceCheckDriver(observations: [DeviceCheckSensitiveObservation(1)])
    let tools = DeviceAgentTools(
        coordinator: ExecutionCoordinator(driver: driver, authorizer: allow), authorizer: allow,
        interaction: DeviceCheckInteraction(sensitive: [true], sensitiveGate: gate),
        includeScreenshot: true, modelIdentifier: "test-model"
    )
    await tools.resetForRun(taskDescription: "Cancel a sensitive upload confirmation")
    let token = CancellationToken()
    let request = Task { try await DeviceCheckInvoke(tools, "device_observe", signal: token) }
    await gate.waitForStart()
    token.cancel()
    let result = try await request.value
    await gate.release()
    try DeviceCheckRequire(result.terminate == true, "Sensitive confirmation cancellation did not terminate")
    try DeviceCheckRequire(try DeviceCheckBody(result)["observation"] == nil && DeviceCheckImages(result).isEmpty, "Cancelled confirmation exported screen content")
}

private func DeviceCheckHistoryAndActionBudget() async throws {
    let allow = DeviceCheckAllowPolicy()
    let history = TaskHistoryStore()
    let identifier = "MODEL-TARGET-DO-NOT-PERSIST"
    let input = "PRIVATE-TYPED-CONTENT"
    let driver = DeviceCheckDriver(observations: [
        DeviceCheckObservation(1, identifier: identifier, focus: .focused),
        DeviceCheckObservation(2, identifier: identifier, value: input, focus: .focused)
    ], receipts: [ActionReceipt(delivery: .sent, detail: "RAW-ADAPTER-DETAIL")])
    let tools = DeviceAgentTools(
        coordinator: ExecutionCoordinator(driver: driver, authorizer: allow), authorizer: allow,
        modelIdentifier: "test-model", history: history, maxActions: 1
    )
    await tools.resetForRun(taskDescription: "Write a test message")
    _ = try await DeviceCheckInvoke(tools, "device_observe")
    let expectation = DeviceCheckExpectation([
        "type": "elementValueEquals", "appID": "shop", "elementID": identifier, "expectedValue": input
    ])
    let result = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(
        1, action: ["kind": "enterText", "elementID": identifier, "text": input], expectation: expectation
    ))
    try DeviceCheckRequire(try DeviceCheckGoal(result) == "achieved", "Actual step postcondition was not independently checked")
    try DeviceCheckRequire(await tools.verifiedResult == nil, "Step postcondition was mistaken for the final task goal")
    let exhausted = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(2, action: ["kind": "tap", "elementID": identifier]))
    try DeviceCheckRequire(try DeviceCheckStatus(exhausted) == "actionBudgetExhausted", "Action attempt bound was not enforced")
    let executionCount = await driver.executions.count
    let actionCount = await tools.actionCount
    try DeviceCheckRequire(executionCount == 1 && actionCount == 1, "Action budget counted observations or allowed extra input")
    let first = await tools.finish(status: .unconfirmed(reason: "RAW-FINISH-REASON"))
    let second = await tools.finish(status: .completed)
    let saved = await history.allRecords()
    try DeviceCheckRequire(saved.count == 1 && first.id == second.id && saved[0].id == first.id, "finish persisted more than once")
    try DeviceCheckRequire(await tools.finalRecord()?.id == first.id, "finalRecord did not expose the finished record")
    let persisted = String(decoding: try JSONEncoder().encode(saved), as: UTF8.self)
    for forbidden in [identifier, input, "RAW-ADAPTER-DETAIL", "RAW-FINISH-REASON", "MODEL-EXPECTATION-DESCRIPTION"] {
        try DeviceCheckRequire(!persisted.contains(forbidden), "Raw tool content entered task history")
    }
    try DeviceCheckRequire(first.steps.count == 1 && first.steps[0].actionSummary.contains(String(input.count)), "History omitted its safe action category/text length")

    let cleanDriver = DeviceCheckDriver(observations: [DeviceCheckObservation(1), DeviceCheckObservation(2)])
    let cleanTools = DeviceAgentTools(coordinator: ExecutionCoordinator(driver: cleanDriver, authorizer: allow), authorizer: allow, modelIdentifier: "test-model")
    await cleanTools.resetForRun(taskDescription: "Do not infer final success from delivery")
    _ = try await DeviceCheckInvoke(cleanTools, "device_observe")
    _ = try await DeviceCheckInvoke(cleanTools, "device_act", DeviceCheckAction(1))
    let unverified = await cleanTools.finish(status: .completed)
    if case .completed = unverified.status { throw DeviceCheckFailure("Delivery alone was persisted as task completion") }

    let failingDriver = DeviceCheckDriver(
        observations: [DeviceCheckObservation(1), DeviceCheckObservation(2)], failPerform: true
    )
    let failingTools = DeviceAgentTools(
        coordinator: ExecutionCoordinator(driver: failingDriver, authorizer: allow), authorizer: allow, modelIdentifier: "test-model"
    )
    await failingTools.resetForRun(taskDescription: "Keep raw failures out of history")
    _ = try await DeviceCheckInvoke(failingTools, "device_observe")
    let failure = try await DeviceCheckInvoke(failingTools, "device_act", DeviceCheckAction(1))
    try DeviceCheckRequire(try DeviceCheckDelivery(failure) == "notSent", "Known pre-submission adapter error changed delivery")
    try DeviceCheckRequire(!DeviceCheckText(failure).contains("RAW-THROWN-ADAPTER-ERROR"), "Thrown adapter error reached model-visible content")
    let failureRecord = await failingTools.finish(status: .unconfirmed(reason: "RAW-CALLER-FINISH-REASON"))
    let failureJSON = String(decoding: try JSONEncoder().encode(failureRecord), as: UTF8.self)
    try DeviceCheckRequire(!failureJSON.contains("RAW-"), "Raw adapter/caller failure reason entered the final record")
}

// MARK: - Batch (multi-step) act

private func DeviceCheckBatch(
    _ revision: UInt64,
    _ steps: [[String: Any]]
) -> [String: AnyCodable] {
    [
        "observationRevision": AnyCodable(String(revision)),
        "steps": AnyCodable(steps)
    ]
}

private func DeviceCheckBatchTap(expectation: [String: Any]? = nil) -> [String: Any] {
    var step: [String: Any] = ["action": ["kind": "tap", "elementID": "target"]]
    if let expectation { step["expectation"] = expectation }
    return step
}

private func DeviceCheckBatchExecuted(_ result: AgentToolResult) throws -> Int {
    guard let executed = try DeviceCheckBody(result)["executed"] as? Int else {
        throw DeviceCheckFailure("Batch result lost its executed count")
    }
    return executed
}

private func DeviceCheckBatchFailedStep(_ result: AgentToolResult) throws -> Int {
    guard let failed = try DeviceCheckBody(result)["failedStep"] as? Int else {
        throw DeviceCheckFailure("Batch result lost its failedStep")
    }
    return failed
}

private func DeviceCheckBatchOrderedExecution() async throws {
    // A multi-step batch executes in order, each step chaining on the previous
    // step's fresh post-action observation, every step counting against the
    // action budget, and one result carrying the latest revision.
    let allow = DeviceCheckAllowPolicy()
    let driver = DeviceCheckDriver(observations: (1...5).map { DeviceCheckObservation(UInt64($0)) })
    let tools = DeviceAgentTools(coordinator: ExecutionCoordinator(driver: driver, authorizer: allow), authorizer: allow, modelIdentifier: "test-model")
    await tools.resetForRun(taskDescription: "Batch ordered execution")
    _ = try await DeviceCheckInvoke(tools, "device_observe")
    let batch = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckBatch(1, [
        DeviceCheckBatchTap(), DeviceCheckBatchTap(), DeviceCheckBatchTap()
    ]))
    try DeviceCheckRequire(try DeviceCheckStatus(batch) == "actionBatchResult" && batch.terminate != true, "Batch did not complete as one result")
    try DeviceCheckRequire(try DeviceCheckBatchExecuted(batch) == 3, "Batch lost its executed count")
    let revisions = await driver.executions.map { $0.observation.revision }
    try DeviceCheckRequire(revisions == [1, 2, 3], "Batch steps did not chain on fresh observations in order: \(revisions)")
    try DeviceCheckRequire(try DeviceCheckRevision(batch) == "4", "Batch result did not carry the latest revision")
    try DeviceCheckRequire(await tools.actionCount == 3, "Batch steps did not count toward the action budget individually")
}

private func DeviceCheckBatchExpectationStopsPartially() async throws {
    // A failed light assertion inside a batch stops the batch (never replays
    // the remaining steps), is recoverable for the model, and is distinct
    // from notSent: the action WAS delivered, only the expectation failed.
    let allow = DeviceCheckAllowPolicy()
    let driver = DeviceCheckDriver(
        observations: [DeviceCheckObservation(1), DeviceCheckObservation(2)],
        receipts: [ActionReceipt(delivery: .sent), ActionReceipt(delivery: .sent)]
    )
    let tools = DeviceAgentTools(coordinator: ExecutionCoordinator(driver: driver, authorizer: allow), authorizer: allow, modelIdentifier: "test-model")
    await tools.resetForRun(taskDescription: "Batch expectation failure")
    _ = try await DeviceCheckInvoke(tools, "device_observe")
    let batch = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckBatch(1, [
        DeviceCheckBatchTap(expectation: DeviceCheckExpectation(["type": "foregroundAppIs", "appID": "definitely-other-app"])),
        DeviceCheckBatchTap(),
        DeviceCheckBatchTap()
    ]))
    try DeviceCheckRequire(try DeviceCheckStatus(batch) == "expectationFailed", "Failing expectation did not stop the batch as expectationFailed")
    try DeviceCheckRequire(batch.terminate != true, "Failing expectation terminated the run")
    let expectationExecuted = try DeviceCheckBatchExecuted(batch)
    let expectationFailedStep = try DeviceCheckBatchFailedStep(batch)
    try DeviceCheckRequire(expectationExecuted == 0 && expectationFailedStep == 1, "Expectation partial report is wrong")
    try DeviceCheckRequire(try DeviceCheckDelivery(batch) == "sent", "Expectation failure lost the delivered step's delivery")
    try DeviceCheckRequire(try DeviceCheckGoal(batch) == "notAchieved", "Expectation failure lost the goal verdict")
    try DeviceCheckRequire(try DeviceCheckRevision(batch) == "2", "Expectation failure did not carry a fresh observation")
    try DeviceCheckRequire(await driver.executions.count == 1, "Remaining batch steps ran after a failed assertion")
}

private func DeviceCheckBatchNotSentContinuesRunGate() async throws {
    // A notSent inside a batch abandons the batch with a partial report and a
    // fresh observation; the run-level notSent ladder (self-check → stop)
    // keeps counting across batch and single calls.
    let allow = DeviceCheckAllowPolicy()
    let driver = DeviceCheckDriver(
        observations: [DeviceCheckObservation(1), DeviceCheckObservation(2), DeviceCheckObservation(3), DeviceCheckObservation(4)],
        receipts: [ActionReceipt(delivery: .notSent), ActionReceipt(delivery: .notSent), ActionReceipt(delivery: .notSent)]
    )
    let tools = DeviceAgentTools(coordinator: ExecutionCoordinator(driver: driver, authorizer: allow), authorizer: allow, modelIdentifier: "test-model")
    await tools.resetForRun(taskDescription: "Batch notSent ladder")
    _ = try await DeviceCheckInvoke(tools, "device_observe")
    let first = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckBatch(1, [
        DeviceCheckBatchTap(), DeviceCheckBatchTap(), DeviceCheckBatchTap()
    ]))
    try DeviceCheckRequire(try DeviceCheckStatus(first) == "actionBatchPartial", "First batch notSent did not report a partial batch")
    try DeviceCheckRequire(first.terminate != true, "First batch notSent terminated the run")
    let notSentExecuted = try DeviceCheckBatchExecuted(first)
    let notSentFailedStep = try DeviceCheckBatchFailedStep(first)
    try DeviceCheckRequire(notSentExecuted == 0 && notSentFailedStep == 1, "Batch notSent partial report is wrong")
    try DeviceCheckRequire(try DeviceCheckDelivery(first) == "notSent", "Batch notSent lost its delivery")
    try DeviceCheckRequire(try DeviceCheckRevision(first) == "2", "Batch notSent did not provide a fresh observation")
    let second = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(2))
    try DeviceCheckRequire(try DeviceCheckStatus(second) == "actionNotSentRetry" && second.terminate != true, "The notSent ladder did not continue across the batch boundary")
    let third = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(3))
    try DeviceCheckRequire(try DeviceCheckStatus(third) == "repeatedNotSent" && third.terminate == true, "Third consecutive notSent did not stop")
    try DeviceCheckRequire(await driver.executions.count == 3, "The notSent gate did not stop further dispatches")
}

private func DeviceCheckBatchApprovalPerStep() async throws {
    // Approval is requested and re-checked for every step inside one batch:
    // one approval never covers the whole batch.
    let policy = RequireDeviceApprovalAuthorizer()
    let driver = DeviceCheckDriver(observations: (1...5).map { DeviceCheckObservation(UInt64($0)) })
    let interaction = DeviceCheckInteraction(approvals: [true, false])
    let tools = DeviceAgentTools(
        coordinator: ExecutionCoordinator(driver: driver, authorizer: policy), authorizer: policy,
        interaction: interaction, modelIdentifier: "test-model"
    )
    await tools.resetForRun(taskDescription: "Per-step approval inside one batch")
    _ = try await DeviceCheckInvoke(tools, "device_observe")
    let batch = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckBatch(1, [
        DeviceCheckBatchTap(), DeviceCheckBatchTap()
    ]))
    try DeviceCheckRequire(try DeviceCheckStatus(batch) == "approvalDenied" && batch.terminate == true, "Denied step inside a batch did not stop the run")
    let approvalExecuted = try DeviceCheckBatchExecuted(batch)
    let approvalFailedStep = try DeviceCheckBatchFailedStep(batch)
    try DeviceCheckRequire(approvalExecuted == 1 && approvalFailedStep == 2, "Batch approval partial report is wrong")
    try DeviceCheckRequire(await interaction.approvalPrompts.count == 2, "Approval was not requested per step")
    try DeviceCheckRequire(await driver.executions.count == 1, "Denied step was still dispatched")
}

private func DeviceCheckBatchStopInterruptsMidBatch() async throws {
    // Cancellation during a batch's in-flight step terminates the tool and
    // never submits the remaining steps.
    let gate = DeviceCheckGate()
    let allow = DeviceCheckAllowPolicy()
    let driver = DeviceCheckDriver(
        observations: [DeviceCheckObservation(1), DeviceCheckObservation(2)],
        gatePoint: .perform, gate: gate
    )
    let tools = DeviceAgentTools(coordinator: ExecutionCoordinator(driver: driver, authorizer: allow), authorizer: allow, modelIdentifier: "test-model")
    await tools.resetForRun(taskDescription: "Stop in the middle of a batch")
    _ = try await DeviceCheckInvoke(tools, "device_observe")
    let token = CancellationToken()
    let request = Task {
        try await DeviceCheckInvoke(tools, "device_act", DeviceCheckBatch(1, [DeviceCheckBatchTap(), DeviceCheckBatchTap()]), signal: token)
    }
    await gate.waitForStart()
    token.cancel()
    let result = try await request.value
    try DeviceCheckRequire(result.terminate == true, "Mid-batch stop did not terminate")
    try DeviceCheckRequire(try DeviceCheckDelivery(result) == "unknown", "Stop during a batch delivery did not preserve uncertainty")
    try DeviceCheckRequire(await driver.executions.count == 1, "Remaining batch steps were submitted after a stop")
}

private func DeviceCheckBatchValidation() async throws {
    // Malformed batches are rejected before anything executes: cap at eight
    // steps, no mixing with the single-action form, every step needs a valid
    // action, and the revision contract applies to batches too.
    let allow = DeviceCheckAllowPolicy()
    let driver = DeviceCheckDriver(observations: [DeviceCheckObservation(1)])
    let tools = DeviceAgentTools(coordinator: ExecutionCoordinator(driver: driver, authorizer: allow), authorizer: allow, modelIdentifier: "test-model")
    await tools.resetForRun(taskDescription: "Batch argument validation")
    _ = try await DeviceCheckInvoke(tools, "device_observe")

    let tooMany = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckBatch(1, (0..<9).map { _ in DeviceCheckBatchTap() }))
    try DeviceCheckRequire(try DeviceCheckStatus(tooMany) == "invalidArguments" && tooMany.terminate != true, "Over-cap batch was not rejected")
    var mixed = DeviceCheckBatch(1, [DeviceCheckBatchTap()])
    mixed["action"] = AnyCodable(["kind": "tap", "elementID": "target"])
    let mixedResult = try await DeviceCheckInvoke(tools, "device_act", mixed)
    try DeviceCheckRequire(try DeviceCheckStatus(mixedResult) == "invalidArguments", "Mixing action and steps was not rejected")
    let empty = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckBatch(1, []))
    try DeviceCheckRequire(try DeviceCheckStatus(empty) == "invalidArguments", "Empty batch was not rejected")
    let noAction = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckBatch(1, [
        ["expectation": ["description": "MODEL-EXPECTATION-DESCRIPTION", "condition": ["type": "foregroundAppIs", "appID": "shop"]]]
    ]))
    try DeviceCheckRequire(try DeviceCheckStatus(noAction) == "invalidArguments", "Step without an action was not rejected")
    let lateInvalid = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckBatch(1, [DeviceCheckBatchTap(), ["action": ["kind": "bogusKind"]]]))
    try DeviceCheckRequire(try DeviceCheckStatus(lateInvalid) == "invalidArguments", "Invalid action in a later step was not rejected upfront")
    let stale = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckBatch(99, [DeviceCheckBatchTap()]))
    try DeviceCheckRequire(try DeviceCheckStatus(stale) == "staleObservation" && stale.terminate != true, "Batch did not honor the revision contract")
    try DeviceCheckRequire(await driver.executions.isEmpty, "A rejected batch still dispatched actions")
}

private func DeviceCheckBatchBudgetCountsEachStep() async throws {
    // The action budget is consumed per step: a batch that runs past the
    // remaining budget stops at the boundary with a partial report.
    let allow = DeviceCheckAllowPolicy()
    let driver = DeviceCheckDriver(observations: (1...5).map { DeviceCheckObservation(UInt64($0)) })
    let tools = DeviceAgentTools(coordinator: ExecutionCoordinator(driver: driver, authorizer: allow), authorizer: allow, modelIdentifier: "test-model", maxActions: 2)
    await tools.resetForRun(taskDescription: "Batch action budget")
    _ = try await DeviceCheckInvoke(tools, "device_observe")
    let batch = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckBatch(1, [
        DeviceCheckBatchTap(), DeviceCheckBatchTap(), DeviceCheckBatchTap()
    ]))
    try DeviceCheckRequire(try DeviceCheckStatus(batch) == "actionBudgetExhausted" && batch.terminate == true, "Batch over the action budget did not stop")
    let budgetExecuted = try DeviceCheckBatchExecuted(batch)
    let budgetFailedStep = try DeviceCheckBatchFailedStep(batch)
    try DeviceCheckRequire(budgetExecuted == 2 && budgetFailedStep == 3, "Budget partial report is wrong")
    try DeviceCheckRequire(await driver.executions.count == 2, "Budget overstep still dispatched")
}

private func DeviceCheckStallLadderEscalatesAndStops() async throws {
    // Five delivered steps over an identical screen walk the ladder: hint
    // (L1) → explore (L2) → rescue (L3, non-terminal) → terminal stop. The
    // initial observe counts as the first identical screen.
    let allow = DeviceCheckAllowPolicy()
    // No screenshots: the ladder is driven purely by signal B (same target
    // re-tapped), keeping C out of the sequence.
    let observations = (1...11).map { revision in
        DeviceCheckObservation(UInt64(revision))
    }
    let driver = DeviceCheckDriver(observations: observations, receipts: (0..<9).map { _ in ActionReceipt(delivery: .sent) })
    let tools = DeviceAgentTools(coordinator: ExecutionCoordinator(driver: driver, authorizer: allow), authorizer: allow, modelIdentifier: "test-model")
    await tools.resetForRun(taskDescription: "Stall ladder")
    _ = try await DeviceCheckInvoke(tools, "device_observe")
    // Same target re-tapped over an unchanged screen: signal B walks the
    // ladder from the fourth delivered step.
    let first = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(1))
    try DeviceCheckRequire(try DeviceCheckBody(first)["stall"] == nil, "Stall hint arrived before its threshold")
    let second = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(2))
    try DeviceCheckRequire(try DeviceCheckBody(second)["stall"] == nil, "Stall hint arrived before its threshold")
    let third = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(3))
    try DeviceCheckRequire(try DeviceCheckBody(third)["stall"] == nil, "Stall hint arrived before its threshold")
    let fourth = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(4))
    let hint = try DeviceCheckBody(fourth)["stall"] as? [String: Any]
    try DeviceCheckRequire((hint?["level"] as? Int) == 1, "Fourth identical re-tap did not raise the hint rung")
    try DeviceCheckRequire(DeviceCheckText(fourth).contains("疑似循环"), "Hint guidance text was lost")
    let fifth = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(5))
    let explore = try DeviceCheckBody(fifth)["stall"] as? [String: Any]
    try DeviceCheckRequire((explore?["level"] as? Int) == 2, "Continued stuck evidence did not raise the explore rung")
    try DeviceCheckRequire(DeviceCheckText(fifth).contains("滚动"), "Explore guidance text was lost")
    let sixth = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(6))
    try DeviceCheckRequire(try DeviceCheckStatus(sixth) == "stallRescueRequested" && sixth.terminate != true, "Rung 3 did not ask for a rescue")
    try DeviceCheckRequire(DeviceCheckText(sixth).contains("告知用户"), "Rescue guidance text was lost")
    // Rung 3 fired on act4; the two grace records stay silent, then act7
    // saturates.
    let graceOne = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(7))
    try DeviceCheckRequire(try DeviceCheckBody(graceOne)["stall"] == nil && graceOne.terminate != true, "The first post-rescue step saturated inside the grace window")
    let graceTwo = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(8))
    try DeviceCheckRequire(try DeviceCheckBody(graceTwo)["stall"] == nil && graceTwo.terminate != true, "The second post-rescue step saturated inside the grace window")
    let ninth = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(9))
    try DeviceCheckRequire(try DeviceCheckStatus(ninth) == "stallDetected" && ninth.terminate == true, "Stuck evidence past the grace window did not stop the run")
    let after = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(9))
    try DeviceCheckRequire(try DeviceCheckStatus(after) == "stallDetected" && after.terminate == true, "A stopped stall run still accepted tool calls")
    let record = await tools.finish(status: .completed)
    if case .unconfirmed(let reason) = record.status {
        try DeviceCheckRequire(reason.contains("卡在同一界面"), "Terminal status lost the stall reason")
    } else {
        throw DeviceCheckFailure("Stall stop did not finish unconfirmed")
    }
}

private func DeviceCheckStallResetsWhenApproachChanges() async throws {
    // The hint rung arrives via signal B (same target on an unchanged screen).
    // A genuinely changed screen is the model changing approach: no stall
    // fields, the streak and level clear, and a fresh stuck streak restarts
    // at rung 1.
    let allow = DeviceCheckAllowPolicy()
    let before = (1...5).map { revision in DeviceCheckObservation(UInt64(revision)) }
    // The approach change: a different stable screen (the tapped element's
    // label changed with it, resetting signal B), from which a fresh stuck
    // streak builds back up to rung 1.
    let after = (6...9).map { revision in DeviceCheckObservation(UInt64(revision), label: "Changed") }
    let driver = DeviceCheckDriver(observations: before + after, receipts: (0..<8).map { _ in ActionReceipt(delivery: .sent) })
    let tools = DeviceAgentTools(coordinator: ExecutionCoordinator(driver: driver, authorizer: allow), authorizer: allow, modelIdentifier: "test-model")
    await tools.resetForRun(taskDescription: "Stall reset on approach change")
    _ = try await DeviceCheckInvoke(tools, "device_observe")
    _ = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(1))
    _ = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(2))
    _ = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(3))
    let hinted = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(4))
    let hint = try DeviceCheckBody(hinted)["stall"] as? [String: Any]
    try DeviceCheckRequire((hint?["level"] as? Int) == 1, "Fixture did not reach the hint rung")
    let changed = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(5))
    try DeviceCheckRequire(try DeviceCheckBody(changed)["stall"] == nil, "A changed screen still carried stall guidance")
    _ = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(6))
    _ = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(7))
    let fresh = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(8))
    let freshHint = try DeviceCheckBody(fresh)["stall"] as? [String: Any]
    try DeviceCheckRequire((freshHint?["level"] as? Int) == 1, "A fresh stuck streak did not restart at rung 1")
}

private func DeviceCheckIrreversibleGateRequiresStatePlan() async throws {
    // A tap on an irreversible target (发送) is refused without an L2 (element
    // value) verification plan, refused with an L1 plan, and delivered with a
    // state-level plan.
    let allow = DeviceCheckAllowPolicy()
    let sendObservation = { revision in
        DeviceObservation(
            deviceID: "phone", foregroundAppID: "shop", revision: revision, source: .accessibilityTree,
            elements: [
                ObservedElement(identifier: "send", label: "发送", visibility: .visible),
                ObservedElement(identifier: "status", label: "状态", value: "idle", visibility: .visible)
            ]
        )
    }
    let driver = DeviceCheckDriver(observations: (1...6).map(sendObservation), receipts: (0..<2).map { _ in ActionReceipt(delivery: .sent) })
    let tools = DeviceAgentTools(coordinator: ExecutionCoordinator(driver: driver, authorizer: allow), authorizer: allow, modelIdentifier: "test-model")
    await tools.resetForRun(taskDescription: "Irreversible verification gate")
    _ = try await DeviceCheckInvoke(tools, "device_observe")
    let bare = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(1, action: ["kind": "tap", "elementID": "send"]))
    try DeviceCheckRequire(try DeviceCheckStatus(bare) == "needsVerificationPlan" && bare.terminate != true, "Irreversible tap without a plan was not refused")
    try DeviceCheckRequire(DeviceCheckText(bare).contains("验证计划"), "The gate lost its actionable guidance")
    try DeviceCheckRequire(await driver.executions.isEmpty, "The gated action was still dispatched")
    let visibleOnly = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(
        1, action: ["kind": "tap", "elementID": "send"],
        expectation: DeviceCheckExpectation(["type": "elementIsVisible", "appID": "shop", "elementID": "send"])
    ))
    try DeviceCheckRequire(try DeviceCheckStatus(visibleOnly) == "needsVerificationPlan", "An L1 plan satisfied the irreversible gate")
    try DeviceCheckRequire(await driver.executions.isEmpty, "An L1-plan gated action was still dispatched")
    let planned = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(
        1, action: ["kind": "tap", "elementID": "send"],
        expectation: DeviceCheckExpectation(["type": "elementValueEquals", "appID": "shop", "elementID": "status", "expectedValue": "sent"])
    ))
    try DeviceCheckRequire(try DeviceCheckStatus(planned) == "actionResult", "A state-level plan did not unlock the irreversible action")
    try DeviceCheckRequire(await driver.executions.count == 1, "The planned action was not dispatched exactly once")
    try DeviceCheckRequire(try DeviceCheckDelivery(planned) == "sent", "The delivered action lost its receipt")
}

private func DeviceCheckIrreversibleGateAcceptsEffectPlan() async throws {
    // An L3 effect plan (elementSignatureGained vs. the pre-action baseline)
    // unlocks the irreversible gate, and the post-action verify runs the real
    // diff: a post-observation without the signature records notAchieved even
    // though the action was delivered; a genuinely new signature achieves.
    let allow = DeviceCheckAllowPolicy()
    // A plain tap resolves against `latest` (the observe capture) and only the
    // post-action read consumes the second observation: [observe, post].
    let pre = DeviceObservation(
        deviceID: "phone", foregroundAppID: "shop", revision: 1, source: .accessibilityTree,
        elements: [ObservedElement(identifier: "send", label: "发送", visibility: .visible)]
    )
    let postWithout = DeviceObservation(
        deviceID: "phone", foregroundAppID: "shop", revision: 2, source: .accessibilityTree,
        elements: [ObservedElement(identifier: "send", label: "发送", visibility: .visible)]
    )
    let postWith = DeviceObservation(
        deviceID: "phone", foregroundAppID: "shop", revision: 2, source: .accessibilityTree,
        elements: [
            ObservedElement(identifier: "send", label: "发送", visibility: .visible),
            ObservedElement(identifier: "banner", label: "订单已创建", visibility: .visible)
        ]
    )
    let expectation = DeviceCheckExpectation(["type": "elementSignatureGained", "appID": "shop", "signature": "订单已创建"])

    let denyDriver = DeviceCheckDriver(observations: [pre, postWithout], receipts: [ActionReceipt(delivery: .sent)])
    let denyTools = DeviceAgentTools(coordinator: ExecutionCoordinator(driver: denyDriver, authorizer: allow), authorizer: allow, modelIdentifier: "test-model")
    // Exercise the model-facing contract as well as direct tool invocation.
    for name in ["device_act", "device_verify"] {
        let tool = denyTools.tools().first { $0.name == name }!
        let schema = tool.parameters.mapValues(\.jsonValue)
        let properties = schema["properties"] as? [String: Any]
        let expectationSchema = properties?["expectation"] as? [String: Any]
        let expectationProperties = expectationSchema?["properties"] as? [String: Any]
        let condition = expectationProperties?["condition"] as? [String: Any]
        let fields = condition?["properties"] as? [String: Any]
        let type = fields?["type"] as? [String: Any]
        try DeviceCheckRequire((type?["enum"] as? [String])?.contains("elementSignatureGained") == true,
                               "\(name) did not advertise the L3 condition to the model")
        try DeviceCheckRequire(fields?["signature"] != nil, "\(name) omitted the L3 signature parameter")
    }
    await denyTools.resetForRun(taskDescription: "L3 effect gate")
    _ = try await DeviceCheckInvoke(denyTools, "device_observe")
    let delivered = try await DeviceCheckInvoke(denyTools, "device_act", DeviceCheckAction(
        1, action: ["kind": "tap", "elementID": "send"], expectation: expectation
    ))
    try DeviceCheckRequire(try DeviceCheckStatus(delivered) == "actionResult", "An L3 plan did not unlock the irreversible gate")
    try DeviceCheckRequire(try DeviceCheckDelivery(delivered) == "sent", "The L3-plan action lost its receipt")
    let denyGoal = try DeviceCheckBody(delivered)["goalResult"] as? [String: Any]
    try DeviceCheckRequire((denyGoal?["status"] as? String) == "notAchieved", "A delivered action without the signature was not verified notAchieved")

    let okDriver = DeviceCheckDriver(observations: [pre, postWith], receipts: [ActionReceipt(delivery: .sent)])
    let okTools = DeviceAgentTools(coordinator: ExecutionCoordinator(driver: okDriver, authorizer: allow), authorizer: allow, modelIdentifier: "test-model")
    await okTools.resetForRun(taskDescription: "L3 effect gained")
    _ = try await DeviceCheckInvoke(okTools, "device_observe")
    let verified = try await DeviceCheckInvoke(okTools, "device_act", DeviceCheckAction(
        1, action: ["kind": "tap", "elementID": "send"], expectation: expectation
    ))
    let okGoal = try DeviceCheckBody(verified)["goalResult"] as? [String: Any]
    try DeviceCheckRequire((okGoal?["status"] as? String) == "achieved", "A genuinely gained signature did not verify achieved")
}

private func DeviceCheckIrreversibleGateIndependentOfFullAccess() async throws {
    // Full access removes approvals, not the duty to verify irreversible
    // actions: the gate still refuses a plan-less send.
    let policy = TaskNavigationAuthorizer(fullAccessEnabled: true)
    let sendObservation = { revision in
        DeviceObservation(
            deviceID: "phone", foregroundAppID: "shop", revision: revision, source: .accessibilityTree,
            elements: [ObservedElement(identifier: "send", label: "发送", visibility: .visible)]
        )
    }
    let driver = DeviceCheckDriver(observations: (1...3).map(sendObservation))
    let tools = DeviceAgentTools(coordinator: ExecutionCoordinator(driver: driver, authorizer: policy), authorizer: policy, modelIdentifier: "test-model")
    await tools.resetForRun(taskDescription: "Gate outlives full access")
    _ = try await DeviceCheckInvoke(tools, "device_observe")
    let bare = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(1, action: ["kind": "tap", "elementID": "send"]))
    try DeviceCheckRequire(try DeviceCheckStatus(bare) == "needsVerificationPlan" && bare.terminate != true, "Full access bypassed the irreversible gate")
    try DeviceCheckRequire(await driver.executions.isEmpty, "Full access dispatched a gated action")
}

private func DeviceCheckIrreversibleGateInBatchPrevalidation() async throws {
    // Batch pre-validation applies the gate per step: one plan-less send
    // anywhere in the batch rejects the whole batch before anything runs.
    let allow = DeviceCheckAllowPolicy()
    let sendObservation = { revision in
        DeviceObservation(
            deviceID: "phone", foregroundAppID: "shop", revision: revision, source: .accessibilityTree,
            elements: [
                ObservedElement(identifier: "neutral", label: "普通", visibility: .visible),
                ObservedElement(identifier: "send", label: "发送", visibility: .visible)
            ]
        )
    }
    let driver = DeviceCheckDriver(observations: (1...3).map(sendObservation))
    let tools = DeviceAgentTools(coordinator: ExecutionCoordinator(driver: driver, authorizer: allow), authorizer: allow, modelIdentifier: "test-model")
    await tools.resetForRun(taskDescription: "Gate inside batch pre-validation")
    _ = try await DeviceCheckInvoke(tools, "device_observe")
    let batch = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckBatch(1, [
        DeviceCheckBatchTap(),
        ["action": ["kind": "tap", "elementID": "neutral"]],
        ["action": ["kind": "tap", "elementID": "send"]]
    ]))
    try DeviceCheckRequire(try DeviceCheckStatus(batch) == "needsVerificationPlan" && batch.terminate != true, "A gated batch step was not rejected upfront")
    try DeviceCheckRequire(await driver.executions.isEmpty, "Batch pre-validation still dispatched steps")
}

private func DeviceCheckRecoveryInjectionDeduplicatesAndReappears() async throws {
    // A matched recovery pattern is injected once, goes silent while the
    // screen stays the same, and comes back after a clean screen.
    let allow = DeviceCheckAllowPolicy()
    let dialog = DeviceCheckObservation(1, label: "允许")
    let dialogAgain = DeviceCheckObservation(2, label: "允许")
    let clean = DeviceCheckObservation(3, label: "普通内容")
    let dialogBack = DeviceCheckObservation(4, label: "允许")
    let freshRunFirst = DeviceCheckObservation(5, label: "允许")
    let freshRunSecond = DeviceCheckObservation(6, label: "允许")
    let driver = DeviceCheckDriver(observations: [dialog, dialogAgain, clean, dialogBack, freshRunFirst, freshRunSecond])
    let tools = DeviceAgentTools(coordinator: ExecutionCoordinator(driver: driver, authorizer: allow), authorizer: allow, modelIdentifier: "test-model")
    await tools.resetForRun(taskDescription: "Recovery playbook injection")
    let first = try await DeviceCheckInvoke(tools, "device_observe")
    let injected = try DeviceCheckBody(first)["recovery"] as? [String: Any]
    try DeviceCheckRequire(injected?["pattern"] as? String == "system-permission", "A permission dialog did not inject its pattern")
    try DeviceCheckRequire((injected?["guidance"] as? String)?.contains("权限弹窗") == true, "The recovery guidance text was lost")
    let repeated = try await DeviceCheckInvoke(tools, "device_observe")
    try DeviceCheckRequire(try DeviceCheckBody(repeated)["recovery"] == nil, "The same pattern was re-injected while on screen")
    let cleared = try await DeviceCheckInvoke(tools, "device_observe")
    try DeviceCheckRequire(try DeviceCheckBody(cleared)["recovery"] == nil, "A clean screen carried stale recovery guidance")
    let back = try await DeviceCheckInvoke(tools, "device_observe")
    let reInjected = try DeviceCheckBody(back)["recovery"] as? [String: Any]
    try DeviceCheckRequire(reInjected?["pattern"] as? String == "system-permission", "A reappearing pattern was not injected again")
    // A fresh run resets the dedup state: the same pattern injects again on
    // the new run's first matching observation.
    await tools.resetForRun(taskDescription: "Recovery dedup across runs")
    let acrossRuns = try await DeviceCheckInvoke(tools, "device_observe")
    let across = try DeviceCheckBody(acrossRuns)["recovery"] as? [String: Any]
    try DeviceCheckRequire(across?["pattern"] as? String == "system-permission", "Dedup state leaked across runs")
    let withinFresh = try await DeviceCheckInvoke(tools, "device_observe")
    try DeviceCheckRequire(try DeviceCheckBody(withinFresh)["recovery"] == nil, "The fresh run re-injected the same on-screen pattern")
}

private func DeviceCheckRecoveryInjectedOnActionResult() async throws {
    // The post-action read carries recovery guidance for the screen the model
    // is about to reason over.
    let allow = DeviceCheckAllowPolicy()
    let start = DeviceCheckObservation(1)
    let networkScreen = DeviceCheckObservation(2, label: "网络连接失败")
    let driver = DeviceCheckDriver(
        observations: [start, networkScreen],
        receipts: [ActionReceipt(delivery: .sent)]
    )
    let tools = DeviceAgentTools(coordinator: ExecutionCoordinator(driver: driver, authorizer: allow), authorizer: allow, modelIdentifier: "test-model")
    await tools.resetForRun(taskDescription: "Recovery after a delivered action")
    _ = try await DeviceCheckInvoke(tools, "device_observe")
    let act = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckAction(1))
    try DeviceCheckRequire(try DeviceCheckStatus(act) == "actionResult", "The delivered action lost its result")
    let recovery = try DeviceCheckBody(act)["recovery"] as? [String: Any]
    try DeviceCheckRequire(recovery?["pattern"] as? String == "network-error", "A network-error screen did not inject its pattern")
    try DeviceCheckRequire((recovery?["guidance"] as? String)?.contains("重试") == true, "The network guidance text was lost")
}

private func DeviceCheckMemorySavePersistsAndRefusesSecrets() async throws {
    // memory_save persists into the shared store and refuses credential-like
    // content with a recoverable refusal — memory is never a secret channel.
    let allow = DeviceCheckAllowPolicy()
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("xue-device-memory-\(UUID().uuidString)")
    let store = TaskMemoryStore(directory: directory)
    defer { try? FileManager.default.removeItem(at: directory) }
    let driver = DeviceCheckDriver(observations: [DeviceCheckObservation(1), DeviceCheckObservation(2)])
    let tools = DeviceAgentTools(coordinator: ExecutionCoordinator(driver: driver, authorizer: allow), authorizer: allow, modelIdentifier: "test-model", memory: store)
    await tools.resetForRun(taskDescription: "Remember a habit")
    let saved = try await DeviceCheckInvoke(tools, "memory_save", [
        "kind": AnyCodable("preference"), "content": AnyCodable("奶茶三分糖")
    ])
    try DeviceCheckRequire(try DeviceCheckStatus(saved) == "memorySaved" && saved.terminate != true, "A plain preference was not saved")
    let persisted = store.entries()
    try DeviceCheckRequire(persisted.count == 1 && persisted[0].content == "奶茶三分糖", "The saved memory did not reach the store")
    try DeviceCheckRequire(persisted[0].sourceSessionID != nil, "The memory lost its source session")
    let secret = try await DeviceCheckInvoke(tools, "memory_save", [
        "kind": AnyCodable("environment"), "content": AnyCodable("支付密码是 123456")
    ])
    try DeviceCheckRequire(try DeviceCheckStatus(secret) == "memoryRejected" && secret.terminate != true, "A secret was saved into memory")
    try DeviceCheckRequire(DeviceCheckText(secret).contains("拒绝保存"), "The refusal lost its guidance")
    try DeviceCheckRequire(store.entries().count == 1, "A rejected memory entered the store")
    let injection = store.injectionText()
    try DeviceCheckRequire(injection?.contains("奶茶三分糖") == true, "The saved memory did not appear in injection text")

    // memory_recall is read-only: it returns the stored block, stays available
    // on every call, and does NOT consume the one-shot taskContext delivery —
    // a later device_observe still carries it to the model.
    tools.setMemoryContext(injection)
    let recalled = try await DeviceCheckInvoke(tools, "memory_recall", [:])
    try DeviceCheckRequire(try DeviceCheckStatus(recalled) == "memoryRecalled", "memory_recall did not return the stored block")
    try DeviceCheckRequire(DeviceCheckText(recalled).contains("奶茶三分糖"), "memory_recall lost the saved content")
    let recalledAgain = try await DeviceCheckInvoke(tools, "memory_recall", [:])
    try DeviceCheckRequire(try DeviceCheckStatus(recalledAgain) == "memoryRecalled", "memory_recall was not repeatable")
    let observed = try await DeviceCheckInvoke(tools, "device_observe")
    try DeviceCheckRequire(DeviceCheckText(observed).contains("奶茶三分糖"), "memory_recall consumed the one-shot taskContext delivery")
    let observedAgain = try await DeviceCheckInvoke(tools, "device_observe")
    try DeviceCheckRequire(!DeviceCheckText(observedAgain).contains("奶茶三分糖"), "taskContext was delivered more than once")
}

private func DeviceCheckBatchTapTextCannotBypassVerificationGate() async throws {
    // A tapText step resolves against the live screen: a resolved "发送" tap
    // must hit the same verification gate as a direct tap, even though the
    // pre-validation pass could not have known the label.
    let allow = DeviceCheckAllowPolicy()
    let sendObservation = { revision in
        DeviceObservation(
            deviceID: "phone", foregroundAppID: "shop", revision: revision, source: .accessibilityTree,
            elements: [
                ObservedElement(identifier: "nav", label: "购物车", visibility: .visible),
                ObservedElement(identifier: "send", label: "发送", visibility: .visible)
            ]
        )
    }
    let driver = DeviceCheckDriver(observations: (1...3).map(sendObservation))
    let tools = DeviceAgentTools(coordinator: ExecutionCoordinator(driver: driver, authorizer: allow), authorizer: allow, modelIdentifier: "test-model")
    await tools.resetForRun(taskDescription: "Composite gate coverage")
    _ = try await DeviceCheckInvoke(tools, "device_observe")
    let batch = try await DeviceCheckInvoke(tools, "device_act", DeviceCheckBatch(1, [
        ["action": ["kind": "tapText", "text": "发送"]]
    ]))
    try DeviceCheckRequire(try DeviceCheckStatus(batch) == "needsVerificationPlan" && batch.terminate != true, "A resolved composite tap on an irreversible target bypassed the gate")
    try DeviceCheckRequire(await driver.executions.isEmpty, "The bypassed composite was dispatched")
    let bypassExecuted = try DeviceCheckBatchExecuted(batch)
    try DeviceCheckRequire(bypassExecuted == 0, "The gated composite reported executed steps")
}

private struct DeviceCheckFailure: Error, CustomStringConvertible, Sendable {
    let description: String
    init(_ description: String) { self.description = description }
}

private func DeviceCheckRequire(_ condition: Bool, _ message: String) throws {
    guard condition else { throw DeviceCheckFailure(message) }
}

private func DeviceCheckInvoke(
    _ tools: DeviceAgentTools,
    _ name: String,
    _ parameters: [String: AnyCodable] = [:],
    signal: CancellationToken? = nil
) async throws -> AgentToolResult {
    guard let tool = tools.tools().first(where: { $0.name == name }) else {
        throw DeviceCheckFailure("Missing expected device tool")
    }
    return try await tool.execute(UUID().uuidString, parameters, signal, nil)
}

private func DeviceCheckAction(
    _ revision: UInt64,
    action: [String: Any] = ["kind": "tap", "elementID": "target"],
    expectation: [String: Any]? = nil
) -> [String: AnyCodable] {
    var parameters = ["observationRevision": AnyCodable(String(revision)), "action": AnyCodable(action)]
    if let expectation { parameters["expectation"] = AnyCodable(expectation) }
    return parameters
}

private func DeviceCheckExpectation(_ condition: [String: Any]) -> [String: Any] {
    ["description": "MODEL-EXPECTATION-DESCRIPTION", "condition": condition]
}

private func DeviceCheckText(_ result: AgentToolResult) -> String {
    result.content.compactMap { if case let .text(text) = $0 { text.text } else { nil } }.joined(separator: "\n")
}

private func DeviceCheckImages(_ result: AgentToolResult) -> [ImageContent] {
    result.content.compactMap { if case let .image(image) = $0 { image } else { nil } }
}

private func DeviceCheckBody(_ result: AgentToolResult) throws -> [String: Any] {
    guard let body = try JSONSerialization.jsonObject(with: Data(DeviceCheckText(result).utf8)) as? [String: Any] else {
        throw DeviceCheckFailure("Device tool did not return a structured text result")
    }
    return body
}

private func DeviceCheckStatus(_ result: AgentToolResult) throws -> String? { try DeviceCheckBody(result)["status"] as? String }
private func DeviceCheckDelivery(_ result: AgentToolResult) throws -> String? { try DeviceCheckBody(result)["delivery"] as? String }
private func DeviceCheckRevision(_ result: AgentToolResult) throws -> String? {
    let observation = try DeviceCheckBody(result)["observation"] as? [String: Any]
    return observation?["revision"] as? String
}
private func DeviceCheckGoal(_ result: AgentToolResult) throws -> String? {
    let goal = try DeviceCheckBody(result)["goalResult"] as? [String: Any]
    return goal?["status"] as? String
}

private func DeviceCheckObservation(
    _ revision: UInt64,
    app: String = "shop",
    label: String = "Target",
    identifier: String = "target",
    value: String? = nil,
    focus: ElementFocusState = .notFocused,
    visibility: ElementVisibility = .visible,
    frameX: Double = 10,
    screenshot: Data? = nil
) -> DeviceObservation {
    DeviceObservation(
        deviceID: "phone", foregroundAppID: app, revision: revision, source: .accessibilityTree,
        elements: [ObservedElement(
            identifier: identifier, label: label, value: value,
            frame: ElementFrame(x: frameX, y: 10, width: 100, height: 40),
            visibility: visibility, focusState: focus
        )],
        screenshotData: screenshot
    )
}

private func DeviceCheckSensitiveObservation(_ revision: UInt64) -> DeviceObservation {
    DeviceObservation(
        deviceID: "phone", foregroundAppID: "shop", revision: revision, source: .accessibilityTree,
        elements: [
            ObservedElement(identifier: "target", label: "Public content", visibility: .visible),
            ObservedElement(identifier: "password", label: "Password", value: "PRIVATE-OBSERVED-VALUE", isSensitive: true)
        ], screenshotData: Data("PRIVATE-SCREENSHOT".utf8)
    )
}

private struct DeviceCheckAllowPolicy: ActionAuthorizer {
    func decision(for action: Action, using observation: DeviceObservation) -> AuthorizationDecision { .allow }
}

private struct DeviceCheckDenyPolicy: ActionAuthorizer {
    func decision(for action: Action, using observation: DeviceObservation) -> AuthorizationDecision {
        .deny(reason: "RAW-POLICY-REASON")
    }
}

private enum DeviceCheckGatePoint: Sendable { case observe, context, perform }

private struct DeviceCheckExecution: Sendable {
    let action: Action
    let observation: DeviceObservation
}

private actor DeviceCheckDriver: DeviceDriver {
    nonisolated let capabilities: Set<DeviceCapability>
    private var observations: [DeviceObservation]
    private var receipts: [ActionReceipt]
    private var context: DeviceContext?
    private let contextOverride: DeviceContext?
    private let failPerform: Bool
    private let gatePoint: DeviceCheckGatePoint?
    private let gate: DeviceCheckGate?
    private(set) var observationCount = 0
    private(set) var executions: [DeviceCheckExecution] = []

    init(
        observations: [DeviceObservation],
        capabilities: Set<DeviceCapability> = Set(DeviceCapability.allCases),
        receipts: [ActionReceipt] = [],
        contextOverride: DeviceContext? = nil,
        failPerform: Bool = false,
        gatePoint: DeviceCheckGatePoint? = nil,
        gate: DeviceCheckGate? = nil
    ) {
        self.observations = observations
        self.capabilities = capabilities
        self.receipts = receipts
        self.contextOverride = contextOverride
        self.failPerform = failPerform
        self.gatePoint = gatePoint
        self.gate = gate
    }

    func observe() async -> ObservationResult {
        observationCount += 1
        if gatePoint == .observe {
            do { try await gate?.hold() } catch { return .unavailable(.cancelled) }
        }
        guard !observations.isEmpty else {
            return .unavailable(.failed(source: .accessibilityTree, reason: "RAW-OBSERVATION-ERROR"))
        }
        let observation = observations.removeFirst()
        context = DeviceContext(
            deviceID: observation.deviceID, foregroundAppID: observation.foregroundAppID,
            observationRevision: observation.revision,
            focusedElementID: observation.elements.first(where: { $0.focusState == .focused })?.identifier
        )
        return .available(observation)
    }

    func currentContext() async throws -> DeviceContext {
        if gatePoint == .context { try await gate?.hold() }
        guard let current = contextOverride ?? context else { throw DeviceCheckFailure("RAW-CONTEXT-ERROR") }
        return current
    }

    func perform(_ action: Action, using observation: DeviceObservation) async throws -> ActionReceipt {
        executions.append(DeviceCheckExecution(action: action, observation: observation))
        if gatePoint == .perform { try await gate?.hold() }
        if failPerform { throw DeviceCheckFailure("RAW-THROWN-ADAPTER-ERROR") }
        return receipts.isEmpty ? ActionReceipt(delivery: .sent) : receipts.removeFirst()
    }
}

private actor DeviceCheckInteraction: TextTaskInteractionHandler {
    private var approvals: [Bool]
    private var sensitive: [Bool]
    private let restoreAllowed: Bool
    private(set) var resumedAppIDs: [String] = []
    private let approvalGate: DeviceCheckGate?
    private let sensitiveGate: DeviceCheckGate?
    private(set) var approvalPrompts: [ApprovalPrompt] = []
    private(set) var sensitivePrompts: [SensitiveUploadPrompt] = []

    init(
        approvals: [Bool] = [], sensitive: [Bool] = [], restoreAllowed: Bool = true,
        approvalGate: DeviceCheckGate? = nil, sensitiveGate: DeviceCheckGate? = nil
    ) {
        self.approvals = approvals
        self.sensitive = sensitive
        self.restoreAllowed = restoreAllowed
        self.approvalGate = approvalGate
        self.sensitiveGate = sensitiveGate
    }

    func decide(_ prompt: ApprovalPrompt) async -> Bool {
        approvalPrompts.append(prompt)
        let answer = approvals.isEmpty ? false : approvals.removeFirst()
        try? await approvalGate?.hold()
        return answer
    }

    func resumeAfterApproval(in targetAppID: String) async -> Bool {
        resumedAppIDs.append(targetAppID)
        return restoreAllowed
    }

    func confirmSensitiveUpload(_ prompt: SensitiveUploadPrompt) async -> Bool {
        sensitivePrompts.append(prompt)
        let answer = sensitive.isEmpty ? false : sensitive.removeFirst()
        try? await sensitiveGate?.hold()
        return answer
    }
}

private actor DeviceCheckGate {
    private let cooperative: Bool
    private var started = false
    private var released = false
    private var startedWaiters: [CheckedContinuation<Void, Never>] = []
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var cancelled = false

    init(cooperative: Bool = true) { self.cooperative = cooperative }

    func waitForStart() async {
        if started { return }
        await withCheckedContinuation { startedWaiters.append($0) }
    }

    func hold() async throws {
        started = true
        let waiters = startedWaiters
        startedWaiters = []
        waiters.forEach { $0.resume() }
        if cooperative {
            await withTaskCancellationHandler {
                await suspend()
            } onCancel: {
                Task { await self.release(cancelled: true) }
            }
            try Task.checkCancellation()
        } else {
            await suspend()
        }
    }

    private func suspend() async {
        if released { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func release(cancelled: Bool = false) {
        self.cancelled = self.cancelled || cancelled
        released = true
        let continuation = continuation
        self.continuation = nil
        continuation?.resume()
    }
}
