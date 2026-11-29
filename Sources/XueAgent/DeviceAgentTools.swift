import Foundation
import PiSwiftAI
import PiSwiftAgent
import XueCore

/// One shared policy for the tool adapter and execution coordinator. Full access
/// removes action confirmations; platform, target and delivery checks remain active.
public final class TaskNavigationAuthorizer: ActionAuthorizer, @unchecked Sendable {
    private let lock = NSLock()
    private var fullAccess: Bool

    public init(fullAccessEnabled: Bool = false) { fullAccess = fullAccessEnabled }

    public var fullAccessEnabled: Bool {
        get { lock.withLock { fullAccess } }
        set { lock.withLock { fullAccess = newValue } }
    }

    public func decision(for action: Action, using observation: DeviceObservation) -> AuthorizationDecision {
        let fullAccess = fullAccessEnabled
        let decision = navigationDecision(for: action, using: observation)
        return fullAccess && decision == .requireApproval ? .allow : decision
    }

    private func navigationDecision(for action: Action, using observation: DeviceObservation) -> AuthorizationDecision {
        switch action.kind {
        case .openApp, .scroll, .swipe:
            return .allow
        // Composites are resolved to primitives before authorization; the
        // defensive default below keeps the switch exhaustive.
        case .tapText, .goBack:
            return .requireApproval
        case .tap(let identifier):
            guard let target = observation.elements.first(where: { $0.identifier == identifier }),
                  !target.isSensitive,
                  let label = (target.label?.isEmpty == false ? target.label : target.value)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !label.isEmpty else { return .requireApproval }
            let text = label.lowercased()
            if text.allSatisfy(\.isNumber), observation.elements.contains(where: \.isSensitive) {
                return .deny(reason: "Secure keypad input requires direct user interaction.")
            }
            // Word lists live in XueCore's IrreversibleActionClassifier so the
            // executor's verification-plan gate and this authorizer never drift
            // apart. Dismissal buttons must be matched before the confirmation
            // substrings: "不允许" contains "允许", "don't allow" contains
            // "allow", and dismissing a dialog never commits anything.
            let confirmations = IrreversibleActionClassifier.confirmationLabels
            let dismissals = IrreversibleActionClassifier.dismissalLabels
            if dismissals.contains(where: { text.contains($0) }) { return .allow }
            return confirmations.contains(where: { text.contains($0) }) ? .requireApproval : .allow
        case .enterText(let identifier, _):
            guard let target = observation.elements.first(where: { $0.identifier == identifier }), !target.isSensitive else {
                return .deny(reason: "Sensitive fields require direct user input.")
            }
            let label = (target.label ?? "").lowercased()
            return label.contains("搜索") || label.contains("search") ? .allow : .requireApproval
        case .tapCoordinate(let x, let y):
            // Coordinates cannot bypass the label policy. Authorize only a
            // small, identified target that contains the actual touch point.
            let targets = observation.elements.filter { element in
                guard let frame = element.frame, frame.width > 0, frame.height > 0,
                      frame.width <= 240, frame.height <= 120 else { return false }
                return x >= frame.x && x < frame.x + frame.width && y >= frame.y && y < frame.y + frame.height
            }.sorted { ($0.frame!.width * $0.frame!.height) < ($1.frame!.width * $1.frame!.height) }
            guard !targets.contains(where: \.isSensitive) else { return .requireApproval }
            let identified = targets.filter { !($0.label ?? $0.value ?? "").isEmpty }
            guard !identified.isEmpty else { return .requireApproval }
            for target in identified {
                let result = navigationDecision(for: Action(kind: .tap(elementID: target.identifier)), using: observation)
                if result != .allow { return result }
            }
            return .allow
        case .pressKey:
            return .requireApproval
        }
    }
}

/// Device tools for Pi's existing loop, backed by one shared coordinator per device.
/// The runtime owns model/tool/time budgets; this adapter only bounds action attempts
/// and approval rechecks. It never calls a model or automatically replays an action.
enum DeviceToolDiagnostics {
    static let lock = NSLock()

    static func record(_ fact: String) {
        // Release-visible os_log channel (B1): facts are fixed copy, stage
        // codes, and identifiers only. The DEBUG file channel below stays for
        // runbook forensics.
        DiagnosticsLog.log(fact)
        #if DEBUG && os(iOS)
        lock.lock()
        defer { lock.unlock() }
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        var url = docs.appendingPathComponent("device-tool-diagnostic.txt")
        do {
            if !FileManager.default.fileExists(atPath: url.path) {
                guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.protectionKey: FileProtectionType.complete]) else { return }
            }
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try url.setResourceValues(values)
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data("\(Date().ISO8601Format()) \(fact)\n".utf8))
        } catch { }
        #endif
    }
}

public actor DeviceAgentTools {
    private let coordinator: ExecutionCoordinator
    private let authorizer: any ActionAuthorizer
    private let interaction: any TextTaskInteractionHandler
    private let includeScreenshot: Bool
    private let redactedScreenContentAuthorized: Bool
    private let modelIdentifier: String
    private let history: TaskHistoryStore?
    private let maxActions: Int
    private let maxApprovalAttempts: Int
    private let requestBuilder = ModelRequestBuilder()
    private let verifier = StructuredObservationVerifier()

    public private(set) var steps: [TaskStepRecord] = []
    /// Only device_verify establishes the final goal result. An act's optional
    /// expectation verifies that step's postcondition, not the entire task.
    public private(set) var verifiedResult: GoalResult?
    public private(set) var terminalStatus: TaskFinishStatus?
    public private(set) var actionCount = 0
    /// True while a user decision (approval, sensitive upload, restore) is
    /// pending on the current run. The controller's stall watchdog must not
    /// treat this as a wedged run: a human deciding is progress, not a hang.
    public private(set) var awaitingUserDecision = false
    /// Only expose permission waits belonging to an active tool in this run.
    public var awaitingSystemAuthorization: Bool {
        get async {
            guard hasRun, !resetting, terminalStatus == nil, let identifier = operationID else { return false }
            let generation = runID
            let waiting = await coordinator.awaitingSystemAuthorization(owner: coordinatorOwner)
            return waiting && generation == runID && operationID == identifier
                && !resetting && terminalStatus == nil
        }
    }
    /// Machine-readable terminal outcome ("finished", "unsupported", …) so the
    /// UI can map fixed statuses without parsing localized reasons.
    public private(set) var terminalCode: String?
    public var latestObservationRevision: UInt64? { latest?.observation.revision }

    private var runID = UUID()
    // Coordinator ownership crosses Tools instances; local runID alone cannot
    // protect a new instance from this instance's delayed cancellation callback.
    private var coordinatorOwner = ExecutionCoordinator.OperationOwner()
    /// Pre-action element signatures from the most recent executed act (R3
    /// L3 diff baseline). A standalone device_verify reuses it; L3 conditions
    /// without any baseline stay unconfirmed, never achieved.
    private var lastActBaselineSignatures: Set<String>?
    private var hasRun = false
    private var resetting = false
    private var resetWasStopped = false
    private var taskDescription = ""
    /// Optional durable-memory store (F1): memory_save persists entries and
    /// the injection text rides along on every request assembly.
    private let memory: TaskMemoryStore?
    /// Memory injection text for the CURRENT run, set by the host at run
    /// start. Lives outside taskDescription so history keeps the user's own
    /// words. Lock-protected so a synchronous host can set it right before
    /// submit without an await.
    private let memoryContextLock = NSLock()
    private nonisolated(unsafe) var memoryContextStorage: String?
    private nonisolated(unsafe) var memoryContextDelivered = false
    private var startedAt = Date()
    private var deviceID: String?
    private var latest: DevicePreparedObservation?
    private var consecutiveNotSent = 0
    /// Local loop detection (R2): pure judgment over observation signatures,
    /// repeated action targets and screenshot digests; escalates hint →
    /// explore → rescue and stops a run that stays wedged.
    private var stallDetector = StallDetector()
    /// Last recovery pattern injected into a result; a pattern that stays
    /// on screen is not re-injected, one that reappears after a clean screen
    /// is.
    private var lastRecoveryPatternID: String?
    /// Bounded notSent self-healing: after this many consecutive notSent
    /// receipts the tool re-observes itself and lets the model change approach;
    /// one more failure then stops the run (see notSentStopLimit).
    private static let notSentSelfCheckAfter = 2
    private static let notSentStopLimit = 3
    /// Stall self-heal ladder texts (R2): hint, then explore, then rescue.
    private static let stallHint = "疑似循环：最近几次观察与动作几乎没有变化，请换一条路径（换元素、先滚动或返回上一级）。"
    private static let stallExplore = "仍未摆脱循环：请先向一个新方向滚动探索并重新观察，再决定下一步；不要重复同一目标。"
    private static let stallRescue = "已多次尝试仍卡在同一界面：请换一种完全不同的做法，或如实告知用户此任务当前无法完成及卡住的位置。"

    private static func stallGuidance(_ level: Int) -> String {
        switch level {
        case 1: stallHint
        case 2: stallExplore
        default: stallRescue
        }
    }

    private static func stallExtra(_ event: StallDetector.Event?) -> [String: Any]? {
        guard case .escalate(level: let level)? = event else { return nil }
        return ["stall": ["level": level, "guidance": stallGuidance(level)]]
    }

    /// Records one delivered step's outcome for stall detection (only sent
    /// deliveries count: an undelivered input left the screen untouched and
    /// has its own notSent ladder).
    /// Pre-execution verification gate (R3): an irreversible action must
    /// carry an L2 (element value) expectation. This is a verification
    /// discipline, deliberately independent of any approval policy — full
    /// access mode removes approvals, not the duty to verify what cannot be
    /// undone. Recoverable: the model supplies the plan and retries.
    static func requiresVerificationPlan(
        _ action: Action,
        in observation: DeviceObservation,
        expectation: GoalExpectation?
    ) throws {
        guard IrreversibleActionClassifier.isIrreversible(action, in: observation) else { return }
        guard expectation?.condition.isStateLevel != true else { return }
        throw DeviceToolFailure.needsVerificationPlan
    }
    /// Recovery playbook injection (R4): match the observation against the
    /// table and return the extra body payload, deduplicating a pattern that
    /// stays on screen. Diagnostics record the hit for recovery statistics.
    private func recoveryExtra(for observation: DeviceObservation) -> [String: Any]? {
        guard let pattern = RecoveryPlaybook.match(observation: observation) else {
            lastRecoveryPatternID = nil
            return nil
        }
        guard pattern.id != lastRecoveryPatternID else { return nil }
        lastRecoveryPatternID = pattern.id
        DeviceToolDiagnostics.record("recovery:\(pattern.id)")
        return ["recovery": ["pattern": pattern.id, "guidance": pattern.guidance]]
    }

    /// Carries the run's memory block on the first tool result of the run.
    private func taskContextExtra() -> [String: Any]? {
        // Read the storage directly: memoryContext's getter takes the same
        // non-reentrant lock, so calling it inside withLock self-deadlocks.
        return memoryContextLock.withLock {
            guard !memoryContextDelivered, let stored = memoryContextStorage, !stored.isEmpty else { return nil }
            memoryContextDelivered = true
            return ["taskContext": stored]
        }
    }

    private static func mergedExtra(_ parts: [String: Any]?...) -> [String: Any]? {
        var combined: [String: Any] = [:]
        for part in parts where part != nil {
            for (key, value) in part! { combined[key] = value }
        }
        return combined.isEmpty ? nil : combined
    }

    /// Stall signals must come from ONE observation: the fingerprint and the
    /// screen-unchanged judgment both read the post-action screen. Computing
    /// the fingerprint from the execution-time observation would pair the
    /// old screen's target with the new screen's "unchanged" answer and
    /// shift the whole sequence by half a step.
    private func recordStall(observation: DeviceObservation, action: Action) -> StallDetector.Event? {
        let fingerprint = ActionSummarizer.targetFingerprint(for: action, in: observation)
        return stallDetector.recordStep(
            app: observation.foregroundAppID,
            labels: observation.elements.compactMap { $0.label ?? $0.value },
            screenshot: observation.screenshotData,
            actionFingerprint: fingerprint
        )
    }
    private var finishedRecord: TaskRecord?
    private var operationID: UUID?
    private var operation: Task<AgentToolResult, Never>?

    public init(
        coordinator: ExecutionCoordinator,
        authorizer: any ActionAuthorizer,
        interaction: any TextTaskInteractionHandler = DenyingInteractionHandler(),
        includeScreenshot: Bool = false,
        redactedScreenContentAuthorized: Bool = false,
        modelIdentifier: String,
        history: TaskHistoryStore? = nil,
        maxActions: Int = 40,
        maxApprovalAttempts: Int = 3,
        memory: TaskMemoryStore? = nil
    ) {
        self.coordinator = coordinator
        self.authorizer = authorizer
        self.interaction = interaction
        self.includeScreenshot = includeScreenshot
        self.redactedScreenContentAuthorized = redactedScreenContentAuthorized
        self.modelIdentifier = modelIdentifier
        self.history = history
        self.maxActions = max(0, maxActions)
        self.maxApprovalAttempts = max(1, maxApprovalAttempts)
        self.memory = memory
    }

    /// All tools also declare sequential execution to Pi. An overlapping direct
    /// invocation fails without input; actor reentrancy cannot start a second tool.
    public nonisolated func tools() -> [AgentTool] {
        let hasActions = Self.actionVariants.contains { coordinator.capabilities.contains($0.capability) }
        let hasMemory = memory != nil
        return DeviceToolOperation.allCases.filter { ($0 != .act || hasActions) && ($0 != .memorySave || hasMemory) && ($0 != .memoryRecall || hasMemory) }.map { kind in
            AgentTool(
                label: kind.label,
                name: kind.rawValue,
                description: kind.toolDescription,
                parameters: Self.parameters(for: kind, capabilities: coordinator.capabilities),
                execute: { [self] _, parameters, signal, _ in
                    await invoke(kind, parameters: parameters, signal: signal)
                },
                outputSchema: nil,
                executionMode: .sequential
            )
        }
    }

    /// Waits for the previous tool to leave the coordinator before enabling a new
    /// run. Late cancellation callbacks are scoped to the run that registered them.
    /// Host sets the per-run memory injection text (already budget-checked
    /// via TaskMemoryStore.injectionText). nil clears it. Synchronous on
    /// purpose: the host wires it immediately before submit.
    public nonisolated func setMemoryContext(_ text: String?) {
        memoryContextLock.withLock {
            memoryContextStorage = text
            memoryContextDelivered = false
        }
    }

    private var memoryContext: String? { memoryContextLock.withLock { memoryContextStorage } }

    public func resetForRun(taskDescription: String) async {
        let resetID = UUID()
        let previousOwner = coordinatorOwner
        coordinatorOwner = ExecutionCoordinator.OperationOwner()
        runID = resetID
        resetting = true
        resetWasStopped = false
        let previous = operation
        if let previous {
            previous.cancel()
            await coordinator.stop(owner: previousOwner)
            _ = await previous.value
        }
        guard runID == resetID else { return }
        operation = nil
        operationID = nil
        lastActBaselineSignatures = nil
        self.taskDescription = taskDescription
        startedAt = Date()
        deviceID = nil
        latest = nil
        steps = []
        verifiedResult = nil
        let stoppedDuringReset = resetWasStopped || Task.isCancelled
        terminalStatus = stoppedDuringReset ? DeviceToolFailure.stopped.status : nil
        terminalCode = stoppedDuringReset ? DeviceToolFailure.stopped.code : nil
        finishedRecord = nil
        actionCount = 0
        consecutiveNotSent = 0
        stallDetector.reset()
        lastRecoveryPatternID = nil
        memoryContextLock.withLock { memoryContextDelivered = false }
        hasRun = true
        resetting = false
    }

    /// Submitted system input cannot be withdrawn. Its eventual receipt is still
    /// recorded, including unknown delivery, before finish returns.
    public func stop() async {
        await stop(ifRunID: runID)
    }

    /// Available after finish. No raw observation, adapter error, model rationale,
    /// expectation text, or input text is copied into this record.
    public func finalRecord() -> TaskRecord? { finishedRecord }

    /// Idempotent. The host may instead omit history and persist its own run result
    /// from steps, verifiedResult and terminalStatus. Caller-provided reason text
    /// is reduced to a fixed status summary before persistence.
    @discardableResult
    public func finish(status: TaskFinishStatus, replacingCleanupStop: Bool = false) async -> TaskRecord {
        if let finishedRecord { return finishedRecord }
        let generation = runID
        // A host failure can stop device work as cleanup. Preserve its actual
        // cause in the task record instead of recording that side effect as a
        // user stop. Other terminal device verdicts remain authoritative.
        let cleanupStop: Bool
        if case .stopped? = terminalStatus { cleanupStop = replacingCleanupStop }
        else { cleanupStop = false }
        if terminalStatus == nil || cleanupStop {
            terminalStatus = Self.sanitizedFinishStatus(status, verified: verifiedResult)
            terminalCode = "finished"
        }
        let pending = operation
        let owner = coordinatorOwner
        if let pending {
            pending.cancel()
            await coordinator.stop(owner: owner)
            _ = await pending.value
        }
        // A reset cannot make a late finish persist the following run's content.
        guard generation == runID else {
            return TaskRecord(
                taskDescription: "",
                startedAt: Date(),
                status: .stopped(reason: "运行已被替换；未保存迟到的设备结果。"),
                steps: []
            )
        }
        if let finishedRecord { return finishedRecord }
        let record = TaskRecord(
            taskDescription: taskDescription,
            startedAt: startedAt,
            status: terminalStatus ?? .unconfirmed(reason: "无法确认设备任务结果。"),
            steps: steps
        )
        finishedRecord = record
        latest = nil
        if let history { await history.add(record) }
        return record
    }

    private func invoke(
        _ kind: DeviceToolOperation,
        parameters: [String: AnyCodable],
        signal: CancellationToken?
    ) async -> AgentToolResult {
        guard hasRun, !resetting else {
            return Self.result(kind, code: "runNotStarted", terminate: true, isError: true)
        }
        if Task.isCancelled || signal?.isCancelled == true {
            await stop(ifRunID: runID)
        }
        guard terminalStatus == nil else {
            return Self.result(kind, code: terminalCode ?? "runTerminated", terminate: true, isError: true)
        }
        guard operation == nil else {
            return Self.result(kind, code: "deviceBusy", terminate: false, isError: true)
        }
        let generation = runID
        let identifier = UUID()
        let task = Task { await perform(kind, parameters: parameters, generation: generation) }
        operation = task
        operationID = identifier
        // Pi tokens do not cancel Swift Tasks on their own. Cancel synchronously,
        // then stop the same run's coordinator, including an in-flight observation.
        let unregister = signal?.onCancel { [self] in
            task.cancel()
            Task { await stop(ifRunID: generation) }
        }
        defer { unregister?() }
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: { [self] in
            task.cancel()
            Task { await stop(ifRunID: generation) }
        }
        if operationID == identifier {
            operation = nil
            operationID = nil
        }
        return result
    }

    private func stop(ifRunID generation: UUID) async {
        guard generation == runID else { return }
        if resetting { resetWasStopped = true }
        if terminalStatus == nil {
            terminalStatus = DeviceToolFailure.stopped.status
            terminalCode = DeviceToolFailure.stopped.code
        }
        latest = nil
        verifiedResult = nil
        let owner = coordinatorOwner
        operation?.cancel()
        await coordinator.stop(owner: owner)
    }

    /// Awaits a user decision with the awaitingUserDecision flag raised, so
    /// observers can tell a pending human decision from a wedged run.
    private func awaitUserDecision(_ work: @escaping @Sendable () async -> Bool) async -> Bool {
        awaitingUserDecision = true
        defer { awaitingUserDecision = false }
        return await DeviceToolDecision.wait(work)
    }

    private func checkActive(_ generation: UUID) throws {
        guard generation == runID, !resetting, !Task.isCancelled, terminalStatus == nil else {
            throw DeviceToolFailure.stopped
        }
    }

    private func perform(
        _ kind: DeviceToolOperation,
        parameters: [String: AnyCodable],
        generation: UUID
    ) async -> AgentToolResult {
        do {
            try checkActive(generation)
            switch kind {
            case .observe:
                guard parameters.isEmpty else { throw DeviceToolFailure.invalidArguments }
                DeviceToolDiagnostics.record("run=\(generation) observe=started")
                let prepared = try await capture(generation)
                try checkActive(generation)
                DeviceToolDiagnostics.record("run=\(generation) observe=completed revision=\(prepared.observation.revision) elements=\(prepared.observation.elements.count) framed=\(prepared.observation.elements.filter { $0.frame != nil }.count)")
                let stallEvent = stallDetector.recordObservation(
                    app: prepared.observation.foregroundAppID,
                    labels: prepared.observation.elements.compactMap { $0.label ?? $0.value },
                    screenshot: prepared.observation.screenshotData
                )
                if case .saturated = stallEvent {
                    return fail(.stallDetected, kind: kind, generation: generation)
                }
                return Self.result(kind, code: "observed", prepared: prepared, extra: Self.mergedExtra(Self.stallExtra(stallEvent), recoveryExtra(for: prepared.observation), taskContextExtra()))
            case .act:
                return try await act(parameters, generation: generation)
            case .verify:
                guard Set(parameters.keys) == ["expectation"] else { throw DeviceToolFailure.invalidArguments }
                let plan = try Self.parsePlan(parameters, needsAction: false)
                guard let expectation = plan.expectation else { throw DeviceToolFailure.invalidArguments }
                let prepared = try await capture(generation)
                try checkActive(generation)
                let goal = verify(expectation, using: prepared, baseline: lastActBaselineSignatures)
                verifiedResult = goal
                if goal == .achieved {
                    terminalStatus = .completed
                    terminalCode = "goalAchieved"
                }
                return Self.result(kind, code: "verified", goal: goal, prepared: prepared, terminate: goal == .achieved)
            case .waitFor:
                return try await waitFor(parameters, generation: generation)
            case .memorySave:
                guard let memory else {
                    return Self.result(kind, code: "memoryUnavailable", terminate: false, isError: true)
                }
                guard Set(parameters.keys).isSubset(of: ["kind", "content"]),
                      let rawKind = parameters["kind"]?.value as? String,
                      let entryKind = MemoryEntry.Kind(rawValue: rawKind),
                      let content = parameters["content"]?.value as? String else {
                    throw DeviceToolFailure.invalidArguments
                }
                do {
                    _ = try memory.save(kind: entryKind, content: content, sourceSessionID: runID.uuidString)
                    DeviceToolDiagnostics.record("memory:saved kind=\(entryKind.rawValue)")
                    return Self.result(kind, code: "memorySaved")
                } catch TaskMemoryError.sensitiveContent {
                    return Self.result(kind, code: "memoryRejected",
                        goal: .unconfirmed(reason: "记忆内容包含密码/验证码/凭据类敏感信息，已拒绝保存；请改写为不含敏感信息的表述，或放弃这条记忆。"), isError: true)
                } catch {
                    return Self.result(kind, code: "memoryRejected",
                        goal: .unconfirmed(reason: "记忆内容为空或无效；请补充实际内容再保存。"), isError: true)
                }
            case .memoryRecall:
                // Read-only: returns the current injection text without
                // consuming the one-shot taskContext delivery, so a later
                // device_observe still carries it.
                guard memory != nil else {
                    return Self.result(kind, code: "memoryUnavailable", terminate: false, isError: true)
                }
                let stored = memoryContext ?? ""
                if stored.isEmpty {
                    return Self.result(kind, code: "memoryEmpty", terminate: false,
                        extra: ["memory": "本机还没有保存任何记忆。"])
                }
                DeviceToolDiagnostics.record("memory:recalled chars=\(stored.count)")
                return Self.result(kind, code: "memoryRecalled", terminate: false, extra: ["memory": stored])
            }
        } catch let failure as DeviceToolFailure {
            return fail(failure, kind: kind, generation: generation, delivery: kind == .act ? .notSent : nil)
        } catch {
            // Parser and platform errors may contain model/adapter-controlled data.
            return fail(.invalidArguments, kind: kind, generation: generation, delivery: kind == .act ? .notSent : nil)
        }
    }

    private func capture(_ generation: UUID) async throws -> DevicePreparedObservation {
        try checkActive(generation)
        let result = await coordinator.observe(owner: coordinatorOwner)
        try checkActive(generation)
        let observation: DeviceObservation
        switch result {
        case let .available(current): observation = current
        case .unavailable(.unsupported): throw DeviceToolFailure.unsupported
        case .unavailable(.cancelled): throw DeviceToolFailure.stopped
        case let .unavailable(failure):
            // The driver authors fixed stage codes (never raw system text);
            // carrying them forward is what makes "读不了屏" diagnosable.
            throw DeviceToolFailure.observationUnavailable(Self.observationFailureDetail(failure))
        }
        if let deviceID, deviceID != observation.deviceID { throw DeviceToolFailure.wrongDevice }
        if let latest, observation.revision <= latest.observation.revision { throw DeviceToolFailure.staleObservation }

        var assembly = requestBuilder.assemble(
            taskDescription: taskDescription,
            observation: observation,
            modelIdentifier: modelIdentifier,
            includeScreenshot: includeScreenshot,
            userConfirmedSensitiveUpload: redactedScreenContentAuthorized
        )
        if case let .blocked(findings) = assembly {
            let handler = interaction
            let confirmed = await awaitUserDecision {
                await handler.confirmSensitiveUpload(SensitiveUploadPrompt(
                    findings: findings,
                    explanation: "检测到敏感界面元素；这些元素将被排除，且本次不附截图。是否允许发送任务描述及其余未标记界面内容？"
                ))
            }
            try checkActive(generation)
            guard confirmed else { throw DeviceToolFailure.sensitiveUploadDenied }
            let restored = await awaitUserDecision { await handler.resumeAfterApproval(in: observation.foregroundAppID) }
            try checkActive(generation)
            guard restored else { throw DeviceToolFailure.approvalReturnFailed }
            assembly = requestBuilder.assemble(
                taskDescription: taskDescription,
                observation: observation,
                modelIdentifier: modelIdentifier,
                includeScreenshot: includeScreenshot,
                userConfirmedSensitiveUpload: true
            )
        }
        let payload: ModelTaskRequestPayload
        switch assembly {
        case let .ready(ready): payload = ready
        case .invalidModelIdentifier: throw DeviceToolFailure.invalidModelIdentifier
        case .blocked: throw DeviceToolFailure.sensitiveUploadDenied
        }
        try checkActive(generation)
        let prepared = DevicePreparedObservation(observation: observation, payload: payload)
        deviceID = observation.deviceID
        latest = prepared
        verifiedResult = nil
        DeviceToolDiagnostics.record("run=\(generation) capture=completed app=\(observation.foregroundAppID) source=\(observation.source.rawValue) revision=\(observation.revision) elements=\(observation.elements.count) readable=\(observation.elements.filter { !($0.label ?? $0.value ?? "").isEmpty }.count) framed=\(observation.elements.filter { $0.frame != nil }.count)")
        return prepared
    }

    /// Polls for a text condition (appear or disappear) without consuming the
    /// action budget. Each poll reads the coordinator directly; the exported
    /// observation is captured once at the end so the model can act on its
    /// revision immediately.
    private func waitFor(_ parameters: [String: AnyCodable], generation: UUID) async throws -> AgentToolResult {
        guard Set(parameters.keys).isSubset(of: ["text", "gone", "timeoutSeconds"]),
              let text = parameters["text"]?.value as? String,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DeviceToolFailure.invalidArguments
        }
        let gone = parameters["gone"]?.value as? Bool ?? false
        let timeout = min(max(parameters["timeoutSeconds"]?.value as? Double ?? 10, 1), 30)
        let started = Date()
        var matched = false
        while Date().timeIntervalSince(started) < timeout {
            try checkActive(generation)
            let result = await coordinator.observe(owner: coordinatorOwner)
            try checkActive(generation)
            if case .available(let observation) = result {
                let matches = observation.elements.filter { element in
                    !element.isSensitive && Self.matchesText(element, text: text, exact: false)
                }
                if gone ? (!observation.elements.isEmpty && matches.isEmpty) : !matches.isEmpty {
                    matched = true
                    break
                }
            }
            try await Task.sleep(for: .milliseconds(400))
        }
        let prepared = try await capture(generation)
        try checkActive(generation)
        DeviceToolDiagnostics.record("run=\(generation) waitFor=\(matched ? "matched" : "notFound") text=\(text.utf8.count)B gone=\(gone)")
        return Self.result(
            .waitFor,
            code: matched ? "matched" : "notFound",
            goal: matched ? nil : .unconfirmed(reason: gone ? "等待超时，目标文本仍在界面。" : "等待超时，未在界面找到目标文本。"),
            prepared: prepared
        )
    }

    private func act(_ parameters: [String: AnyCodable], generation: UUID) async throws -> AgentToolResult {
        guard Set(parameters.keys).isSubset(of: ["observationRevision", "action", "expectation", "steps"]),
              let requestedRevision = parameters["observationRevision"]?.value as? String,
              let revision = UInt64(requestedRevision),
              String(revision) == requestedRevision else { throw DeviceToolFailure.invalidArguments }
        // Batch form: steps carries up to eight ordered action steps executed
        // in one model round-trip. Every contract below (per-step approval,
        // revision chaining, budget, stop, unknown-delivery terminality) is
        // the single-action contract applied per step; the batch only removes
        // the round-trips, never the guarantees.
        if parameters["steps"] != nil {
            guard parameters["action"] == nil, parameters["expectation"] == nil else { throw DeviceToolFailure.invalidArguments }
            let steps = try Self.parseBatchSteps(parameters["steps"]?.value)
            guard let current = latest, current.observation.revision == revision else { throw DeviceToolFailure.staleObservation }
            return try await actBatch(steps, startingAt: current, generation: generation)
        }
        let plan = try Self.parsePlan(parameters, needsAction: true)
        guard let action = plan.action, Self.valid(action) else { throw DeviceToolFailure.invalidArguments }
        guard coordinator.capabilities.contains(action.requiredCapability) else { throw DeviceToolFailure.unsupported }
        guard let current = latest, current.observation.revision == revision else {
            throw DeviceToolFailure.staleObservation
        }
        guard actionCount < maxActions else { throw DeviceToolFailure.actionBudget }
        verifiedResult = nil
        // Composites resolve against a fresh capture: tapText/goBack need the
        // live screen, and the resolved primitive flows through the ordinary
        // authorization, fingerprint and delivery pipeline unchanged.
        let resolvedAction: Action
        let executionPrepared: DevicePreparedObservation
        switch action.kind {
        case .tapText, .goBack:
            let fresh = try await capture(generation)
            try checkActive(generation)
            guard let resolved = Self.resolve(action, in: fresh.observation) else {
                throw DeviceToolFailure.targetUnavailable
            }
            resolvedAction = resolved
            executionPrepared = fresh
        default:
            resolvedAction = action
            executionPrepared = current
        }
        try Self.requiresVerificationPlan(resolvedAction, in: executionPrepared.observation, expectation: plan.expectation)
        let (prepared, approval) = try await authorized(resolvedAction, using: executionPrepared, generation: generation)
        try checkActive(generation)
        guard latest?.observation.revision == prepared.observation.revision else {
            throw DeviceToolFailure.staleObservation
        }
        let fingerprint = ActionSummarizer.targetFingerprint(for: resolvedAction, in: prepared.observation)
        latest = nil // Consumed even for notSent: a retry always requires a new observation.
        actionCount += 1
        let report: ExecutionReport
        do {
            // Post-action observation belongs here so every exported observation
            // takes the same upload gate. No hidden second planning loop exists.
            report = try await coordinator.execute(
                resolvedAction,
                using: prepared.observation,
                targetFingerprint: fingerprint,
                expectation: nil,
                approval: approval,
                owner: coordinatorOwner
            )
        } catch let error as DeviceError {
            guard generation == runID else { throw DeviceToolFailure.stopped }
            appendStep(resolvedAction, delivery: .notSent, goal: nil)
            return fail(Self.failure(for: error), kind: .act, generation: generation, delivery: .notSent)
        } catch {
            guard generation == runID else { throw DeviceToolFailure.stopped }
            appendStep(resolvedAction, delivery: .unknown, goal: nil)
            return fail(.unknownDelivery, kind: .act, generation: generation, delivery: .unknown)
        }
        guard generation == runID else { throw DeviceToolFailure.stopped }
        DeviceToolDiagnostics.record("run=\(generation) action=\(action.requiredCapability.rawValue) delivery=\(report.receipt.delivery)")
        switch report.receipt.delivery {
        case .unknown:
            appendStep(resolvedAction, delivery: .unknown, goal: nil)
            return fail(.unknownDelivery, kind: .act, generation: generation, delivery: .unknown)
        case .notSent:
            // A refused launch is the system's definitive answer (adapter
            // detail carries the refusal, e.g. an uninstalled bundleID) —
            // grading immediately beats burning the generic notSent retry
            // window on a launch that cannot succeed (real-device Hupu run).
            if case .openApp = resolvedAction.kind, report.receipt.detail?.contains("launch refused") == true {
                appendStep(resolvedAction, delivery: .notSent, goal: nil)
                return fail(.appLaunchRefused, kind: .act, generation: generation, delivery: .notSent)
            }
            consecutiveNotSent += 1
            if consecutiveNotSent >= Self.notSentStopLimit {
                appendStep(resolvedAction, delivery: .notSent, goal: nil)
                return fail(.repeatedNotSent, kind: .act, generation: generation, delivery: .notSent)
            }
            if consecutiveNotSent >= Self.notSentSelfCheckAfter {
                // Self-check instead of an immediate stop: re-observe and hand
                // the model a fresh screen with guidance to change approach.
                // Unknown delivery above stays immediately terminal; only
                // notSent (nothing was delivered, nothing to replay) gets this
                // bounded grace.
                do {
                    let after = try await capture(generation)
                    try checkActive(generation)
                    DeviceToolDiagnostics.record("run=\(generation) notSent self-check revision=\(after.observation.revision)")
                    appendStep(resolvedAction, delivery: .notSent, goal: nil)
                    return Self.result(
                        .act,
                        code: "actionNotSentRetry",
                        delivery: .notSent,
                        goal: .unconfirmed(reason: "动作连续未投出；已自动重新观察。不要重复同一动作，改用其他元素、先等待页面更新或更换方式。"),
                        prepared: after
                    )
                } catch let failure as DeviceToolFailure {
                    appendStep(resolvedAction, delivery: .notSent, goal: nil)
                    return fail(failure, kind: .act, generation: generation, delivery: .notSent)
                }
            }
        case .sent:
            consecutiveNotSent = 0
        }
        do {
            if report.receipt.delivery == .sent {
                // Let the delivered input settle (page push/animation) before
                // the post-action read; capturing mid-animation produced
                // jittered OCR trees and false stale verdicts.
                try await Task.sleep(for: .milliseconds(450))
            }
            let after = try await capture(generation)
            var stallEvent: StallDetector.Event?
            if report.receipt.delivery == .sent {
                stallEvent = recordStall(observation: after.observation, action: resolvedAction)
                if case .saturated = stallEvent {
                    appendStep(resolvedAction, delivery: report.receipt.delivery, goal: nil)
                    return fail(.stallDetected, kind: .act, generation: generation, delivery: report.receipt.delivery)
                }
            }
            let goal: GoalResult
            if report.receipt.delivery == .sent, let expectation = plan.expectation {
                // The authorized pre-action observation is the L3 diff baseline:
                // "gained" means present after the action and absent before it.
                let baseline = StructuredObservationVerifier.signatureSet(of: prepared.observation)
                lastActBaselineSignatures = baseline
                goal = verify(expectation, using: after, baseline: baseline)
            } else {
                goal = .unconfirmed(reason: "投递状态不能证明目标达成；需要独立验证。")
            }
            appendStep(resolvedAction, delivery: report.receipt.delivery, goal: goal)
            if case .escalate(level: 3)? = stallEvent {
                return Self.result(.act, code: "stallRescueRequested", delivery: report.receipt.delivery, goal: .unconfirmed(reason: Self.stallRescue), prepared: after, isError: true)
            }
            return Self.result(.act, code: "actionResult", delivery: report.receipt.delivery, goal: goal, prepared: after, extra: Self.mergedExtra(Self.stallExtra(stallEvent), recoveryExtra(for: after.observation)))
        } catch let failure as DeviceToolFailure {
            appendStep(resolvedAction, delivery: report.receipt.delivery, goal: nil)
            return fail(failure, kind: .act, generation: generation, delivery: report.receipt.delivery)
        }
    }

    private static func parseBatchSteps(_ raw: Any?) throws -> [ModelPlanStep] {
        let items: [Any]
        switch raw {
        case let array as [AnyCodable]: items = array.map { $0.value }
        case let array as [Any]: items = array
        default: throw DeviceToolFailure.invalidArguments
        }
        guard (1...8).contains(items.count) else { throw DeviceToolFailure.invalidArguments }
        return try items.map { item in
            guard let dict = item as? [String: Any],
                  Set(dict.keys).isSubset(of: ["action", "expectation"]) else {
                throw DeviceToolFailure.invalidArguments
            }
            var parameters: [String: AnyCodable] = [:]
            for (key, value) in dict { parameters[key] = AnyCodable(value) }
            return try Self.parsePlan(parameters, needsAction: true)
        }
    }

    private static func batchExtra(executed: Int, failedStep: Int?) -> [String: Any] {
        var extra: [String: Any] = ["executed": executed]
        if let failedStep { extra["failedStep"] = failedStep }
        return extra
    }

    private static func batchResult(
        code: String,
        executed: Int,
        failedStep: Int?,
        delivery: Delivery?,
        goal: GoalResult?,
        prepared: DevicePreparedObservation?,
        isError: Bool,
        extra: [String: Any]? = nil
    ) -> AgentToolResult {
        Self.result(
            .act,
            code: code,
            delivery: delivery,
            goal: goal,
            prepared: prepared,
            terminate: false,
            isError: isError,
            extra: Self.mergedExtra(batchExtra(executed: executed, failedStep: failedStep), extra)
        )
    }

    private func actBatch(
        _ steps: [ModelPlanStep],
        startingAt current: DevicePreparedObservation,
        generation: UUID
    ) async throws -> AgentToolResult {
        // Pre-validate every step before delivering anything: a malformed or
        // unsupported later step must not leave earlier steps already executed.
        for step in steps {
            guard let action = step.action, Self.valid(action) else { throw DeviceToolFailure.invalidArguments }
            guard coordinator.capabilities.contains(action.requiredCapability) else { throw DeviceToolFailure.unsupported }
            try Self.requiresVerificationPlan(action, in: current.observation, expectation: step.expectation)
        }
        verifiedResult = nil
        var executed = 0
        var current = current
        var lastGoal: GoalResult?
        var lastDelivery: Delivery?
        for (index, step) in steps.enumerated() {
            try checkActive(generation)
            guard actionCount < maxActions else {
                return fail(.actionBudget, kind: .act, generation: generation, delivery: lastDelivery, extra: Self.batchExtra(executed: executed, failedStep: index + 1))
            }
            guard let action = step.action else { throw DeviceToolFailure.invalidArguments }
            // Composites resolve against a fresh capture: tapText/goBack need
            // the live screen, and the resolved primitive flows through the
            // ordinary authorization, fingerprint and delivery pipeline.
            let resolvedAction: Action
            let executionPrepared: DevicePreparedObservation
            switch action.kind {
            case .tapText, .goBack:
                let fresh = try await capture(generation)
                try checkActive(generation)
                guard let resolved = Self.resolve(action, in: fresh.observation) else {
                    return fail(.targetUnavailable, kind: .act, generation: generation, delivery: lastDelivery, extra: Self.batchExtra(executed: executed, failedStep: index + 1))
                }
                resolvedAction = resolved
                executionPrepared = fresh
            default:
                resolvedAction = action
                executionPrepared = current
            }
            // The gate re-runs after resolution: pre-validation sees tapText
            // (label unknown), but the resolved primitive may be irreversible.
            // Inside the loop the refusal becomes a partial report (executed
            // count preserved) instead of a bare throw.
            do {
                try Self.requiresVerificationPlan(resolvedAction, in: executionPrepared.observation, expectation: step.expectation)
            } catch let failure as DeviceToolFailure {
                return fail(failure, kind: .act, generation: generation, delivery: lastDelivery, extra: Self.batchExtra(executed: executed, failedStep: index + 1))
            }
            let (prepared, approval): (DevicePreparedObservation, Approval?)
            do {
                (prepared, approval) = try await authorized(resolvedAction, using: executionPrepared, generation: generation)
                try checkActive(generation)
                guard latest?.observation.revision == prepared.observation.revision else {
                    throw DeviceToolFailure.staleObservation
                }
            } catch let failure as DeviceToolFailure {
                // Policy/approval failures and stops mid-batch keep the partial
                // report so the model and history know how far the batch went.
                return fail(failure, kind: .act, generation: generation, delivery: nil, extra: Self.batchExtra(executed: executed, failedStep: index + 1))
            }
            let fingerprint = ActionSummarizer.targetFingerprint(for: resolvedAction, in: prepared.observation)
            latest = nil // Consumed even for notSent: a retry always requires a new observation.
            actionCount += 1
            let report: ExecutionReport
            do {
                report = try await coordinator.execute(
                    resolvedAction,
                    using: prepared.observation,
                    targetFingerprint: fingerprint,
                    expectation: nil,
                    approval: approval,
                    owner: coordinatorOwner
                )
            } catch let error as DeviceError {
                guard generation == runID else { throw DeviceToolFailure.stopped }
                appendStep(resolvedAction, delivery: .notSent, goal: nil)
                return fail(Self.failure(for: error), kind: .act, generation: generation, delivery: .notSent, extra: Self.batchExtra(executed: executed, failedStep: index + 1))
            } catch {
                guard generation == runID else { throw DeviceToolFailure.stopped }
                appendStep(resolvedAction, delivery: .unknown, goal: nil)
                return fail(.unknownDelivery, kind: .act, generation: generation, delivery: .unknown, extra: Self.batchExtra(executed: executed, failedStep: index + 1))
            }
            guard generation == runID else { throw DeviceToolFailure.stopped }
            DeviceToolDiagnostics.record("run=\(generation) batchStep=\(index + 1)/\(steps.count) action=\(action.requiredCapability.rawValue) delivery=\(report.receipt.delivery)")
            switch report.receipt.delivery {
            case .unknown:
                appendStep(resolvedAction, delivery: .unknown, goal: nil)
                return fail(.unknownDelivery, kind: .act, generation: generation, delivery: .unknown, extra: Self.batchExtra(executed: executed, failedStep: index + 1))
            case .notSent:
                consecutiveNotSent += 1
                appendStep(resolvedAction, delivery: .notSent, goal: nil)
                if case .openApp = resolvedAction.kind, report.receipt.detail?.contains("launch refused") == true {
                    return fail(.appLaunchRefused, kind: .act, generation: generation, delivery: .notSent, extra: Self.batchExtra(executed: executed, failedStep: index + 1))
                }
                if consecutiveNotSent >= Self.notSentStopLimit {
                    return fail(.repeatedNotSent, kind: .act, generation: generation, delivery: .notSent, extra: Self.batchExtra(executed: executed, failedStep: index + 1))
                }
                do {
                    // Abandon the batch on a fresh observation: the model must
                    // re-approach from the current screen, never replay the
                    // remaining steps blindly.
                    let after = try await capture(generation)
                    try checkActive(generation)
                    if consecutiveNotSent >= Self.notSentSelfCheckAfter {
                        return Self.batchResult(
                            code: "actionNotSentRetry",
                            executed: executed, failedStep: index + 1,
                            delivery: .notSent,
                            goal: .unconfirmed(reason: "动作连续未投出；已自动重新观察。不要重复同一动作，改用其他元素、先等待页面更新或更换方式。"),
                            prepared: after,
                            isError: true
                        )
                    }
                    return Self.batchResult(
                        code: "actionBatchPartial",
                        executed: executed, failedStep: index + 1,
                        delivery: .notSent,
                        goal: .unconfirmed(reason: "动作未投出，批次中止；请基于最新观察决定后续步骤。"),
                        prepared: after,
                        isError: true
                    )
                } catch {
                    return Self.batchResult(
                        code: consecutiveNotSent >= Self.notSentSelfCheckAfter ? "actionNotSentRetry" : "actionBatchPartial",
                        executed: executed, failedStep: index + 1,
                        delivery: .notSent,
                        goal: .unconfirmed(reason: "动作未投出，批次中止。"),
                        prepared: nil,
                        isError: true
                    )
                }
            case .sent:
                consecutiveNotSent = 0
            }
            do {
                // Let the delivered input settle (page push/animation) before
                // the post-step read, matching the single-action pipeline.
                try await Task.sleep(for: .milliseconds(450))
                let after = try await capture(generation)
                let stallEvent = recordStall(observation: after.observation, action: resolvedAction)
                if case .saturated = stallEvent {
                    appendStep(resolvedAction, delivery: .sent, goal: nil)
                    return fail(.stallDetected, kind: .act, generation: generation, delivery: .sent, extra: Self.batchExtra(executed: executed, failedStep: index + 1))
                }
                let goal: GoalResult
                if let expectation = step.expectation {
                    // Per-step pre-action baseline, same binding as the
                    // single-action pipeline.
                    let baseline = StructuredObservationVerifier.signatureSet(of: prepared.observation)
                    lastActBaselineSignatures = baseline
                    goal = verify(expectation, using: after, baseline: baseline)
                } else {
                    goal = .unconfirmed(reason: "投递状态不能证明目标达成；需要独立验证。")
                }
                appendStep(resolvedAction, delivery: .sent, goal: goal)
                if case .escalate(level: 3)? = stallEvent {
                    return Self.batchResult(code: "stallRescueRequested", executed: executed, failedStep: index + 1, delivery: .sent, goal: .unconfirmed(reason: Self.stallRescue), prepared: after, isError: true)
                }
                if case .achieved = goal {} else if step.expectation != nil {
                    // A failed light assertion stops the batch: recoverable for
                    // the model, distinct from notSent — this step WAS delivered.
                    return Self.batchResult(
                        code: "expectationFailed",
                        executed: executed, failedStep: index + 1,
                        delivery: .sent,
                        goal: goal,
                        prepared: after,
                        isError: true
                    )
                }
                executed += 1
                current = after
                lastGoal = goal
                lastDelivery = .sent
            } catch let failure as DeviceToolFailure {
                appendStep(resolvedAction, delivery: .sent, goal: nil)
                return fail(failure, kind: .act, generation: generation, delivery: .sent, extra: Self.batchExtra(executed: executed, failedStep: index + 1))
            }
        }
        return Self.batchResult(
            code: "actionBatchResult",
            executed: executed, failedStep: nil,
            delivery: lastDelivery,
            goal: lastGoal ?? .unconfirmed(reason: "批次已完成；最终状态需要独立验证。"),
            prepared: current,
            isError: false,
            extra: recoveryExtra(for: current.observation)
        )
    }

    private func authorized(
        _ action: Action,
        using initial: DevicePreparedObservation,
        generation: UUID
    ) async throws -> (DevicePreparedObservation, Approval?) {
        try validateTarget(action, in: initial)
        switch authorizer.decision(for: action, using: initial.observation) {
        case .deny: throw DeviceToolFailure.policyDenied
        case .allow: return (initial, nil)
        case .requireApproval:
            var targetClass = "nonElementAction"
            if case let .tap(identifier) = action.kind, let target = initial.observation.elements.first(where: { $0.identifier == identifier }) {
                targetClass = target.isSensitive ? "sensitive" : ((target.label ?? target.value ?? "").isEmpty ? "unlabelled" : "consequentialLabel")
            }
            DeviceToolDiagnostics.record("run=\(generation) authorization=required capability=\(action.requiredCapability.rawValue) targetClass=\(targetClass)")
        }
        var candidate = initial
        for _ in 0..<maxApprovalAttempts {
            try checkActive(generation)
            try validateTarget(action, in: candidate)
            if case .deny = authorizer.decision(for: action, using: candidate.observation) {
                throw DeviceToolFailure.policyDenied
            }
            let fingerprint = ActionSummarizer.targetFingerprint(for: action, in: candidate.observation)
            let binding = DeviceTargetBinding(action: action, observation: candidate.observation)
            let approval = Approval(action: action, observation: candidate.observation, targetFingerprint: fingerprint)
            let handler = interaction
            let prompt = ApprovalPrompt(
                actionSummary: ActionSummarizer.summary(for: action),
                targetAppID: candidate.observation.foregroundAppID,
                targetSummary: ActionSummarizer.targetDisplay(for: action, in: candidate.observation)
            )
            let accepted = await awaitUserDecision { await handler.decide(prompt) }
            try checkActive(generation)
            guard accepted else { throw DeviceToolFailure.approvalDenied }
            let targetAppID = candidate.observation.foregroundAppID
            let restored = await awaitUserDecision { await handler.resumeAfterApproval(in: targetAppID) }
            try checkActive(generation)
            guard restored else { throw DeviceToolFailure.approvalReturnFailed }

            // Every approval, including reapproval, must be followed by another
            // observation. Never mint a new Approval for an unapproved snapshot.
            let fresh = try await capture(generation)
            guard fresh.observation.deviceID == candidate.observation.deviceID else {
                throw DeviceToolFailure.wrongDevice
            }
            guard fresh.observation.revision > candidate.observation.revision else {
                throw DeviceToolFailure.staleObservation
            }
            try validateTarget(action, in: fresh)
            if case .deny = authorizer.decision(for: action, using: fresh.observation) {
                throw DeviceToolFailure.policyDenied
            }
            let currentFingerprint = ActionSummarizer.targetFingerprint(for: action, in: fresh.observation)
            if binding == DeviceTargetBinding(action: action, observation: fresh.observation),
               approval.permits(action: action, observation: fresh.observation, targetFingerprint: currentFingerprint) {
                return (fresh, approval)
            }
            candidate = fresh
        }
        throw DeviceToolFailure.approvalBudget
    }

    private func validateTarget(_ action: Action, in prepared: DevicePreparedObservation) throws {
        let elementID: String
        switch action.kind {
        case let .tap(identifier), let .enterText(identifier, _): elementID = identifier
        default: return
        }
        let matches = prepared.observation.elements.filter { $0.identifier == elementID }
        guard matches.count == 1,
              prepared.payload.screenElements.contains(where: { $0.identifier == elementID }) else {
            throw DeviceToolFailure.targetUnavailable
        }
        if case .enterText = action.kind, matches[0].focusState != .focused {
            throw DeviceToolFailure.focusNotConfirmed
        }
    }

    private func verify(
        _ expectation: GoalExpectation,
        using prepared: DevicePreparedObservation,
        baseline: Set<String>?
    ) -> GoalResult {
        // Hidden sensitive elements cannot become a value-guessing oracle.
        let allowedIDs = Set(prepared.payload.screenElements.map(\.identifier))
        let raw = prepared.observation
        let allowed = DeviceObservation(
            deviceID: raw.deviceID,
            foregroundAppID: raw.foregroundAppID,
            revision: raw.revision,
            source: raw.source,
            elements: raw.elements.filter { allowedIDs.contains($0.identifier) }
        )
        let result = verifier.verify(expectation, against: .available(allowed), baselineSignatureSet: baseline)
        // Fixed codes and booleans only: never log app/element identifiers or
        // the screen labels, values, description, or expected text.
        let conditionKind: String
        let expectedAppID: String
        let element: ObservedElement?
        let expectedValue: String?
        switch expectation.condition {
        case let .foregroundAppIs(appID):
            conditionKind = "foregroundAppIs"
            expectedAppID = appID
            element = nil
            expectedValue = nil
        case let .elementIsVisible(appID, elementID):
            conditionKind = "elementIsVisible"
            expectedAppID = appID
            element = allowed.elements.first { $0.identifier == elementID }
            expectedValue = nil
        case let .elementValueEquals(appID, elementID, value):
            conditionKind = "elementValueEquals"
            expectedAppID = appID
            element = allowed.elements.first { $0.identifier == elementID }
            expectedValue = value
        case let .elementSignatureGained(appID, signature):
            conditionKind = "elementSignatureGained"
            expectedAppID = appID
            element = allowed.elements.first { element in
                [element.label, element.value].compactMap { $0?.lowercased() }.contains { $0.contains(signature.lowercased()) }
            }
            expectedValue = nil
        }
        let appMatch = allowed.foregroundAppID == expectedAppID
        let elementExists = conditionKind == "foregroundAppIs" ? "na" : String(element != nil)
        let visible: String
        switch element?.visibility {
        case .visible?: visible = "true"
        case .notVisible?: visible = "false"
        case .unknown?: visible = "unknown"
        case nil: visible = "na"
        }
        let valuePresent = expectedValue == nil ? "na" : String(element?.value != nil)
        let valueMatches: String
        if let expectedValue, let value = element?.value {
            valueMatches = String(value == expectedValue)
        } else {
            valueMatches = "na"
        }
        let baselineKnown = conditionKind == "elementSignatureGained" ? String(baseline != nil) : "na"
        DeviceToolDiagnostics.record("run=\(runID) verify condition=\(conditionKind) level=\(expectation.verificationLevel) appMatch=\(appMatch) elementExists=\(elementExists) visible=\(visible) valuePresent=\(valuePresent) valueMatches=\(valueMatches) baselineKnown=\(baselineKnown) rawVerification=\(Self.goalTag(result))")
        return Self.sanitizedGoal(result, appMatch: appMatch)
    }

    private func appendStep(_ action: Action, delivery: Delivery, goal: GoalResult?) {
        steps.append(TaskStepRecord(
            index: steps.count + 1,
            actionSummary: ActionSummarizer.historySummary(for: action),
            deliverySummary: DeliverySummarizer.summary(for: delivery),
            outcomeSummary: Self.goalSummary(goal)
        ))
    }

    private func fail(
        _ failure: DeviceToolFailure,
        kind: DeviceToolOperation,
        generation: UUID,
        delivery: Delivery? = nil,
        extra: [String: Any]? = nil
    ) -> AgentToolResult {
        DeviceToolDiagnostics.record("run=\(generation) tool=\(kind.rawValue) failed=\(failure.code)")
        // A stale observation is recoverable: the model may observe again and
        // act on the new revision. Malformed tool arguments are recoverable
        // with corrected arguments (bounded by the tool-call budget). Unknown
        // delivery and the other terminal failures stay final so a delivered
        // input is never replayed.
        // targetUnavailable (e.g. tapText found no unique match) is also
        // recoverable: the model may wait for the page or scroll and retry.
        let recoverable = failure == .staleObservation || failure == .invalidArguments
            || failure == .targetUnavailable || failure == .needsVerificationPlan
        if generation == runID, !recoverable {
            // Unknown delivery takes precedence over a concurrent stop: neither a
            // late receipt nor finish(.completed) can permit replay in this run.
            if terminalStatus == nil || failure == .unknownDelivery {
                terminalStatus = failure.status
                terminalCode = failure.code
            }
            latest = nil
            verifiedResult = nil
        }
        return Self.result(
            kind,
            code: failure.code,
            delivery: delivery,
            goal: .unconfirmed(reason: failure.summary),
            terminate: !recoverable,
            isError: true,
            extra: extra
        )
    }

    private static func observationFailureDetail(_ failure: ObservationFailure) -> String {
        switch failure {
        case let .failed(_, reason): return reason
        case let .empty(source): return "empty \(source.rawValue)"
        case .cancelled, .unsupported: return "unavailable"
        }
    }

    private static func failure(for error: DeviceError) -> DeviceToolFailure {
        switch error {
        case .unsupported: .unsupported
        case .staleObservation, .wrongForegroundApp: .staleObservation
        case .focusNotConfirmed: .focusNotConfirmed
        case .unauthorized: .policyDenied
        case .approvalRequired: .approvalDenied
        case .busy: .busy
        case .stopped: .stopped
        case .invalidAction: .invalidArguments
        case let .unavailable(detail): .observationUnavailable(detail)
        }
    }

    private static func parsePlan(_ parameters: [String: AnyCodable], needsAction: Bool) throws -> ModelPlanStep {
        var root: [String: Any] = ["taskComplete": !needsAction]
        if needsAction {
            guard let action = parameters["action"]?.value as? [String: Any] else {
                throw DeviceToolFailure.invalidArguments
            }
            root["action"] = action
        }
        if let expectation = parameters["expectation"]?.value, !(expectation is NSNull) {
            root["expectation"] = expectation
        }
        do {
            return try ModelPlanParser().parse(JSONSerialization.data(withJSONObject: root))
        } catch {
            throw DeviceToolFailure.invalidArguments
        }
    }

    private static func valid(_ action: Action) -> Bool {
        guard action.validationError == nil else { return false }
        switch action.kind {
        case let .openApp(bundleID): return !bundleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case let .tap(elementID): return !elementID.isEmpty
        case let .tapCoordinate(x, y): return point(x) && point(y)
        case let .tapText(text, _): return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .goBack: return true
        case let .enterText(elementID, _): return !elementID.isEmpty
        case let .pressKey(key): return !key.isEmpty
        case let .scroll(_, amount): return amount.isFinite && (0...1).contains(amount)
        case let .swipe(from, to):
            return [from, to].allSatisfy { point($0.x) && point($0.y) && point($0.width) && point($0.height) }
        }
    }

    /// Text matching shared by tapText and device_wait_for: case-insensitive,
    /// trimmed, label or value; exact equality or substring.
    static func matchesText(_ element: ObservedElement, text: String, exact: Bool) -> Bool {
        let needle = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return false }
        let haystacks = [element.label, element.value]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        return haystacks.contains { exact ? $0 == needle : $0.contains(needle) }
    }

    /// Resolves composite actions against the live observation into primitive
    /// actions that flow through the ordinary authorization and delivery
    /// pipeline. Returns nil when the screen cannot uniquely resolve them.
    private static func resolve(_ action: Action, in observation: DeviceObservation) -> Action? {
        switch action.kind {
        case let .tapText(text, exact):
            let matches = observation.elements.filter { element in
                !element.isSensitive && matchesText(element, text: text, exact: exact)
            }
            guard matches.count == 1, let target = matches.first else { return nil }
            return Action(kind: .tap(elementID: target.identifier))
        case .goBack:
            let back = observation.elements.filter { element in
                guard !element.isSensitive else { return false }
                let label = (element.label ?? element.value ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return ["back", "返回", "上一页", "上一頁"].contains(label)
            }
            if back.count == 1, let target = back.first {
                return Action(kind: .tap(elementID: target.identifier))
            }
            // Left-edge swipe fallback: the system back gesture. Anchored to
            // the root frame so the coordinates follow the real screen.
            guard let root = observation.elements.first, let frame = root.frame else { return nil }
            let midY = frame.y + frame.height / 2
            let from = ElementFrame(x: frame.x + 1, y: midY - 40, width: 8, height: 80)
            let to = ElementFrame(x: frame.x + frame.width * 0.8, y: midY - 40, width: 8, height: 80)
            return Action(kind: .swipe(from: from, to: to))
        default:
            return nil
        }
    }

    private static func point(_ value: Double) -> Bool { value.isFinite && (0...1_000_000).contains(value) }

    private static func sanitizedGoal(_ result: GoalResult, appMatch: Bool) -> GoalResult {
        switch result {
        case .achieved: .achieved
        case .notAchieved where !appMatch:
            .notAchieved(reason: "验证 appID 与当前观察不匹配。请使用最新观察返回的 foregroundAppID 原值（包括 pid- 前缀）重新核对，不要用 bundleID 替代；只有 openApp 的 bundleID 参数使用应用 bundleID。")
        case .notAchieved: .notAchieved(reason: "当前观察表明验证条件未达成。")
        case .unconfirmed: .unconfirmed(reason: "当前观察不足以确认验证条件。")
        }
    }

    private static func sanitizedFinishStatus(_ status: TaskFinishStatus, verified: GoalResult?) -> TaskFinishStatus {
        switch status {
        case .completed:
            verified == .achieved ? .completed : .unconfirmed(reason: "尚无独立的最终目标验证，不能确认设备任务完成。")
        case .notAchieved: .notAchieved(reason: "设备任务目标未达成。")
        case .unconfirmed: .unconfirmed(reason: "无法确认设备任务结果。")
        case .rejected: .rejected(reason: "设备任务未获授权或确认。")
        case .stopped: .stopped(reason: "设备任务已停止；不再提交新的输入。")
        case .budgetExhausted: .budgetExhausted(reason: "设备任务运行预算已耗尽。")
        }
    }

    private static func goalSummary(_ result: GoalResult?) -> String {
        switch result {
        case .achieved?: "目标条件已达成"
        case .notAchieved?: "目标未达成"
        case .unconfirmed?, nil: "无法确认目标结果"
        }
    }

    private static func goalTag(_ result: GoalResult) -> String {
        switch result {
        case .achieved: "achieved"
        case .notAchieved: "notAchieved"
        case .unconfirmed: "unconfirmed"
        }
    }

    private static func deliveryTag(_ delivery: Delivery) -> String {
        switch delivery {
        case .notSent: "notSent"
        case .sent: "sent"
        case .unknown: "unknown"
        }
    }

    private static func result(
        _ kind: DeviceToolOperation,
        code: String,
        delivery: Delivery? = nil,
        goal: GoalResult? = nil,
        prepared: DevicePreparedObservation? = nil,
        terminate: Bool = false,
        isError: Bool = false,
        extra: [String: Any]? = nil
    ) -> AgentToolResult {
        var body: [String: Any] = ["tool": kind.rawValue, "status": code, "terminate": terminate]
        var metadata = body
        if let delivery {
            body["delivery"] = deliveryTag(delivery)
            metadata["delivery"] = deliveryTag(delivery)
        }
        if let goal {
            var details = ["status": goalTag(goal), "summary": goalSummary(goal)]
            switch goal {
            case .achieved: break
            case let .notAchieved(reason), let .unconfirmed(reason): details["reason"] = reason
            }
            body["goalResult"] = details
            metadata["goalResult"] = goalTag(goal)
        }
        if let prepared {
            body["observation"] = exportedObservation(prepared)
            metadata["observationRevision"] = String(prepared.observation.revision)
        }
        if let extra {
            for (key, value) in extra {
                body[key] = value
                metadata[key] = value
            }
        }
        let data = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        let text = data.flatMap { String(data: $0, encoding: .utf8) } ?? "{\"status\":\"resultUnavailable\"}"
        var content: [ContentBlock] = [.text(TextContent(text: text))]
        if let screenshot = prepared?.payload.screenshotPNGData {
            content.append(.image(ImageContent(data: screenshot.base64EncodedString(), mimeType: "image/png")))
        }
        return AgentToolResult(
            content: content,
            terminate: terminate,
            structuredContent: AnyCodable(metadata),
            isError: isError
        )
    }

    private static func exportedObservation(_ prepared: DevicePreparedObservation) -> [String: Any] {
        let observation = prepared.observation
        let elements: [[String: Any]] = prepared.payload.screenElements.compactMap { element in
            // Empty structural containers do not help the model select a target.
            // Keep the full trusted snapshot in memory for execution checks.
            guard !(element.label ?? "").isEmpty || !(element.value ?? "").isEmpty
                || observation.elements.first(where: { $0.identifier == element.identifier })?.focusState == .focused else { return nil }
            var result: [String: Any] = ["identifier": element.identifier]
            if let label = element.label { result["label"] = label }
            if let value = element.value { result["value"] = value }
            if let original = observation.elements.first(where: { $0.identifier == element.identifier }) {
                switch original.focusState {
                case .focused: result["focus"] = "focused"
                case .notFocused: result["focus"] = "notFocused"
                case .unknown: break
                }
                switch original.visibility {
                case .visible: result["visibility"] = "visible"
                case .notVisible: result["visibility"] = "notVisible"
                case .unknown: break
                }
                if let frame = original.frame, [frame.x, frame.y, frame.width, frame.height].allSatisfy(\.isFinite) {
                    result["frame"] = ["x": frame.x, "y": frame.y, "width": frame.width, "height": frame.height]
                }
            }
            return result
        }
        return [
            "deviceID": observation.deviceID,
            "foregroundAppID": observation.foregroundAppID,
            // String preserves all UInt64 revisions through JSON/JavaScript clients.
            "revision": String(observation.revision),
            "source": observation.source.rawValue,
            "omittedElementCount": observation.elements.count - elements.count,
            "elements": elements
        ]
    }

    private static let actionVariants: [(capability: DeviceCapability, kind: String, shape: String)] = [
        (.openApp, "openApp", "{\"kind\":\"openApp\",\"bundleID\":\"…\"}"),
        (.tap, "tap", "{\"kind\":\"tap\",\"elementID\":\"…\"}"),
        (.tap, "tapText", "{\"kind\":\"tapText\",\"text\":\"…\",\"exact\":false}"),
        (.tap, "goBack", "{\"kind\":\"goBack\"}"),
        (.tap, "tapCoordinate", "{\"kind\":\"tapCoordinate\",\"x\":<screen points>,\"y\":<screen points>}"),
        (.textInput, "enterText", "{\"kind\":\"enterText\",\"elementID\":\"…\",\"text\":\"…\"}"),
        (.keyPress, "pressKey", "{\"kind\":\"pressKey\",\"key\":\"…\"}"),
        (.scroll, "scroll", "{\"kind\":\"scroll\",\"direction\":\"up\"|\"down\"|\"left\"|\"right\",\"amount\":0-1}"),
        (.swipe, "swipe", "{\"kind\":\"swipe\",\"from\":{\"x\":…,\"y\":…,\"width\":…,\"height\":…},\"to\":{…}}")
    ]

    private static func parameters(for kind: DeviceToolOperation, capabilities: Set<DeviceCapability>) -> [String: AnyCodable] {
        // Variant shapes are described here; ModelPlanParser validates their
        // exact fields at execution time before any device input is submitted.
        let expectationDescription = "Verification condition object: {\"description\": \"what to verify\", \"condition\": one of "
            + "{\"type\": \"foregroundAppIs\", \"appID\": \"…\"} | "
            + "{\"type\": \"elementIsVisible\", \"appID\": \"…\", \"elementID\": \"…\"} | "
            + "{\"type\": \"elementValueEquals\", \"appID\": \"…\", \"elementID\": \"…\", \"expectedValue\": \"…\"} | "
            + "{\"type\": \"elementSignatureGained\", \"appID\": \"…\", \"signature\": \"…\"}}. elementSignatureGained is L3 effect evidence: a non-empty label/value text must appear after this action and be absent from its pre-action observation. Without a comparable baseline the result is unconfirmed. Use only these exact type strings. Copy appID exactly from the latest observation's foregroundAppID, including pid- identifiers; never substitute the target bundleID. Only openApp.bundleID uses a bundleID. Use observed page elements to verify the intended content; matching the foreground identifier alone does not establish page content."
        let variants = actionVariants.filter { capabilities.contains($0.capability) }
        let actionDescription = "Exactly one supported action object: " + variants.map(\.shape).joined(separator: " | ")
            + ". observationRevision is the decimal string of the latest device tool observation."
        let rectangle = object(["x": ["type": "number"], "y": ["type": "number"], "width": ["type": "number"], "height": ["type": "number"]], required: ["x", "y", "width", "height"])
        var actionSchema = object([
            "kind": ["type": "string", "enum": variants.map(\.kind)],
            "bundleID": ["type": "string", "description": "Target application's bundleID for openApp only; verification appID must instead copy the observed foregroundAppID."], "elementID": ["type": "string"],
            "x": ["type": "number"], "y": ["type": "number"],
            "text": ["type": "string"], "key": ["type": "string"],
            "direction": ["type": "string", "enum": ["up", "down", "left", "right"]],
            "amount": ["type": "number", "exclusiveMinimum": 0, "maximum": 1],
            "from": rectangle, "to": rectangle
        ], required: ["kind"])
        actionSchema["description"] = actionDescription + " Include only the fields belonging to the selected kind."
        let condition = object([
            "type": ["type": "string", "enum": ["foregroundAppIs", "elementIsVisible", "elementValueEquals", "elementSignatureGained"]],
            "appID": ["type": "string", "description": "Copy the latest observation's foregroundAppID exactly, including pid- identifiers. Do not substitute the openApp bundleID."], "elementID": ["type": "string"], "expectedValue": ["type": "string"],
            "signature": ["type": "string", "minLength": 1, "description": "For elementSignatureGained: new label/value text proving the intended effect, absent before the action."]
        ], required: ["type", "appID"])
        var expectationSchema = object(["description": ["type": "string"], "condition": condition], required: ["description", "condition"])
        expectationSchema["description"] = expectationDescription
        let schema: [String: Any]
        switch kind {
        case .observe: schema = object([:], required: [])
        case .verify: schema = object(["expectation": expectationSchema], required: ["expectation"])
        case .act:
            schema = object([
                "observationRevision": ["type": "string", "description": "Copy the exact revision from the latest device tool observation; call device_observe first."],
                "action": actionSchema,
                "expectation": expectationSchema,
                "steps": ["type": "array", "minItems": 1, "maxItems": 8, "description": "Batch form: 1-8 ordered steps, each {\"action\": <action object>, \"expectation\": <optional expectation>}. Use instead of action/expectation to run several actions in one round-trip; a failed expectation or undelivered step stops the batch with executed/failedStep in the result. Either action or steps must be present, never both.", "items": object([
                    "action": actionSchema,
                    "expectation": expectationSchema
                ], required: ["action"])]
            ], required: ["observationRevision"])
        case .waitFor:
            schema = object([
                "text": ["type": "string", "description": "Visible text to poll for (label or value match)."],
                "gone": ["type": "boolean", "description": "true waits for the text to disappear."],
                "timeoutSeconds": ["type": "number", "description": "1-30, default 10."]
            ], required: ["text"])
        case .memorySave:
            schema = object([
                "kind": ["type": "string", "enum": ["preference", "template", "environment"], "description": "preference = stated habit, template = reusable task shape, environment = device fact."],
                "content": ["type": "string", "description": "The durable fact, plain prose, no secrets."]
            ], required: ["kind", "content"])
        case .memoryRecall:
            schema = object([:], required: [])
        }
        return schema.mapValues { AnyCodable($0) }
    }

    private static func object(_ properties: [String: Any], required: [String]) -> [String: Any] {
        ["type": "object", "properties": properties, "required": required, "additionalProperties": false]
    }
}

private enum DeviceToolOperation: String, CaseIterable, Sendable {
    case observe = "device_observe"
    case act = "device_act"
    case verify = "device_verify"
    case waitFor = "device_wait_for"
    case memorySave = "memory_save"
    case memoryRecall = "memory_recall"

    var label: String {
        switch self {
        case .observe: "观察设备"
        case .act: "操作设备"
        case .verify: "验证设备任务目标"
        case .waitFor: "等待界面文本"
        case .memorySave: "保存长期记忆"
        case .memoryRecall: "查询长期记忆"
        }
    }

    var toolDescription: String {
        switch self {
        case .observe:
            "Get a fresh device observation. Call this FIRST before any device action, including openApp. Revisions are decimal strings. Empty structural nodes may be omitted; absent focus or visibility means unknown. Historical observations cannot authorize input."
        case .act:
            "Propose exactly one structured action using the latest observationRevision. tapText matches visible text (label/value) and taps it; goBack taps a back button or performs the left-edge swipe. Host policy controls approval. Returns delivery separately from the optional postcondition result and a fresh observation. Never replay unknown delivery."
        case .verify:
            "Independently check the task's final goal against a fresh observation. Copy expectation.condition.appID exactly from the latest observation's foregroundAppID, including pid- identifiers; do not substitute a bundleID. Only openApp.bundleID uses a bundleID. Verify the intended page using observed elements. Use only for the final task goal; achieved terminates this run. Missing evidence stays unconfirmed."
        case .waitFor:
            "Poll the screen until the given text appears (or disappears with gone=true), bounded by timeoutSeconds (1-30, default 10). Use it while a page loads instead of tapping blind. Returns a fresh observation revision usable for device_act; on timeout returns notFound with a fresh observation."
        case .memorySave:
            "Save one durable fact about the user for future sessions (kind: preference for stated habits, template for reusable task shapes, environment for device facts). Plain prose only. Passwords, verification codes and credentials are refused — never store them. The user can view and delete memories in settings."
        case .memoryRecall:
            "Read the durable memory saved on this device (preferences, templates, environment facts). Call it when the user asks about their own preferences, habits or past-task memory, or before acting when such memory would change the approach. Takes no parameters; returns the current memory block or an empty-memory notice."
        }
    }
}

private struct DevicePreparedObservation: Sendable {
    let observation: DeviceObservation
    let payload: ModelTaskRequestPayload
}

/// The core summarizer is retained for coordinator approval fingerprints. This
/// additional binding detects app, focus, geometry and screen-context changes
/// that its concise human-readable fingerprint intentionally does not encode.
private struct DeviceTargetBinding: Equatable, Sendable {
    let action: Action
    let deviceID: String
    let appID: String
    let source: ObservationSource
    let fingerprint: String
    let elements: [ObservedElement]

    init(action: Action, observation: DeviceObservation) {
        self.action = action
        deviceID = observation.deviceID
        appID = observation.foregroundAppID
        source = observation.source
        fingerprint = ActionSummarizer.targetFingerprint(for: action, in: observation)
        switch action.kind {
        case let .tap(identifier), let .enterText(identifier, _):
            elements = observation.elements.filter { $0.identifier == identifier }
        case .openApp:
            elements = []
        case let .tapCoordinate(x, y):
            // Bind the coordinate's actual targets. Unrelated animation, clock
            // changes and the conversation PiP must not invalidate approval.
            elements = observation.elements.filter { element in
                guard let frame = element.frame else { return false }
                return x >= frame.x && x < frame.x + frame.width
                    && y >= frame.y && y < frame.y + frame.height
            }
        case .pressKey, .scroll, .swipe:
            elements = observation.elements
        case .tapText, .goBack:
            // Composites never reach binding; the resolve step replaces them.
            elements = []
        }
    }
}

private enum DeviceToolFailure: Error, Equatable, Sendable {
    case stopped, unsupported
    /// Carries the driver's fixed stage code (e.g. "automationSession XueBridge/4")
    /// so the model and the user can tell session establishment from read failures.
    case observationUnavailable(String)
    case invalidModelIdentifier
    case invalidArguments, staleObservation, wrongDevice, targetUnavailable, focusNotConfirmed
    case policyDenied, approvalDenied, approvalReturnFailed, sensitiveUploadDenied, approvalBudget, actionBudget
    case unknownDelivery, repeatedNotSent, busy
    /// All self-heal rungs were exhausted while stuck evidence kept arriving.
    case stallDetected
    /// An irreversible action was attempted without an L2 (state-level)
    /// verification plan; recoverable by supplying the plan.
    case needsVerificationPlan
    /// The system refused the launch request itself (e.g. the target App is
    /// not installed). Definitive: unlike a generic notSent, retrying the
    /// same launch cannot succeed, so this grades immediately.
    case appLaunchRefused

    var code: String {
        switch self {
        case .stopped: "stopped"
        case .unsupported: "unsupported"
        case .observationUnavailable: "observationUnavailable"
        case .invalidModelIdentifier: "invalidModelIdentifier"
        case .invalidArguments: "invalidArguments"
        case .staleObservation: "staleObservation"
        case .wrongDevice: "wrongDevice"
        case .targetUnavailable: "targetUnavailable"
        case .focusNotConfirmed: "focusNotConfirmed"
        case .policyDenied: "policyDenied"
        case .approvalDenied: "approvalDenied"
        case .approvalReturnFailed: "approvalReturnFailed"
        case .sensitiveUploadDenied: "sensitiveUploadDenied"
        case .approvalBudget: "approvalBudgetExhausted"
        case .actionBudget: "actionBudgetExhausted"
        case .unknownDelivery: "unknownDelivery"
        case .repeatedNotSent: "repeatedNotSent"
        case .busy: "deviceBusy"
        case .stallDetected: "stallDetected"
        case .needsVerificationPlan: "needsVerificationPlan"
        case .appLaunchRefused: "appLaunchRefused"
        }
    }

    var summary: String {
        switch self {
        case .stopped: "设备任务已停止；不再提交新的输入。"
        case .unsupported: "设备驱动不支持所需能力；未执行设备操作。"
        case let .observationUnavailable(detail): "无法获取可信的当前观察（\(detail)）；任务停止。"
        case .invalidModelIdentifier: "模型标识格式无效；未返回设备内容。"
        case .invalidArguments: "设备工具参数无效；未提交新的设备输入。"
        case .staleObservation: "观察版本、前台 App 或目标状态已过期；未提交新的设备输入。"
        case .wrongDevice: "观察来自不同设备；任务停止。"
        case .targetUnavailable: "当前允许使用的观察无法唯一确认操作目标；未提交输入。"
        case .focusNotConfirmed: "目标字段未确认聚焦；未发送文字输入。"
        case .policyDenied: "宿主授权策略拒绝该动作；未执行。"
        case .approvalDenied: "未取得有效的用户审批；未执行该动作。"
        case .approvalReturnFailed: "已获批准，但无法恢复原目标 App；未执行该动作，请重新观察后重试。"
        case .sensitiveUploadDenied: "未确认敏感界面内容外发；未返回界面树或截图，任务停止。"
        case .approvalBudget: "审批后目标持续变化；重审预算已耗尽，未执行该动作。"
        case .actionBudget: "设备动作预算已耗尽；未提交新的输入。"
        case .unknownDelivery: "输入投递状态未知；本次运行立即停止，禁止自动重发。"
        case .repeatedNotSent: "动作连续未投出；自动自检重试后仍未成功，任务安全停止。这不是设备故障，可稍后重试。"
        case .appLaunchRefused: "目标 App 的启动请求被系统拒绝；该 App 可能未安装，或受系统限制无法自动打开。未提交任何输入。请如实向用户报告这一原因，不要重试同一目标。"
        case .busy: "设备仍有操作进行中；未提交新的输入。"
        case .stallDetected: "多次自动换路尝试后仍卡在同一界面，任务已停止。这不是设备故障，可稍后换一种方式重试。"
        case .needsVerificationPlan: "该动作不可逆（发送/支付/删除类）；执行前必须声明元素状态级验证计划。请为本次动作补充 expectation（elementValueEquals 断言执行后的界面状态），或如实告知用户无法验证。"
        }
    }

    var status: TaskFinishStatus {
        switch self {
        case .stopped: .stopped(reason: summary)
        case .policyDenied, .approvalDenied, .sensitiveUploadDenied: .rejected(reason: summary)
        case .approvalBudget, .actionBudget: .budgetExhausted(reason: summary)
        default: .unconfirmed(reason: summary)
        }
    }
}

/// A cancelled interaction wait returns promptly even if host UI has not replied.
/// The late answer cannot resume input. The protocol has no UI-dismiss method;
/// the host remains responsible for dismissing its own approval presentation.
private final class DeviceToolDecision: @unchecked Sendable {
    private let lock = NSLock()
    private var answer: Bool?
    private var continuation: CheckedContinuation<Bool, Never>?
    private var worker: Task<Void, Never>?

    static func wait(_ operation: @escaping @Sendable () async -> Bool) async -> Bool {
        let decision = DeviceToolDecision()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                decision.install(continuation, operation: operation)
            }
        } onCancel: {
            decision.resolve(false, cancelWorker: true)
        }
    }

    private func install(_ continuation: CheckedContinuation<Bool, Never>, operation: @escaping @Sendable () async -> Bool) {
        lock.lock()
        if let answer {
            lock.unlock()
            continuation.resume(returning: answer)
            return
        }
        self.continuation = continuation
        let task = Task {
            guard !Task.isCancelled else { self.resolve(false, cancelWorker: false); return }
            self.resolve(await operation(), cancelWorker: false)
        }
        worker = task
        lock.unlock()
    }

    private func resolve(_ result: Bool, cancelWorker: Bool) {
        lock.lock()
        guard answer == nil else { lock.unlock(); return }
        answer = result
        let continuation = continuation
        self.continuation = nil
        let worker = worker
        self.worker = nil
        lock.unlock()
        if cancelWorker { worker?.cancel() }
        continuation?.resume(returning: result)
    }
}
