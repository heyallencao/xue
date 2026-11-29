import Foundation
import XueCore

@main
struct XueCoreChecks {
    static func main() async throws {
        try await sentDeliveryDoesNotClaimGoalSuccess()
        try await staleObservationPreventsInput()
        try await approvalMustMatchCurrentTarget()
        try await onlyOneInputOperationCanRunAtATime()
        try await stopDuringPreflightDoesNotSubmitInput()
        try await unavailableDriverReportsUnsupported()
        try await observationHonorsDeclaredReadCapabilities()
        try actionCapabilityMappingIsComplete()
        try await authorizationDeniesByDefault()
        try structuredGoalVerifierKeepsMissingEvidenceUnknown()
        try await executionUsesPostActionDeviceObservation()
        try preparationChecklistCountsRealCapabilityStates()
        try await preparationProberMapsDeclaredCapabilitiesWithoutClaimingVerification()
        try await stopAfterInputStartsReportsUnknownWithoutRetry()
        try await stopWithDriverTransportErrorReportsUnknown()
        try await segmentedInputStopsAfterCancellation()
        try await textInputRequiresObservedFocus()
        try await stoppedInputRemainsExclusiveUntilDriverReturns()
        try await cancellationBeforeContextReturnReportsNotSent()
        try await modelRequestPayloadExcludesSensitiveContent()
        try await taskHistoryOmitsFullInputTextAndSupportsDeletion()
        try await taskHistoryFilePersistenceOmitsRawInputAndAppliesRetention()
        try modelSettingsFilePersistenceOmitsCredential()
        try modelServiceProtocolSettingsRemainCompatible()
        try modelPlanParserRejectsUnknownShapes()
        try corruptSettingsFileReportsErrorAndBehavesAsUnconfigured()
        try settingsStoreErrorResetsOnClearAndSuccessfulSave()
        try stallDetectorSignalsEscalateByPresence()
        try stallDetectorEvidenceBreakResetsLevel()
        try stallDetectorSignalsStayInTheirLanes()
        try stallDetectorDeliveredActionResetsScreenStreak()
        try stallDetectorLegalSameScreenBatchNeverEscalates()
        try stallDetectorResetClearsEverything()
        try irreversibleClassifierMatchesStrongLabelsOnly()
        try irreversibleClassifierResolvesCoordinateTargets()
        try stateLevelExpectationIsRecognized()
        try verifyDepthSnapshotDiffCoversL3()
        try recoveryPlaybookMatchesKnownScreens()
        try recoveryPlaybookStaysSilentOnUnknownScreens()
        try recoveryPlaybookFirstMatchWinsAndStaysExtensible()
        try taskMemorySavePersistsAndReadsBack()
        try taskMemoryRejectsSensitiveAndEmptyContent()
        try taskMemoryInjectionOrdersByPriorityAndBudget()
        try taskMemoryInjectionSortsByTaskRelevance()
        try taskMemoryEnvironmentExpiresAfterThreeDays()
        try taskMemoryDeleteTakesEffectImmediatelyAndCorruptDegrades()
        try taskMemoryRetentionCapEvictsOldest()
        try await corruptHistoryFileReportsErrorAndStartsEmpty()
        try inFlightGuardRefusesOverlapUntilWorkerEnds()
        try inFlightGuardEndIsSafeAgainstUnmatchedCalls()
        try await inFlightGuardSerializesConcurrentBegins()
        try frameVisibilityMappingMatchesVerifierContract()
        try await taskHistoryAddKeepsRecordInMemoryWhenWriteFails()
        try modelValidatorsRejectCredentialShapes()
        try floatingWindowStopRevokesIssuedStart()
        try floatingWindowSystemInterruptionDoesNotStopTask()
        try await AutomationActivationChecks.pendingBecomesEnabledOnSameInstance()
        try AutomationActivationChecks.cancelBeforeCompleteKeepsLateResultCancelled()
        try AutomationActivationChecks.failedCompletionCannotRetry()
        try AutomationActivationChecks.completeBeforeCancelGrantsCleanupOnce()
        try await AutomationActivationChecks.concurrentCancelAndCompleteGrantCleanupOnce()
        print("All 61 xue core checks passed.")
    }

    /// B2：stop 必须撤销已发出但未激活的 PiP 启动，晚到的 DidStart 不得标记活跃。
    private static func floatingWindowStopRevokesIssuedStart() throws {
        var machine = FloatingWindowMachine()
        _ = machine.send(.startRequested)
        _ = machine.send(.startPossible)
        let stop = machine.send(.userStopRequested)
        try check(stop.contains(.stopPictureInPicture), "stop after an issued start must revoke the start with the system")
        try check(stop.contains(.releasePlayback), "stop must release playback resources")
        let late = machine.send(.didStart)
        try check(!machine.isActive, "a late DidStart after stop must not mark the window active")
        try check(!late.contains(.requestTaskStop), "a late DidStart after stop must not stop the running task")
    }

    /// B2：系统中断（来电/Siri）引发的暂停不得终止整轮任务；中断结束后的用户暂停仍要终止。
    private static func floatingWindowSystemInterruptionDoesNotStopTask() throws {
        var machine = FloatingWindowMachine()
        _ = machine.send(.startRequested)
        _ = machine.send(.startPossible)
        _ = machine.send(.didStart)
        try check(machine.isActive, "the window must be active after DidStart")
        _ = machine.send(.systemInterruptionBegan)
        let pausedDuringInterruption = machine.send(.userPaused)
        try check(!pausedDuringInterruption.contains(.requestTaskStop), "a system-interruption pause must not stop the task")
        _ = machine.send(.systemInterruptionEnded)
        let pausedByUser = machine.send(.userPaused)
        try check(pausedByUser.contains(.requestTaskStop), "a user pause after the interruption ended must stop the task")
    }

    /// 校验器此前在 Checks/ 零覆盖；本组锁定凭据形态拒绝面与合法放行面。
    private static func modelValidatorsRejectCredentialShapes() throws {
        try check(ModelServiceEndpointValidator.validatedEndpointString(from: "https://sk-abc123@example.com/v1") == nil,
                 "userinfo credentials must be rejected")
        try check(ModelServiceEndpointValidator.validatedEndpointString(from: "https://example.com/v1?token=abc.def.ghi") == nil,
                 "a token query must be rejected")
        try check(ModelServiceEndpointValidator.validatedEndpointString(from: "https://example.com/sk-abcdefghij/v1") == nil,
                 "a credential-like path segment must be rejected")
        try check(ModelServiceEndpointValidator.validatedEndpointString(from: "https://example.com/v1#fragment") == nil,
                 "a fragment must be rejected")
        try check(ModelServiceEndpointValidator.validatedEndpointString(from: "ftp://example.com/v1") == nil,
                 "a non-https scheme must be rejected")
        try check(ModelServiceEndpointValidator.validatedEndpointString(from: "https://service.invalid/v1/%63hat/completions") == nil,
                 "a percent-encoded path must be rejected")
        try check(ModelServiceEndpointValidator.validatedEndpointString(from: "https://example.com/eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkifQ.SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJVadQssw5c/v1") == nil,
                 "a JWT-shaped path segment must be rejected")
        try check(ModelServiceEndpointValidator.validatedEndpointString(from: "https://[::1]/v1") == nil,
                 "an IPv6 literal host must not bypass the credential-shape checks")
        try check(ModelServiceEndpointValidator.validatedEndpointString(from: "https://api.deepseek.com/v1") != nil,
                 "a plain https endpoint must be accepted")
        try check(ModelServiceEndpointValidator.validatedEndpointString(from: "https://example.openai.azure.com/openai/deployments/x/chat/completions?api-version=2025-01-01-preview") != nil,
                 "an azure api-version endpoint must be accepted")

        try check(ModelIdentifierValidator.validatedModelIdentifier(from: "sk-proj-abcdefghijklmnop1234") == nil,
                 "a credential-prefixed model id must be rejected")
        try check(ModelIdentifierValidator.validatedModelIdentifier(from: "eyjhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.secret") == nil,
                 "a JWT-shaped model id must be rejected")
        try check(ModelIdentifierValidator.validatedModelIdentifier(from: "model with spaces") == nil,
                 "a free-text model id must be rejected")
        try check(ModelIdentifierValidator.validatedModelIdentifier(from: "deepseek-chat") != nil,
                 "a plain model id must be accepted")
        try check(ModelIdentifierValidator.validatedModelIdentifier(from: "openai/gpt-4.1") != nil,
                 "a namespaced model id must be accepted")
    }

    /// 落盘失败时 add 不得静默丢记录：记录留在内存、标注未保存、失败如实上报。
    private static func taskHistoryAddKeepsRecordInMemoryWhenWriteFails() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        // Make the target file path a directory so every write fails.
        try FileManager.default.createDirectory(
            at: base.appendingPathComponent("task-history.json"), withIntermediateDirectories: false)
        let history = TaskHistoryStore(directory: base, retention: .standard)
        let record = TaskRecord(
            taskDescription: "写入失败仍保留",
            startedAt: Date(),
            status: .stopped(reason: "注入失败"),
            steps: []
        )
        let persisted = await history.add(record)
        try check(persisted == false, "a failing write must report false")
        let stored = await history.allRecords()
        try check(stored.count == 1, "a failed write must keep the record in memory")
        try check(await history.unpersistedRecordIDs.contains(record.id), "the kept record must be marked as not saved to file")
        try check(await history.lastPersistenceError != nil, "the write failure must be reported, never silent")
        // Once the file becomes writable again, any successful write clears
        // the not-saved marks: a badge on an on-disk record would lie.
        try FileManager.default.removeItem(at: base.appendingPathComponent("task-history.json"))
        let deleted = await history.delete(id: record.id)
        try check(deleted, "delete after the file became writable must succeed")
        try check(await history.unpersistedRecordIDs.isEmpty, "a successful persist must clear the not-saved marks")
    }

    /// P0-1 语义锁：租约被占用时拒绝新的守护请求，直到 worker 收尾释放。
    private static func inFlightGuardRefusesOverlapUntilWorkerEnds() throws {
        let guardInstance = DeviceInFlightGuard()
        try check(guardInstance.begin(), "a fresh guard must grant the first lease")
        try check(guardInstance.isBusy, "a held lease must report busy")
        try check(!guardInstance.begin(), "a second request must be refused while the first worker still runs")
        guardInstance.end()
        try check(!guardInstance.isBusy, "releasing the lease must clear busy")
        try check(guardInstance.begin(), "a new request must be granted after the worker finished")
    }

    /// end() 无配对 begin() 时不得把计数打负：负数会让守卫永久失效。
    private static func inFlightGuardEndIsSafeAgainstUnmatchedCalls() throws {
        let guardInstance = DeviceInFlightGuard()
        guardInstance.end()
        guardInstance.end()
        try check(!guardInstance.isBusy, "unmatched ends must not create a phantom busy state")
        try check(guardInstance.begin(), "begin must still be granted after unmatched ends")
        guardInstance.end()
        guardInstance.end()
        try check(guardInstance.begin(), "count must clamp at zero, never go negative")
    }

    /// 并发 begin 只许一个胜出：守护请求在同一时刻至多一个在途。
    private static func inFlightGuardSerializesConcurrentBegins() async throws {
        let guardInstance = DeviceInFlightGuard()
        let results = try await withThrowingTaskGroup(of: Bool.self) { group in
            for _ in 0..<16 {
                group.addTask { guardInstance.begin() }
            }
            var granted = 0
            for try await grantedLease in group where grantedLease { granted += 1 }
            return granted
        }
        try check(results == 1, "exactly one concurrent begin may win, got \(results)")
        guardInstance.end()
    }

    /// P0-2 语义锁：frame 与屏幕相交即 .visible（GoalVerifier 承认的证据），
    /// 有 frame 不相交即 .notVisible，无 frame 即 .unknown。
    private static func frameVisibilityMappingMatchesVerifierContract() throws {
        try check(ElementVisibility.fromFrame(hasFrame: true, intersectsScreen: true) == .visible,
                 "a frame intersecting the screen must count as visible evidence")
        try check(ElementVisibility.fromFrame(hasFrame: true, intersectsScreen: false) == .notVisible,
                 "a frame outside the screen must count as not visible")
        try check(ElementVisibility.fromFrame(hasFrame: false, intersectsScreen: false) == .unknown,
                 "a missing frame must stay unknown")
        try check(ElementVisibility.fromFrame(hasFrame: false, intersectsScreen: true) == .unknown,
                 "no frame cannot claim visibility even if an intersection is claimed")
        // 与 verifier 的端到端锁：映射出的 .visible 必须被 elementIsVisible 判为 achieved。
        let element = ObservedElement(
            identifier: "hero", label: "继续", value: nil,
            frame: ElementFrame(x: 0, y: 0, width: 10, height: 10),
            visibility: ElementVisibility.fromFrame(hasFrame: true, intersectsScreen: true))
        let observation = DeviceObservation(
            deviceID: "phone-1",
            foregroundAppID: "com.example.app",
            revision: 1,
            source: .accessibilityTree,
            elements: [element]
        )
        let result = StructuredObservationVerifier().verify(
            GoalExpectation(description: "hero visible", condition: .elementIsVisible(appID: "com.example.app", elementID: "hero")),
            against: .available(observation)
        )
        try check(result == .achieved,
                 "a mapped-visible element must be judged achieved by elementIsVisible")
    }

    private static func sentDeliveryDoesNotClaimGoalSuccess() async throws {
        let driver = TestDriver(receipt: ActionReceipt(delivery: .sent))
        let coordinator = ExecutionCoordinator(driver: driver, authorizer: PermitAllTestAuthorizer())
        let report = try await coordinator.execute(
            Action(kind: .tap(elementID: "confirm")),
            using: observation(),
            targetFingerprint: "confirm-order"
        )
        try check(report.receipt.delivery == .sent, "sent receipt was lost")
        try check(report.result != .achieved, "delivery was incorrectly reported as goal success")
        try check(await driver.performCount == 1, "expected exactly one device input")

        let notSentDriver = TestDriver(receipt: ActionReceipt(delivery: .notSent))
        let notSentCoordinator = ExecutionCoordinator(driver: notSentDriver, authorizer: PermitAllTestAuthorizer())
        let notSentReport = try await notSentCoordinator.execute(
            Action(kind: .tap(elementID: "confirm")),
            using: observation(),
            targetFingerprint: "confirm-order"
        )
        try check(notSentReport.receipt.delivery == .notSent, "not-sent receipt was lost")
        try check(notSentReport.result == .unconfirmed(reason: "The action was not delivered; observe and reauthorize before retrying."), "not-sent delivery was misreported as a confirmed goal")
        try check(await notSentDriver.performCount == 1, "not-sent operation was automatically repeated")
    }

    private static func staleObservationPreventsInput() async throws {
        let current = observation(revision: 7)
        let cases: [(DeviceContext, DeviceError)] = [
            (
                DeviceContext(deviceID: "phone-1", foregroundAppID: "shop", observationRevision: 8),
                .staleObservation
            ),
            (
                DeviceContext(deviceID: "phone-1", foregroundAppID: "mail", observationRevision: 7),
                .wrongForegroundApp(expected: "shop", actual: "mail")
            ),
            (
                DeviceContext(deviceID: "phone-2", foregroundAppID: "shop", observationRevision: 7),
                .staleObservation
            )
        ]
        for (context, expectedError) in cases {
            let driver = TestDriver(context: context)
            let coordinator = ExecutionCoordinator(driver: driver, authorizer: PermitAllTestAuthorizer())
            do {
                _ = try await coordinator.execute(
                    Action(kind: .tap(elementID: "pay")),
                    using: current,
                    targetFingerprint: "pay-button"
                )
                throw CheckFailure(description: "stale or mismatched observation was accepted")
            } catch let error as DeviceError {
                try check(error == expectedError, "context mismatch returned the wrong error: \(error)")
                try check(await driver.performCount == 0, "invalid observation reached the driver")
            }
        }

        let action = Action(kind: .tap(elementID: "next"))
        for delivery in [Delivery.notSent, .sent, .unknown] {
            let reusableDriver = TestDriver(
                context: DeviceContext(
                    deviceID: current.deviceID,
                    foregroundAppID: current.foregroundAppID,
                    observationRevision: current.revision
                ),
                receipt: ActionReceipt(delivery: delivery)
            )
            let reusableCoordinator = ExecutionCoordinator(driver: reusableDriver, authorizer: PermitAllTestAuthorizer())
            let firstReport = try await reusableCoordinator.execute(action, using: current, targetFingerprint: "next")
            try check(firstReport.receipt.delivery == delivery, "driver delivery state was changed during revision consumption")
            do {
                _ = try await reusableCoordinator.execute(action, using: current, targetFingerprint: "next")
                throw CheckFailure(description: "the same observation revision was reused after \(delivery)")
            } catch DeviceError.staleObservation {
                try check(await reusableDriver.performCount == 1, "reused observation reached the device after \(delivery)")
            }
            await reusableDriver.updateContext(DeviceContext(
                deviceID: current.deviceID,
                foregroundAppID: current.foregroundAppID,
                observationRevision: current.revision + 1
            ))
            let freshReport = try await reusableCoordinator.execute(
                action,
                using: observation(revision: current.revision + 1),
                targetFingerprint: "next"
            )
            try check(freshReport.receipt.delivery == delivery, "new observation was not accepted after \(delivery)")
            try check(await reusableDriver.performCount == 2, "fresh observation did not reach the device after \(delivery)")
        }

        let appSwitchDriver = TestDriver(context: DeviceContext(
            deviceID: current.deviceID,
            foregroundAppID: current.foregroundAppID,
            observationRevision: current.revision
        ))
        let appSwitchCoordinator = ExecutionCoordinator(driver: appSwitchDriver, authorizer: PermitAllTestAuthorizer())
        _ = try await appSwitchCoordinator.execute(action, using: current, targetFingerprint: "next")
        let otherAppObservation = DeviceObservation(
            deviceID: current.deviceID,
            foregroundAppID: "mail",
            revision: current.revision,
            source: .accessibilityTree,
            elements: []
        )
        await appSwitchDriver.updateContext(DeviceContext(
            deviceID: current.deviceID,
            foregroundAppID: otherAppObservation.foregroundAppID,
            observationRevision: otherAppObservation.revision
        ))
        do {
            _ = try await appSwitchCoordinator.execute(action, using: otherAppObservation, targetFingerprint: "next")
            throw CheckFailure(description: "switching apps made a consumed device revision reusable")
        } catch DeviceError.staleObservation {
            try check(await appSwitchDriver.performCount == 1, "same device revision reached the new app after prior use")
        }
        let newerOtherAppObservation = DeviceObservation(
            deviceID: current.deviceID,
            foregroundAppID: otherAppObservation.foregroundAppID,
            revision: current.revision + 1,
            source: .accessibilityTree,
            elements: []
        )
        await appSwitchDriver.updateContext(DeviceContext(
            deviceID: current.deviceID,
            foregroundAppID: newerOtherAppObservation.foregroundAppID,
            observationRevision: newerOtherAppObservation.revision
        ))
        _ = try await appSwitchCoordinator.execute(action, using: newerOtherAppObservation, targetFingerprint: "next")
        try check(await appSwitchDriver.performCount == 2, "newer device revision was not accepted after app switch")
    }

    private static func approvalMustMatchCurrentTarget() async throws {
        let current = DeviceObservation(
            deviceID: "phone-1",
            foregroundAppID: "shop",
            revision: 7,
            source: .accessibilityTree,
            elements: [
                ObservedElement(identifier: "confirm"),
                ObservedElement(identifier: "recipient", focusState: .focused)
            ]
        )
        let action = Action(kind: .enterText(elementID: "recipient", text: "Alex"))
        let approval = Approval(action: action, observation: current, targetFingerprint: "recipient:Alex")
        let returnedObservation = DeviceObservation(
            deviceID: current.deviceID,
            foregroundAppID: current.foregroundAppID,
            revision: current.revision + 1,
            source: .accessibilityTree,
            elements: current.elements
        )
        let returnedDriver = TestDriver(
            context: DeviceContext(
                deviceID: current.deviceID,
                foregroundAppID: current.foregroundAppID,
                observationRevision: returnedObservation.revision,
                focusedElementID: "recipient"
            ),
            receipt: ActionReceipt(delivery: .sent)
        )
        let returnedCoordinator = ExecutionCoordinator(driver: returnedDriver, authorizer: RequireApprovalTestAuthorizer())
        _ = try await returnedCoordinator.execute(
            action,
            using: returnedObservation,
            targetFingerprint: "recipient:Alex",
            approval: approval
        )
        try check(await returnedDriver.performCount == 1, "unchanged approval target was rejected after fresh observation")

        let differentApp = DeviceObservation(
            deviceID: current.deviceID,
            foregroundAppID: "mail",
            revision: returnedObservation.revision,
            source: .accessibilityTree,
            elements: current.elements
        )
        try check(!approval.permits(action: action, observation: differentApp, targetFingerprint: "recipient:Alex"), "approval transferred to a different app")
        let olderObservation = DeviceObservation(
            deviceID: current.deviceID,
            foregroundAppID: current.foregroundAppID,
            revision: current.revision - 1,
            source: current.source,
            elements: current.elements
        )
        try check(!approval.permits(action: action, observation: olderObservation, targetFingerprint: "recipient:Alex"), "approval was reusable with an older observation")
        try check(!approval.permits(action: action, observation: returnedObservation, targetFingerprint: "recipient:Blair"), "approval transferred to a different semantic target")
        try check(!approval.permits(action: Action(kind: .enterText(elementID: "recipient", text: "Blair")), observation: returnedObservation, targetFingerprint: "recipient:Alex"), "approval transferred to a different action")
        try check(!approval.permits(action: Action(kind: .pressKey("Return")), observation: returnedObservation, targetFingerprint: "recipient:Alex"), "text approval authorized a Return key action")
        let coordinateSwipe = Action(kind: .swipe(
            from: ElementFrame(x: 20, y: 100, width: 1, height: 1),
            to: ElementFrame(x: 20, y: 10, width: 1, height: 1)
        ))
        try check(!approval.permits(action: coordinateSwipe, observation: returnedObservation, targetFingerprint: "recipient:Alex"), "text approval authorized a coordinate gesture")
        let coordinateTap = Action(kind: .tapCoordinate(x: 42, y: 128))
        let coordinateApproval = Approval(action: coordinateTap, observation: current, targetFingerprint: "point:42,128")
        try check(
            !coordinateApproval.permits(
                action: Action(kind: .tapCoordinate(x: 43, y: 128)),
                observation: returnedObservation,
                targetFingerprint: "point:42,128"
            ),
            "coordinate approval authorized a different position"
        )
        let longTargetFingerprint = "target:" + String(repeating: "send message ", count: 100)
        try check(!approval.permits(action: action, observation: returnedObservation, targetFingerprint: longTargetFingerprint), "approval transferred to a different long semantic target")
        let differentDevice = DeviceObservation(
            deviceID: "phone-2",
            foregroundAppID: current.foregroundAppID,
            revision: returnedObservation.revision,
            source: .accessibilityTree,
            elements: current.elements
        )
        try check(!approval.permits(action: action, observation: differentDevice, targetFingerprint: "recipient:Alex"), "approval transferred to a different device")

        let driver = TestDriver(
            context: DeviceContext(
                deviceID: current.deviceID,
                foregroundAppID: current.foregroundAppID,
                observationRevision: current.revision,
                focusedElementID: "recipient"
            ),
            receipt: ActionReceipt(delivery: .sent)
        )
        let coordinator = ExecutionCoordinator(driver: driver, authorizer: RequireApprovalTestAuthorizer())
        do {
            _ = try await coordinator.execute(action, using: current, targetFingerprint: "recipient:Blair", approval: approval)
            throw CheckFailure(description: "approval remained valid after its target changed")
        } catch DeviceError.approvalRequired {
            try check(await driver.performCount == 0, "rejected approval still sent input")
        }
        _ = try await coordinator.execute(action, using: current, targetFingerprint: "recipient:Alex", approval: approval)
        try check(await driver.performCount == 1, "matching approval did not permit action")

        let staleDriver = TestDriver(
            context: DeviceContext(deviceID: current.deviceID, foregroundAppID: current.foregroundAppID, observationRevision: olderObservation.revision)
        )
        let staleCoordinator = ExecutionCoordinator(driver: staleDriver, authorizer: RequireApprovalTestAuthorizer())
        do {
            _ = try await staleCoordinator.execute(action, using: olderObservation, targetFingerprint: "recipient:Alex", approval: approval)
            throw CheckFailure(description: "older observation reused an approval")
        } catch DeviceError.approvalRequired {
            try check(await staleDriver.performCount == 0, "stale approval reached device input")
        }
    }

    private static func onlyOneInputOperationCanRunAtATime() async throws {
        let driver = TestDriver(delayNanoseconds: 200_000_000)
        let coordinator = ExecutionCoordinator(driver: driver, authorizer: PermitAllTestAuthorizer())
        let current = observation()
        let first = Task {
            try await coordinator.execute(Action(kind: .tap(elementID: "first")), using: current, targetFingerprint: "first")
        }
        await driver.waitUntilPerformStarts()
        let concurrentObservation = await coordinator.observe()
        try check(concurrentObservation == .unavailable(.failed(source: nil, reason: "A device operation is already in progress.")), "observation overlapped active input")
        do {
            _ = try await coordinator.execute(Action(kind: .tap(elementID: "second")), using: current, targetFingerprint: "second")
            throw CheckFailure(description: "overlapping input was accepted")
        } catch DeviceError.busy {
            // The active operation remains the only one allowed to reach the driver.
        }
        _ = try await first.value
        try check(await driver.performCount == 1, "more than one input reached the driver")
    }

    private static func stopDuringPreflightDoesNotSubmitInput() async throws {
        let driver = TestDriver(contextDelayNanoseconds: 500_000_000)
        let coordinator = ExecutionCoordinator(driver: driver, authorizer: PermitAllTestAuthorizer())
        let current = observation()
        let operation = Task {
            try await coordinator.execute(Action(kind: .tap(elementID: "send")), using: current, targetFingerprint: "send")
        }
        await driver.waitUntilCurrentContextStarts()
        await coordinator.stop()
        let report = try await operation.value
        try check(report.receipt.delivery == .notSent, "preflight stop did not report not-sent")
        try check(await driver.performCount == 0, "preflight stop allowed input after cancellation")
    }

    private static func unavailableDriverReportsUnsupported() async throws {
        let coordinator = ExecutionCoordinator(driver: UnavailableDeviceDriver(), authorizer: PermitAllTestAuthorizer())
        try check(await coordinator.observe() == .unavailable(.unsupported), "unavailable driver claimed observation")
        do {
            _ = try await coordinator.execute(Action(kind: .tap(elementID: "anything")), using: observation(), targetFingerprint: "anything")
            throw CheckFailure(description: "unavailable driver claimed action success")
        } catch DeviceError.unsupported(.tap) {
            // Unsupported capability is rejected before reading device context.
        }

        let inputDriver = FailingInputDriver()
        let inputCoordinator = ExecutionCoordinator(driver: inputDriver, authorizer: PermitAllTestAuthorizer())
        let report = try await inputCoordinator.execute(
            Action(kind: .tap(elementID: "anything")),
            using: observation(),
            targetFingerprint: "anything"
        )
        try check(report.receipt.delivery == .notSent, "adapter error before submission escaped without a not-sent result")
        try check(isUnconfirmed(report.result), "unsupported action was reported as goal failure or success")
    }

    private static func observationHonorsDeclaredReadCapabilities() async throws {
        let driver = ObservationCapabilityTestDriver()
        let coordinator = ExecutionCoordinator(driver: driver, authorizer: PermitAllTestAuthorizer())
        let result = await coordinator.observe()
        try check(result == .unavailable(.unsupported), "observation ran without a declared read capability")
        try check(await driver.observationCount == 0, "undeclared observation capability reached the device driver")

        let accessibilityObservation = DeviceObservation(
            deviceID: "phone-1",
            foregroundAppID: "shop",
            revision: 8,
            source: .accessibilityTree,
            elements: []
        )
        let accessibilityDriver = ObservationCapabilityTestDriver(
            capabilities: [.accessibilityRead],
            result: .available(accessibilityObservation)
        )
        let accessibilityCoordinator = ExecutionCoordinator(driver: accessibilityDriver, authorizer: PermitAllTestAuthorizer())
        try check(await accessibilityCoordinator.observe() == .available(accessibilityObservation), "accessibility-only observation capability was rejected")
        try check(await accessibilityDriver.observationCount == 1, "declared accessibility observation did not reach the driver")

        let screenshotObservation = DeviceObservation(
            deviceID: "phone-1",
            foregroundAppID: "shop",
            revision: 8,
            source: .screenshot,
            elements: []
        )
        let screenshotDriver = ObservationCapabilityTestDriver(
            capabilities: [.screenshot],
            result: .available(screenshotObservation)
        )
        let screenshotCoordinator = ExecutionCoordinator(driver: screenshotDriver, authorizer: PermitAllTestAuthorizer())
        try check(await screenshotCoordinator.observe() == .available(screenshotObservation), "screenshot-only observation capability was rejected")
        try check(await screenshotDriver.observationCount == 1, "declared screenshot observation did not reach the driver")
        try check(
            await screenshotCoordinator.observe() == .unavailable(.failed(
                source: .screenshot,
                reason: "The device observation revision did not increase."
            )),
            "a repeated observation revision was reported as fresh data"
        )
        try check(await screenshotDriver.observationCount == 2, "repeated revision check did not reach the adapter")

        let textRecognitionObservation = DeviceObservation(
            deviceID: "phone-1",
            foregroundAppID: "shop",
            revision: 9,
            source: .textRecognition,
            elements: []
        )
        let textRecognitionDriver = ObservationCapabilityTestDriver(
            capabilities: [.screenshot],
            result: .available(textRecognitionObservation)
        )
        let textRecognitionCoordinator = ExecutionCoordinator(driver: textRecognitionDriver, authorizer: PermitAllTestAuthorizer())
        try check(await textRecognitionCoordinator.observe() == .available(textRecognitionObservation), "screenshot capability did not permit OCR observation")

        let sourceMismatchDriver = ObservationCapabilityTestDriver(
            capabilities: [.screenshot],
            result: .available(DeviceObservation(
                deviceID: "phone-1",
                foregroundAppID: "shop",
                revision: 9,
                source: .accessibilityTree,
                elements: []
            ))
        )
        let sourceMismatchCoordinator = ExecutionCoordinator(driver: sourceMismatchDriver, authorizer: PermitAllTestAuthorizer())
        try check(await sourceMismatchCoordinator.observe() == .unavailable(.unsupported), "driver returned a source it did not declare")
        try check(await sourceMismatchDriver.observationCount == 1, "source capability mismatch was not detected after observation")

        let slowObservationDriver = CancellableObservationTestDriver(result: .available(screenshotObservation))
        let slowObservationCoordinator = ExecutionCoordinator(driver: slowObservationDriver, authorizer: PermitAllTestAuthorizer())
        let observationTask = Task { await slowObservationCoordinator.observe() }
        await slowObservationDriver.waitUntilStarted()
        await slowObservationCoordinator.stop()
        let cancelledObservation = await observationTask.value
        try check(
            cancelledObservation == .unavailable(.cancelled),
            "stop returned an observation that completed after cancellation"
        )
        try check(await slowObservationDriver.cancellationObserved, "stop did not cancel the observation adapter task")
        let observationStillBusy = await slowObservationCoordinator.isBusy
        try check(!observationStillBusy, "cancelled observation left the coordinator busy")

        let callerCancellationDriver = CancellableObservationTestDriver(result: .available(screenshotObservation))
        let callerCancellationCoordinator = ExecutionCoordinator(driver: callerCancellationDriver, authorizer: PermitAllTestAuthorizer())
        let callerCancelledTask = Task { await callerCancellationCoordinator.observe() }
        await callerCancellationDriver.waitUntilStarted()
        callerCancelledTask.cancel()
        let callerCancelledObservation = await callerCancelledTask.value
        try check(
            callerCancelledObservation == .unavailable(.cancelled),
            "caller cancellation returned a late observation"
        )
        try check(await callerCancellationDriver.cancellationObserved, "caller cancellation did not reach the observation adapter")
    }

    private static func actionCapabilityMappingIsComplete() throws {
        let actions: [(Action, DeviceCapability)] = [
            (Action(kind: .openApp(bundleID: "app.example")), .openApp),
            (Action(kind: .tap(elementID: "button")), .tap),
            (Action(kind: .tapCoordinate(x: 120, y: 340)), .tap),
            (Action(kind: .enterText(elementID: "field", text: "value")), .textInput),
            (Action(kind: .pressKey("Return")), .keyPress),
            (Action(kind: .scroll(direction: .down, amount: 1)), .scroll),
            (
                Action(kind: .swipe(
                    from: ElementFrame(x: 0, y: 0, width: 1, height: 1),
                    to: ElementFrame(x: 0, y: 1, width: 1, height: 1)
                )),
                .swipe
            )
        ]
        for (action, expectedCapability) in actions {
            try check(action.requiredCapability == expectedCapability, "action mapped to the wrong device capability")
        }
    }

    private static func authorizationDeniesByDefault() async throws {
        let driver = TestDriver()
        let coordinator = ExecutionCoordinator(driver: driver)
        do {
            _ = try await coordinator.execute(
                Action(kind: .tap(elementID: "send")),
                using: observation(),
                targetFingerprint: "send"
            )
            throw CheckFailure(description: "an action ran without a configured authorization policy")
        } catch DeviceError.unauthorized(let reason) {
            try check(reason == "No task authorization policy is configured.", "unexpected default authorization reason")
        }
        try check(await driver.performCount == 0, "default-denied action reached the device driver")

        let coordinateDriver = TestDriver()
        let coordinateCoordinator = ExecutionCoordinator(driver: coordinateDriver)
        do {
            _ = try await coordinateCoordinator.execute(
                Action(kind: .tapCoordinate(x: 40, y: 80)),
                using: observation(),
                targetFingerprint: "point:40,80"
            )
            throw CheckFailure(description: "coordinate tap ran without an authorization policy")
        } catch DeviceError.unauthorized(let reason) {
            try check(reason == "No task authorization policy is configured.", "coordinate tap bypassed default authorization")
        }
        try check(await coordinateDriver.performCount == 0, "default-denied coordinate tap reached the device driver")

        let invalidCoordinates: [(Double, Double)] = [
            (.nan, 80),
            (.infinity, 80),
            (-1, 80),
            (40, -1)
        ]
        for (x, y) in invalidCoordinates {
            let invalidCoordinateDriver = TestDriver()
            let invalidCoordinateCoordinator = ExecutionCoordinator(
                driver: invalidCoordinateDriver,
                authorizer: PermitAllTestAuthorizer()
            )
            do {
                _ = try await invalidCoordinateCoordinator.execute(
                    Action(kind: .tapCoordinate(x: x, y: y)),
                    using: observation(),
                    targetFingerprint: "invalid-point"
                )
                throw CheckFailure(description: "invalid coordinate tap reached execution")
            } catch DeviceError.invalidAction(let reason) {
                try check(
                    reason == "Coordinate tap requires finite, non-negative screen points.",
                    "invalid coordinate tap returned an unexpected error"
                )
            }
            try check(await invalidCoordinateDriver.performCount == 0, "invalid coordinate tap reached the device driver")
        }

        let unsupportedCoordinator = ExecutionCoordinator(driver: UnavailableDeviceDriver())
        do {
            _ = try await unsupportedCoordinator.execute(
                Action(kind: .tap(elementID: "send")),
                using: observation(),
                targetFingerprint: "send"
            )
            throw CheckFailure(description: "an unsupported action bypassed the default authorization denial")
        } catch DeviceError.unauthorized(let reason) {
            try check(reason == "No task authorization policy is configured.", "capability preflight replaced the default authorization denial")
        }
    }

    private static func structuredGoalVerifierKeepsMissingEvidenceUnknown() throws {
        let verifier = StructuredObservationVerifier()
        let expectedStatus = GoalExpectation(
            description: "The requested item is ready.",
            condition: .elementValueEquals(appID: "shop", elementID: "status", expectedValue: "Ready")
        )
        let current = DeviceObservation(
            deviceID: "phone-1",
            foregroundAppID: "shop",
            revision: 9,
            source: .accessibilityTree,
            elements: [ObservedElement(identifier: "status", value: "Ready")]
        )
        try check(current.source == .accessibilityTree, "observation source was not retained")
        try check(verifier.verify(expectedStatus, against: .available(current)) == .achieved, "matching observation did not confirm the goal")

        let visibleExpectation = GoalExpectation(
            description: "The action target is visible.",
            condition: .elementIsVisible(appID: "shop", elementID: "confirm")
        )
        let visibleElement = DeviceObservation(
            deviceID: "phone-1",
            foregroundAppID: "shop",
            revision: 9,
            source: .accessibilityTree,
            elements: [ObservedElement(identifier: "confirm", visibility: .visible)]
        )
        try check(verifier.verify(visibleExpectation, against: .available(visibleElement)) == .achieved, "explicitly visible target did not confirm visibility")
        let hiddenElement = DeviceObservation(
            deviceID: "phone-1",
            foregroundAppID: "shop",
            revision: 10,
            source: .accessibilityTree,
            elements: [ObservedElement(identifier: "confirm", visibility: .notVisible)]
        )
        try check(verifier.verify(visibleExpectation, against: .available(hiddenElement)) == .notAchieved(reason: "The expected element is not visible."), "explicitly hidden target was not reported as not visible")
        let visibilityUnknown = DeviceObservation(
            deviceID: "phone-1",
            foregroundAppID: "shop",
            revision: 11,
            source: .accessibilityTree,
            elements: [ObservedElement(identifier: "confirm")]
        )
        try check(verifier.verify(visibleExpectation, against: .available(visibilityUnknown)) == .unconfirmed(reason: "The observation does not establish whether the expected element is visible."), "presence without visibility evidence was treated as visible")

        let valueMissing = DeviceObservation(
            deviceID: "phone-1",
            foregroundAppID: "shop",
            revision: 10,
            source: .accessibilityTree,
            elements: [ObservedElement(identifier: "status")]
        )
        try check(
            verifier.verify(expectedStatus, against: .available(valueMissing)) == .unconfirmed(reason: "The expected element is present but its value is unavailable."),
            "missing element value was reported as contrary evidence"
        )

        let contrary = DeviceObservation(
            deviceID: "phone-1",
            foregroundAppID: "shop",
            revision: 10,
            source: .accessibilityTree,
            elements: [ObservedElement(identifier: "status", value: "Pending")]
        )
        try check(verifier.verify(expectedStatus, against: .available(contrary)) == .notAchieved(reason: "The observed element value does not match the expected value."), "contrary observation was not reported as failure")
        let wrongApp = DeviceObservation(deviceID: "phone-1", foregroundAppID: "mail", revision: 11, source: .accessibilityTree, elements: current.elements)
        try check(verifier.verify(expectedStatus, against: .available(wrongApp)) == .notAchieved(reason: "The foreground app does not match the target app."), "matching element in another app was accepted")

        let missingElement = DeviceObservation(deviceID: "phone-1", foregroundAppID: "shop", revision: 12, source: .accessibilityTree, elements: [])
        try check(
            verifier.verify(expectedStatus, against: .available(missingElement)) == .unconfirmed(reason: "The expected element is not present in the available observation."),
            "a missing element was reported as definitely not achieved"
        )
        let unavailableResults: [(ObservationFailure, String)] = [
            (.unsupported, "observation failure lost the unsupported status"),
            (.cancelled, "cancelled observation was not kept unconfirmed"),
            (.empty(source: .accessibilityTree), "empty accessibility tree was not distinguished"),
            (.empty(source: .screenshot), "empty screenshot was not distinguished"),
            (.failed(source: .accessibilityTree, reason: "permission denied"), "read failure lost its source and reason"),
            (.failed(source: .screenshot, reason: "capture interrupted"), "capture failure lost its source and reason"),
            (.failed(source: nil, reason: "transport disconnected"), "transport failure was not represented")
        ]
        for (failure, message) in unavailableResults {
            let result = verifier.verify(expectedStatus, against: .unavailable(failure))
            try check(isUnconfirmed(result), message)
        }
        try check(
            verifier.verify(expectedStatus, against: .unavailable(.cancelled)) == .unconfirmed(
                reason: "Goal could not be checked because observation was cancelled."
            ),
            "cancelled observation did not retain its distinct unconfirmed reason"
        )
    }

    private static func executionUsesPostActionDeviceObservation() async throws {
        let postAction = DeviceObservation(
            deviceID: "phone-1",
            foregroundAppID: "shop",
            revision: 8,
            source: .accessibilityTree,
            elements: [ObservedElement(identifier: "status", value: "Ready")]
        )
        let driver = TestDriver(
            receipt: ActionReceipt(delivery: .sent),
            observationResult: .available(postAction)
        )
        let coordinator = ExecutionCoordinator(driver: driver, authorizer: PermitAllTestAuthorizer())
        let expectation = GoalExpectation(
            description: "The item is ready.",
            condition: .elementValueEquals(appID: "shop", elementID: "status", expectedValue: "Ready")
        )
        let report = try await coordinator.execute(
            Action(kind: .tap(elementID: "refresh")),
            using: observation(),
            targetFingerprint: "refresh-status",
            expectation: expectation
        )
        try check(report.receipt.delivery == .sent, "input receipt was lost during goal verification")
        try check(report.result == .achieved, "post-action evidence was not used to verify the goal")

        let changedButWrong = DeviceObservation(
            deviceID: "phone-1",
            foregroundAppID: "shop",
            revision: 8,
            source: .accessibilityTree,
            elements: [ObservedElement(identifier: "status", value: "Pending")]
        )
        let contraryDriver = TestDriver(
            receipt: ActionReceipt(delivery: .sent),
            observationResult: .available(changedButWrong)
        )
        let contraryCoordinator = ExecutionCoordinator(driver: contraryDriver, authorizer: PermitAllTestAuthorizer())
        let contraryReport = try await contraryCoordinator.execute(
            Action(kind: .tap(elementID: "refresh")),
            using: observation(),
            targetFingerprint: "refresh-status",
            expectation: expectation
        )
        try check(contraryReport.receipt.delivery == .sent, "contrary post-action observation changed the delivery result")
        try check(contraryReport.result == .notAchieved(reason: "The observed element value does not match the expected value."), "screen change with contrary target evidence did not report not-achieved")

        let unreadableDriver = TestDriver(
            receipt: ActionReceipt(delivery: .sent),
            observationResult: .unavailable(.failed(source: .screenshot, reason: "permission denied"))
        )
        let unreadableCoordinator = ExecutionCoordinator(driver: unreadableDriver, authorizer: PermitAllTestAuthorizer())
        let unreadableReport = try await unreadableCoordinator.execute(
            Action(kind: .tap(elementID: "refresh")),
            using: observation(),
            targetFingerprint: "refresh-status",
            expectation: expectation
        )
        try check(unreadableReport.receipt.delivery == .sent, "failed post-action read changed the input delivery state")
        try check(isUnconfirmed(unreadableReport.result), "failed post-action read was used to claim a goal result")

        let staleDriver = TestDriver(
            receipt: ActionReceipt(delivery: .sent),
            observationResult: .available(observation(revision: 7))
        )
        let staleCoordinator = ExecutionCoordinator(driver: staleDriver, authorizer: PermitAllTestAuthorizer())
        let staleReport = try await staleCoordinator.execute(
            Action(kind: .tap(elementID: "refresh")),
            using: observation(),
            targetFingerprint: "refresh-status",
            expectation: expectation
        )
        try check(isUnconfirmed(staleReport.result), "stale post-action observation was used to claim success")

        let otherDeviceObservation = DeviceObservation(
            deviceID: "phone-2",
            foregroundAppID: "shop",
            revision: 8,
            source: .accessibilityTree,
            elements: postAction.elements
        )
        let otherDeviceDriver = TestDriver(
            receipt: ActionReceipt(delivery: .sent),
            observationResult: .available(otherDeviceObservation)
        )
        let otherDeviceCoordinator = ExecutionCoordinator(driver: otherDeviceDriver, authorizer: PermitAllTestAuthorizer())
        let otherDeviceReport = try await otherDeviceCoordinator.execute(
            Action(kind: .tap(elementID: "refresh")),
            using: observation(),
            targetFingerprint: "refresh-status",
            expectation: expectation
        )
        try check(otherDeviceReport.result == .unconfirmed(reason: "Post-action observation came from a different device."), "another device's observation was used to confirm the goal")

        let cancellablePostActionDriver = CancellableObservationTestDriver(
            result: .available(postAction),
            capabilities: [.tap, .screenshot]
        )
        let cancellablePostActionCoordinator = ExecutionCoordinator(
            driver: cancellablePostActionDriver,
            authorizer: PermitAllTestAuthorizer()
        )
        let cancellablePostActionTask = Task {
            try await cancellablePostActionCoordinator.execute(
                Action(kind: .tap(elementID: "refresh")),
                using: observation(),
                targetFingerprint: "refresh-status",
                expectation: expectation
            )
        }
        await cancellablePostActionDriver.waitUntilStarted()
        await cancellablePostActionCoordinator.stop()
        let cancelledVerificationReport = try await cancellablePostActionTask.value
        try check(cancelledVerificationReport.receipt.delivery == .sent, "stopping post-action observation changed known input delivery")
        try check(isUnconfirmed(cancelledVerificationReport.result), "cancelled post-action observation confirmed the goal")
        try check(await cancellablePostActionDriver.cancellationObserved, "stop did not cancel post-action observation")

        let noReadPostActionDriver = ObservationCapabilityTestDriver(
            capabilities: [.tap],
            result: .available(postAction)
        )
        let noReadPostActionCoordinator = ExecutionCoordinator(
            driver: noReadPostActionDriver,
            authorizer: PermitAllTestAuthorizer()
        )
        let noReadPostActionReport = try await noReadPostActionCoordinator.execute(
            Action(kind: .tap(elementID: "refresh")),
            using: observation(),
            targetFingerprint: "refresh-status",
            expectation: expectation
        )
        try check(noReadPostActionReport.receipt.delivery == .sent, "post-action read capability changed known input delivery")
        try check(isUnconfirmed(noReadPostActionReport.result), "goal verification ran without a declared read capability")
        try check(await noReadPostActionDriver.observationCount == 0, "post-action verification reached a driver without read capability")
    }

    private static func preparationChecklistCountsRealCapabilityStates() throws {
        var checklist = PreparationChecklist.initial
        let initialItems = checklist.items
        try check(checklist.totalCount == PreparationCapability.allCases.count, "readiness items do not cover every capability")
        try check(checklist.totalCount == 7 && checklist.availableCount == 0 && !checklist.isReady, "initial readiness state is inaccurate")

        checklist.update(.crossAppReading, status: .responded, detail: "Current-app observation responded.")
        try check(checklist.availableCount == 0 && !checklist.isReady, "a response was incorrectly counted as verified capability")
        checklist.update(.crossAppReading, status: .available, detail: "Cross-app read was verified.")
        try check(checklist.availableCount == 1 && !checklist.isReady, "partial capability update produced an incorrect total")
        for capability in PreparationCapability.allCases where capability != .crossAppReading {
            let before = initialItems.first { $0.capability == capability }
            let after = checklist.items.first { $0.capability == capability }
            try check(before == after, "updating one capability changed another readiness row")
        }

        for capability in PreparationCapability.allCases {
            checklist.update(capability, status: .available, detail: "verified")
        }
        try check(checklist.isReady && checklist.availableCount == checklist.totalCount, "fully available checklist remained blocked")
        checklist.update(.modelService, status: .failed("connection failed"), detail: "Model service check failed.")
        try check(!checklist.isReady && checklist.availableCount == checklist.totalCount - 1, "failed capability was still counted as available")

        var probeChecklist = PreparationChecklist.initial
        probeChecklist.recordObservationProbe(.unavailable(.unsupported))
        try check(status(for: .crossAppReading, in: probeChecklist) == .notImplemented, "unsupported probe did not remain not implemented")
        let sourceObservation = observation()
        probeChecklist.recordObservationProbe(.available(sourceObservation))
        try check(status(for: .crossAppReading, in: probeChecklist) == .responded, "successful probe was promoted above responded")
        probeChecklist.recordObservationProbe(.unavailable(.empty(source: .screenshot)))
        try check(status(for: .crossAppReading, in: probeChecklist) == .failed("empty observation from screenshot"), "empty observation did not retain source")
        probeChecklist.recordObservationProbe(.unavailable(.failed(source: .accessibilityTree, reason: "permission denied")))
        try check(status(for: .crossAppReading, in: probeChecklist) == .failed("permission denied"), "failed probe did not retain failure reason")
        probeChecklist.recordObservationProbe(.unavailable(.cancelled))
        try check(status(for: .crossAppReading, in: probeChecklist) == .failed("permission denied"), "cancelled probe erased prior failure evidence")
        try check(probeChecklist.availableCount == 0, "cancelled probe was incorrectly counted as an available capability")

        var initialCancelledChecklist = PreparationChecklist.initial
        let initialReadStatus = status(for: .crossAppReading, in: initialCancelledChecklist)
        initialCancelledChecklist.recordObservationProbe(.unavailable(.cancelled))
        try check(status(for: .crossAppReading, in: initialCancelledChecklist) == initialReadStatus, "cancelled initial probe changed the existing readiness state")

        var respondedChecklist = PreparationChecklist.initial
        respondedChecklist.recordObservationProbe(.available(observation()))
        respondedChecklist.recordObservationProbe(.unavailable(.cancelled))
        try check(status(for: .crossAppReading, in: respondedChecklist) == .responded, "cancelled probe erased prior response evidence")
    }

    private static func stopAfterInputStartsReportsUnknownWithoutRetry() async throws {
        let driver = TestDriver(delayNanoseconds: 2_000_000_000)
        let coordinator = ExecutionCoordinator(driver: driver, authorizer: PermitAllTestAuthorizer())
        let operation = Task {
            try await coordinator.execute(
                Action(kind: .tap(elementID: "submit")),
                using: observation(),
                targetFingerprint: "submit"
            )
        }
        await driver.waitUntilPerformStarts()
        await coordinator.stop()
        let report = try await operation.value
        try check(report.receipt.delivery == .unknown, "stop during device input did not report unknown delivery")
        try check(report.result == .unconfirmed(reason: "The operation was stopped after it started; observe before taking another action."), "unknown delivery was misreported as a confirmed goal")
        try check(await driver.performCount == 1, "input was automatically repeated after unknown delivery")
    }

    private static func stopWithDriverTransportErrorReportsUnknown() async throws {
        let driver = TestDriver(delayNanoseconds: 2_000_000_000, throwsTransportFailureAfterCancellation: true)
        let coordinator = ExecutionCoordinator(driver: driver, authorizer: PermitAllTestAuthorizer())
        let operation = Task {
            try await coordinator.execute(
                Action(kind: .tap(elementID: "submit")),
                using: observation(),
                targetFingerprint: "submit"
            )
        }
        await driver.waitUntilPerformStarts()
        await coordinator.stop()
        do {
            let report = try await operation.value
            try check(report.receipt.delivery == .unknown, "transport error after input start was not reported unknown")
            try check(await driver.performCount == 1, "transport error caused input to be repeated")
        } catch {
            throw CheckFailure(description: "driver error escaped without a delivery result: \(error)")
        }
    }

    private static func segmentedInputStopsAfterCancellation() async throws {
        let driver = SegmentedInputDriver(totalSegments: 5)
        let coordinator = ExecutionCoordinator(driver: driver, authorizer: PermitAllTestAuthorizer())
        let textObservation = DeviceObservation(
            deviceID: "phone-1",
            foregroundAppID: "shop",
            revision: 7,
            source: .accessibilityTree,
            elements: [ObservedElement(identifier: "message", focusState: .focused)]
        )
        let operation = Task {
            try await coordinator.execute(
                Action(kind: .enterText(elementID: "message", text: "multi-part text")),
                using: textObservation,
                targetFingerprint: "message"
            )
        }
        await driver.waitUntilSegmentCount(2)
        await coordinator.stop()
        let report = try await operation.value
        try check(await driver.segmentCount == 2, "segmented input submitted more segments after stop")
        try check(report.receipt.delivery == .sent, "confirmed partial input was incorrectly reported as not sent or unknown")
        try check(report.receipt.detail == "Sent 2 of 5 segments before stop.", "partial delivery details were lost")
        try check(isUnconfirmed(report.result), "partial input was reported as goal achieved")
    }

    private static func textInputRequiresObservedFocus() async throws {
        let action = Action(kind: .enterText(elementID: "recipient", text: "Alex"))
        for focusState in [ElementFocusState.notFocused, .unknown] {
            let current = DeviceObservation(
                deviceID: "phone-1",
                foregroundAppID: "shop",
                revision: 7,
                source: .accessibilityTree,
                elements: [ObservedElement(identifier: "recipient", focusState: focusState)]
            )
            let driver = TestDriver()
            let coordinator = ExecutionCoordinator(driver: driver, authorizer: PermitAllTestAuthorizer())
            do {
                _ = try await coordinator.execute(action, using: current, targetFingerprint: "recipient:Alex")
                throw CheckFailure(description: "text input proceeded without confirmed field focus")
            } catch DeviceError.focusNotConfirmed(elementID: "recipient") {
                try check(await driver.performCount == 0, "unfocused text input reached the device driver")
            }
        }

        let observedFocused = DeviceObservation(
            deviceID: "phone-1",
            foregroundAppID: "shop",
            revision: 7,
            source: .accessibilityTree,
            elements: [ObservedElement(identifier: "recipient", focusState: .focused)]
        )
        let movedFocusDriver = TestDriver(
            context: DeviceContext(deviceID: "phone-1", foregroundAppID: "shop", observationRevision: 7, focusedElementID: "search")
        )
        let movedFocusCoordinator = ExecutionCoordinator(driver: movedFocusDriver, authorizer: PermitAllTestAuthorizer())
        do {
            _ = try await movedFocusCoordinator.execute(action, using: observedFocused, targetFingerprint: "recipient:Alex")
            throw CheckFailure(description: "focus change during preflight was not detected")
        } catch DeviceError.focusNotConfirmed(elementID: "recipient") {
            try check(await movedFocusDriver.performCount == 0, "input was sent after focus changed during preflight")
        }
    }

    private static func stoppedInputRemainsExclusiveUntilDriverReturns() async throws {
        let driver = HeldInputDriver()
        let coordinator = ExecutionCoordinator(driver: driver, authorizer: PermitAllTestAuthorizer())
        let current = observation()
        let first = Task {
            try await coordinator.execute(
                Action(kind: .tap(elementID: "first")),
                using: current,
                targetFingerprint: "first"
            )
        }
        await driver.waitUntilPerformStarts()
        await coordinator.stop()
        do {
            _ = try await coordinator.execute(
                Action(kind: .tap(elementID: "second")),
                using: current,
                targetFingerprint: "second"
            )
            throw CheckFailure(description: "a new input started before the stopped input returned")
        } catch DeviceError.busy {
            try check(await driver.performCount == 1, "second input reached the driver while the first was still active")
        }
        await driver.finish(receipt: ActionReceipt(delivery: .unknown, detail: "held adapter returned after stop"))
        let report = try await first.value
        try check(report.receipt.delivery == .unknown, "late driver result was not preserved as unknown")
    }

    private static func cancellationBeforeContextReturnReportsNotSent() async throws {
        let driver = HeldContextDriver(
            context: DeviceContext(deviceID: "phone-1", foregroundAppID: "mail", observationRevision: 99)
        )
        let coordinator = ExecutionCoordinator(driver: driver, authorizer: PermitAllTestAuthorizer())
        let operation = Task {
            try await coordinator.execute(
                Action(kind: .tap(elementID: "confirm")),
                using: observation(),
                targetFingerprint: "confirm"
            )
        }
        await driver.waitUntilContextStarts()
        await coordinator.stop()
        await driver.finishContext()
        let report = try await operation.value
        try check(report.receipt.delivery == .notSent, "stop during preflight was reported as delivery unknown")
        try check(await driver.performCount == 0, "input was submitted after preflight cancellation")
    }

    private static func observation(revision: UInt64 = 7) -> DeviceObservation {
        DeviceObservation(
            deviceID: "phone-1",
            foregroundAppID: "shop",
            revision: revision,
            source: .accessibilityTree,
            elements: [ObservedElement(identifier: "confirm", label: "Confirm")]
        )
    }

    // MARK: - Stage C: model request payload and sensitive-content gate

    private static func sensitiveObservation(screenshot: Data?) -> DeviceObservation {
        DeviceObservation(
            deviceID: "phone-1",
            foregroundAppID: "shop",
            revision: 7,
            source: .accessibilityTree,
            elements: [
                ObservedElement(identifier: "search", label: "搜索", value: "正常文本"),
                ObservedElement(identifier: "password", label: "密码", value: "hunter2", isSensitive: true),
                ObservedElement(identifier: "otpField", label: "验证码", value: "582913"),
                ObservedElement(identifier: "apiToken", label: "API Token", value: "sk-abc123")
            ],
            screenshotData: screenshot
        )
    }

    private static func modelRequestPayloadExcludesSensitiveContent() async throws {
        let builder = ModelRequestBuilder()
        let screenshot = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

        // Without explicit user confirmation, sensitive findings block assembly.
        guard case let .blocked(findings) = builder.assemble(
            taskDescription: "查询订单状态",
            observation: sensitiveObservation(screenshot: screenshot),
            modelIdentifier: "gpt-test",
            includeScreenshot: true,
            userConfirmedSensitiveUpload: false
        ) else {
            throw CheckFailure(description: "sensitive findings did not block request assembly")
        }
        let findingIDs = Set(findings.map { $0.elementIdentifier })
        try check(findingIDs.contains("password"), "adapter-marked password field was not flagged")
        try check(findingIDs.contains("otpField"), "verification-code label was not flagged")
        try check(findingIDs.contains("apiToken"), "credential element was not flagged")

        // Confirmation allows the remaining text, but sensitive findings still suppress the screenshot.
        guard case let .ready(payload) = builder.assemble(
            taskDescription: "查询订单状态",
            observation: sensitiveObservation(screenshot: screenshot),
            modelIdentifier: "gpt-test",
            includeScreenshot: true,
            userConfirmedSensitiveUpload: true
        ) else {
            throw CheckFailure(description: "assembly did not succeed after explicit user confirmation")
        }
        let payloadElementIDs = Set(payload.screenElements.map { $0.identifier })
        try check(payloadElementIDs == ["search"], "sensitive elements leaked into the payload: \(payloadElementIDs)")
        let payloadTexts = payload.screenElements
            .map { [$0.label, $0.value].compactMap { $0 }.joined(separator: " ") }
            .joined(separator: "\n")
        for secret in ["hunter2", "582913", "sk-abc123"] {
            try check(!payloadTexts.contains(secret), "assembled payload leaked secret \(secret)")
        }
        try check(payloadTexts.contains("正常文本"), "non-sensitive screen text was lost from the payload")
        try check(payload.taskDescription == "查询订单状态", "task description was lost from the payload")
        try check(payload.screenshotPNGData == nil, "sensitive findings did not suppress the screenshot")

        // Image upload stays off unless the user turned it on.
        guard case let .ready(textOnly) = builder.assemble(
            taskDescription: "查询订单状态",
            observation: sensitiveObservation(screenshot: screenshot),
            modelIdentifier: "gpt-test",
            includeScreenshot: false,
            userConfirmedSensitiveUpload: true
        ) else {
            throw CheckFailure(description: "text-only assembly did not succeed")
        }
        try check(textOnly.screenshotPNGData == nil, "screenshot data was retained despite image upload being off")
    }

    private static func taskHistoryOmitsFullInputTextAndSupportsDeletion() async throws {
        let secretDraft = "机密草稿内容九个字"
        let summary = ActionSummarizer.historySummary(for: Action(kind: .enterText(elementID: "message", text: secretDraft)))
        try check(summary.contains("输入文本"), "text-input step summary was missing: \(summary)")
        try check(!summary.contains(secretDraft), "history stored the raw input text")
        try check(summary.contains("9"), "history did not record the input length: \(summary)")

        let history = TaskHistoryStore()
        let record = TaskRecord(
            taskDescription: "查询订单状态",
            startedAt: Date(),
            status: .completed,
            steps: [TaskStepRecord(
                index: 1,
                actionSummary: summary,
                deliverySummary: DeliverySummarizer.summary(for: .sent),
                outcomeSummary: "目标条件已达成"
            )]
        )
        await history.add(record)
        let stored = await history.allRecords()
        try check(stored.count == 1, "history did not store the task record")
        try check(!stored[0].taskDescription.isEmpty, "stored record lost the task description")
        try check(!stored[0].steps[0].actionSummary.contains(secretDraft), "stored history leaked the raw input text")
        await history.delete(id: stored[0].id)
        try check(await history.allRecords().isEmpty, "history deletion did not remove the record")
    }

    private static func taskHistoryFilePersistenceOmitsRawInputAndAppliesRetention() async throws {
        let secretDraft = "机密草稿内容九个字"
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("xue-checks-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let history = TaskHistoryStore(
            directory: directory,
            retention: HistoryRetention(maxRecords: 2, maxAgeDays: 30)
        )
        let summary = ActionSummarizer.historySummary(for: Action(kind: .enterText(elementID: "message", text: secretDraft)))
        await history.add(TaskRecord(
            taskDescription: "查询订单状态",
            startedAt: Date(),
            status: .completed,
            steps: [TaskStepRecord(
                index: 1,
                actionSummary: summary,
                deliverySummary: DeliverySummarizer.summary(for: .sent),
                outcomeSummary: "目标条件已达成"
            )]
        ))
        // Fill beyond the retention cap so trimming must drop the oldest.
        for _ in 0..<2 {
            await history.add(TaskRecord(
                taskDescription: "填充记录",
                startedAt: Date(),
                status: .completed,
                steps: []
            ))
        }
        try check(await history.allRecords().count == 2, "retention did not cap the record count")

        let fileURL = directory.appendingPathComponent("task-history.json")
        let fileData = try Data(contentsOf: fileURL)
        let fileText = String(decoding: fileData, as: UTF8.self)
        try check(!fileText.contains(secretDraft), "persisted history file leaked the raw input text")
        try check(fileText.contains("填充记录"), "persisted history file lost its records")

        // Reload from disk: newest records survive, deletion persists.
        let reloaded = TaskHistoryStore(
            directory: directory,
            retention: HistoryRetention(maxRecords: 2, maxAgeDays: 30)
        )
        let loaded = await reloaded.allRecords()
        try check(loaded.count == 2, "reloaded history did not match the persisted records")
        try check(loaded.contains { $0.taskDescription == "填充记录" }, "reloaded history lost the newest record")
        try check(await reloaded.lastPersistenceError == nil, "persistence reported an unexpected error")
        await reloaded.delete(id: loaded[0].id)
        let afterDelete = TaskHistoryStore(
            directory: directory,
            retention: HistoryRetention(maxRecords: 2, maxAgeDays: 30)
        )
        let remaining = await afterDelete.allRecords()
        try check(remaining.count == 1, "deletion did not persist to the history file")
        try check(!remaining.contains { $0.id == loaded[0].id }, "the deleted record came back from the file")
    }

    private static func modelSettingsFilePersistenceOmitsCredential() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("xue-checks-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = ModelSettingsFileStore(directory: directory)
        try check(store.load() == nil, "settings store reported configuration without a file")
        let settings = ModelServiceSettings(
            endpointURLString: "https://model.example/v1/chat/completions",
            modelIdentifier: "gpt-test",
            includeScreenshot: false
        )
        try store.save(settings)
        let fileURL = directory.appendingPathComponent("model-settings.json")
        let fileText = String(decoding: try Data(contentsOf: fileURL), as: UTF8.self)
        for forbidden in ["sk-", "credential", "credential", "password", "apiKey", "api_key", "token"] {
            try check(!fileText.lowercased().contains(forbidden.lowercased()), "settings file contains credential-like field \(forbidden)")
        }
        let reloaded = ModelSettingsFileStore(directory: directory)
        try check(reloaded.load() == settings, "reloaded model settings did not round-trip")
        reloaded.clear()
        try check(reloaded.load() == nil, "clearing model settings did not remove the file")
    }

    /// Protocol field: legacy files decode to OpenAI chat-completions, the
    /// stored binding is the compound protocol|endpoint value, and switching
    /// either side invalidates the binding so the credential re-binds.
    private static func modelServiceProtocolSettingsRemainCompatible() throws {
        let legacyJSON = #"{"endpointURLString":"https://model.example/v1/chat/completions","modelIdentifier":"gpt-test","includeScreenshot":false}"#
        let legacy = try JSONDecoder().decode(ModelServiceSettings.self, from: Data(legacyJSON.utf8))
        try check(legacy.serviceProtocol == .openAICompletions, "legacy settings must decode as openai-completions")

        let bound = ModelServiceSettings(
            endpointURLString: "https://model.example/v1/chat/completions",
            modelIdentifier: "gpt-test",
            includeScreenshot: false,
            serviceEndpointBinding: "openai-completions|https://model.example/v1/chat/completions"
        )
        try check(bound.credentialIsBound, "matching compound binding must count as bound")
        try check(bound.serviceBindingValue == "openai-completions|https://model.example/v1/chat/completions",
                  "binding value must be protocol|endpoint")

        var switched = bound
        switched.serviceProtocol = .anthropicMessages
        try check(!switched.credentialIsBound, "protocol switch must invalidate the stored binding")
        var moved = bound
        moved.endpointURLString = "https://other.example/v1/chat/completions"
        try check(!moved.credentialIsBound, "endpoint switch must invalidate the stored binding")

        var legacyBound = bound
        legacyBound.serviceEndpointBinding = legacyBound.endpointURLString
        try check(legacyBound.credentialIsBound, "legacy bare endpoint binding must remain usable")
        var editedModel = bound
        editedModel.modelIdentifier = "another-model"
        editedModel.includeScreenshot = true
        for previous in [bound, legacyBound] {
            try check(editedModel.canReuseCredential(from: previous, hasStoredCredential: true),
                      "blank credential save must retain a bound key when only model or screenshot changes")
            try check(!switched.canReuseCredential(from: previous, hasStoredCredential: true),
                      "blank credential save must reject a real protocol change, including legacy bindings")
            try check(!moved.canReuseCredential(from: previous, hasStoredCredential: true),
                      "blank credential save must reject a real endpoint change, including legacy bindings")
            try check(!editedModel.canReuseCredential(from: previous, hasStoredCredential: false),
                      "binding metadata without a stored credential must not produce a new binding")
        }
        try check(!bound.canReuseCredential(from: nil, hasStoredCredential: true),
                  "a stored key without saved settings must not be rebound")
        for binding in [nil, "xue:credential-update-pending", "https://other.example/v1/chat/completions"] as [String?] {
            var unbound = bound
            unbound.serviceEndpointBinding = binding
            try check(!bound.canReuseCredential(from: unbound, hasStoredCredential: true),
                      "missing, pending, and mismatched bindings must require credential re-entry")
        }

        try check(ModelServiceProtocol.decoded(from: "not-a-protocol") == .openAICompletions,
                  "unknown stored protocol must fall back to the default")
        try check(ModelServiceProtocol.decoded(from: nil) == .openAICompletions,
                  "missing stored protocol must fall back to the default")
        try check(ModelServiceEndpointValidator.validatedEndpointString(from: "https://host.example//responses") == nil,
                  "empty URL path segments must be rejected")
    }

    private static func modelPlanParserRejectsUnknownShapes() throws {
        let parser = ModelPlanParser()

        let tap = try parser.parse(planBody(action: tapAction("confirm")))
        try check(tap.action == Action(kind: .tap(elementID: "confirm")), "tap action parsed incorrectly")
        try check(tap.taskComplete == false, "taskComplete flag parsed incorrectly")

        let openApp = try parser.parse(planBody(action: ["kind": "openApp", "bundleID": "app.xue.target"]))
        try check(openApp.action == Action(kind: .openApp(bundleID: "app.xue.target")), "openApp action parsed incorrectly")

        let coordinate = try parser.parse(planBody(action: ["kind": "tapCoordinate", "x": 12.0, "y": 34.0]))
        try check(coordinate.action == Action(kind: .tapCoordinate(x: 12, y: 34)), "tapCoordinate action parsed incorrectly")

        let enter = try parser.parse(planBody(action: ["kind": "enterText", "elementID": "m", "text": "你好"]))
        try check(enter.action == Action(kind: .enterText(elementID: "m", text: "你好")), "enterText action parsed incorrectly")

        let key = try parser.parse(planBody(action: ["kind": "pressKey", "key": "return"]))
        try check(key.action == Action(kind: .pressKey("return")), "pressKey action parsed incorrectly")

        let scroll = try parser.parse(planBody(action: ["kind": "scroll", "direction": "down", "amount": 0.4]))
        try check(scroll.action == Action(kind: .scroll(direction: .down, amount: 0.4)), "scroll action parsed incorrectly")

        let swipe = try parser.parse(planBody(action: [
            "kind": "swipe",
            "from": ["x": 1, "y": 2, "width": 3, "height": 4],
            "to": ["x": 5, "y": 6, "width": 3, "height": 4]
        ]))
        try check(
            swipe.action == Action(kind: .swipe(from: ElementFrame(x: 1, y: 2, width: 3, height: 4), to: ElementFrame(x: 5, y: 6, width: 3, height: 4))),
            "swipe action parsed incorrectly"
        )

        let expectation = try parser.parse(planBody(
            action: tapAction("confirm"),
            expectation: [
                "description": "订单状态显示已支付",
                "condition": ["type": "elementValueEquals", "appID": "shop", "elementID": "status", "expectedValue": "已支付"]
            ]
        ))
        try check(
            expectation.expectation == GoalExpectation(
                description: "订单状态显示已支付",
                condition: .elementValueEquals(appID: "shop", elementID: "status", expectedValue: "已支付")
            ),
            "expectation parsed incorrectly"
        )

        for (label, body) in [
            ("not JSON", Data("not json".utf8)),
            ("wrong shape", Data("[1,2]".utf8)),
            ("unknown kind", planBody(action: ["kind": "teleport"])),
            ("missing kind", planBody(action: ["elementID": "x"])),
            ("empty action without completion", planBody()),
            ("unknown condition", planBody(
                action: tapAction("confirm"),
                expectation: ["description": "d", "condition": ["type": "vibes"]]
            ))
        ] {
            do {
                _ = try parser.parse(body)
                throw CheckFailure(description: "parser accepted \(label)")
            } catch let error as ModelPlanParserError {
                switch error {
                case .invalidJSON, .invalidAction, .invalidExpectation:
                    continue
                }
            } catch let failure as CheckFailure {
                throw failure
            } catch {
                throw CheckFailure(description: "parser failed with an unexpected error for \(label): \(error)")
            }
        }
    }

    /// A corrupt settings file must behave as unconfigured AND leave the
    /// failure visible through `lastPersistenceError` (the UI surfaces it).
    private static func corruptSettingsFileReportsErrorAndBehavesAsUnconfigured() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("xue-checks-settings-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ModelSettingsFileStore(directory: directory)
        try Data("{ not valid json ".utf8).write(to: directory.appendingPathComponent("model-settings.json"), options: .atomic)
        let loaded = store.load()
        try check(loaded == nil, "corrupt settings file must load as nil")
        try check(store.lastPersistenceError?.contains("设置文件无效或读取失败") == true, "corrupt settings load did not record the error")
    }

    /// The recorded error must reset when the damage is cleared or repaired,
    /// so a stale notice never outlives the actual state.
    private static func settingsStoreErrorResetsOnClearAndSuccessfulSave() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("xue-checks-settings-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ModelSettingsFileStore(directory: directory)
        try Data("broken".utf8).write(to: directory.appendingPathComponent("model-settings.json"), options: .atomic)
        _ = store.load()
        try check(store.lastPersistenceError != nil, "expected a recorded error before clear")

        store.clear()
        try check(store.lastPersistenceError == nil, "clear did not reset the error")
        try check(store.load() == nil, "cleared store must load as nil")

        try store.save(ModelServiceSettings(endpointURLString: "https://model.example/v1/chat/completions", modelIdentifier: "m", includeScreenshot: false))
        try check(store.lastPersistenceError == nil, "successful save left an error behind")
        try check(store.load()?.modelIdentifier == "m", "saved settings did not round-trip")
    }

    /// History mirrors the settings behavior: a corrupt file starts empty and
    /// reports the damage instead of hiding it.
    private static func corruptHistoryFileReportsErrorAndStartsEmpty() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("xue-checks-history-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("[{ broken ".utf8).write(to: directory.appendingPathComponent("task-history.json"), options: .atomic)
        let store = TaskHistoryStore(directory: directory, retention: .standard)
        let records = await store.allRecords()
        try check(records.isEmpty, "corrupt history file must start empty")
        let error = await store.lastPersistenceError
        try check(error?.contains("历史文件读取失败") == true, "corrupt history load did not record the error")
    }

    // MARK: - Stage C test helpers

    private static func planBody(
        taskComplete: Bool = false,
        action: [String: Any]? = nil,
        expectation: [String: Any]? = nil
    ) -> Data {
        var object: [String: Any] = [
            "thought": "测试计划",
            "taskComplete": taskComplete,
            "summary": "测试步骤"
        ]
        if let action { object["action"] = action }
        if let expectation { object["expectation"] = expectation }
        return try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    private static func tapAction(_ elementID: String) -> [String: Any] {
        ["kind": "tap", "elementID": elementID]
    }

    private static func preparationProberMapsDeclaredCapabilitiesWithoutClaimingVerification() async throws {
        // Unavailable driver + unconfigured model: mapping must not change the initial checklist.
        let prober = PreparationProber()
        let unchanged = prober.refresh(
            checklist: PreparationChecklist.initial,
            driver: UnavailableDeviceDriver(),
            modelServiceConfigured: false
        )
        try check(unchanged == PreparationChecklist.initial, "unavailable driver mapping changed the initial checklist")
        try check(unchanged.availableCount == 0, "unavailable driver mapping claimed availability")

        // Fully capable driver: bridge rows become .responded (declared, verification pending),
        // never .available; configured model service becomes .responded as well.
        let capableDriver = TaskLoopTestDriver(elements: [])
        let mapped = prober.refresh(
            checklist: PreparationChecklist.initial,
            driver: capableDriver,
            modelServiceConfigured: true
        )
        let statusFor = { (capability: PreparationCapability) -> PreparationStatus? in
            mapped.items.first { $0.capability == capability }?.status
        }
        try check(statusFor(.automationSession) == .responded, "declared automation capability was not mapped to responded")
        try check(statusFor(.crossAppReading) == .responded, "declared reading capability was not mapped to responded")
        try check(statusFor(.deviceInput) == .responded, "declared input capability was not mapped to responded")
        try check(statusFor(.modelService) == .responded, "configured model service was not mapped to responded")
        try check(statusFor(.developerSupportFiles) == .notYetVerified, "system-state row was modified by the capability mapping")
        try check(statusFor(.pairingData) == .notYetVerified, "system-state row was modified by the capability mapping")
        try check(statusFor(.localConnection) == .notImplemented, "system-state row was modified by the capability mapping")
        try check(mapped.availableCount == 0, "declared capabilities were counted as verified availability")
        try check(!mapped.isReady, "declared capabilities made the checklist ready")
        for capability in [PreparationCapability.automationSession, .crossAppReading, .deviceInput] {
            let detail = mapped.items.first { $0.capability == capability }?.detail ?? ""
            try check(detail.contains("待完成"), "declared-capability detail did not state that verification is pending: \(detail)")
        }

        // Probe evidence wins over capability mapping: a failed observation marks the reading row failed.
        var probed = mapped
        probed.recordObservationProbe(.unavailable(.failed(source: .accessibilityTree, reason: "service closed")))
        let probedStatus = probed.items.first { $0.capability == .crossAppReading }?.status
        if case .failed = probedStatus {
        } else {
            try check(false, "observation probe did not override capability mapping: \(String(describing: probedStatus))")
        }
    }

    private static func status(for capability: PreparationCapability, in checklist: PreparationChecklist) -> PreparationStatus? {
        checklist.items.first { $0.capability == capability }?.status
    }

    private static func isUnconfirmed(_ result: GoalResult) -> Bool {
        if case .unconfirmed = result { return true }
        return false
    }

    private static func check(_ condition: Bool, _ message: String) throws {
        guard condition else { throw CheckFailure(description: message) }
    }
}

private struct CheckFailure: Error, CustomStringConvertible {
    let description: String
}

private struct PermitAllTestAuthorizer: ActionAuthorizer {
    func decision(for action: Action, using observation: DeviceObservation) -> AuthorizationDecision { .allow }
}

private struct RequireApprovalTestAuthorizer: ActionAuthorizer {
    func decision(for action: Action, using observation: DeviceObservation) -> AuthorizationDecision { .requireApproval }
}

// MARK: - Stage C test doubles

private actor TaskLoopTestDriver: DeviceDriver {
    nonisolated let capabilities: Set<DeviceCapability> = Set(DeviceCapability.allCases)
    private(set) var revision: UInt64 = 10
    private(set) var performCount = 0
    var appID = "shop"
    var contextAppID = "shop"
    var elements: [ObservedElement]
    var focusID: String?
    var receipt: ActionReceipt

    init(elements: [ObservedElement], focusID: String? = nil, receipt: ActionReceipt = ActionReceipt(delivery: .sent)) {
        self.elements = elements
        self.focusID = focusID
        self.receipt = receipt
    }

    func setContextAppID(_ appID: String) {
        contextAppID = appID
    }

    func renameElement(identifier: String, label: String) {
        guard let index = elements.firstIndex(where: { $0.identifier == identifier }) else { return }
        let old = elements[index]
        elements[index] = ObservedElement(
            identifier: old.identifier,
            label: label,
            value: old.value,
            frame: old.frame,
            visibility: old.visibility,
            focusState: old.focusState,
            isSensitive: old.isSensitive
        )
    }

    func currentContext() async throws -> DeviceContext {
        DeviceContext(
            deviceID: "phone-1",
            foregroundAppID: contextAppID,
            observationRevision: revision,
            focusedElementID: focusID
        )
    }

    func observe() async -> ObservationResult {
        revision += 1
        return .available(DeviceObservation(
            deviceID: "phone-1",
            foregroundAppID: appID,
            revision: revision,
            source: .accessibilityTree,
            elements: elements
        ))
    }

    func perform(_ action: Action, using observation: DeviceObservation) async throws -> ActionReceipt {
        performCount += 1
        return receipt
    }
}

private actor ObservationCapabilityTestDriver: DeviceDriver {
    nonisolated let capabilities: Set<DeviceCapability>
    private let result: ObservationResult
    private(set) var observationCount = 0

    init(
        capabilities: Set<DeviceCapability> = [.tap],
        result: ObservationResult = .available(DeviceObservation(
            deviceID: "phone-1",
            foregroundAppID: "shop",
            revision: 7,
            source: .accessibilityTree,
            elements: []
        ))
    ) {
        self.capabilities = capabilities
        self.result = result
    }

    func currentContext() async throws -> DeviceContext {
        DeviceContext(deviceID: "phone-1", foregroundAppID: "shop", observationRevision: 7)
    }

    func observe() async -> ObservationResult {
        observationCount += 1
        return result
    }

    func perform(_ action: Action, using observation: DeviceObservation) async throws -> ActionReceipt {
        ActionReceipt(delivery: .sent)
    }
}

private actor CancellableObservationTestDriver: DeviceDriver {
    nonisolated let capabilities: Set<DeviceCapability>
    private let result: ObservationResult
    private var didStart = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var cancellationObserved = false

    init(result: ObservationResult, capabilities: Set<DeviceCapability> = [.screenshot]) {
        self.result = result
        self.capabilities = capabilities
    }

    func waitUntilStarted() async {
        if didStart { return }
        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
        }
    }

    func currentContext() async throws -> DeviceContext {
        DeviceContext(deviceID: "phone-1", foregroundAppID: "shop", observationRevision: 7)
    }

    func observe() async -> ObservationResult {
        didStart = true
        let waiters = startWaiters
        startWaiters.removeAll()
        waiters.forEach { $0.resume() }
        do {
            try await Task.sleep(nanoseconds: 60_000_000_000)
        } catch {
            cancellationObserved = true
        }
        return result
    }

    func perform(_ action: Action, using observation: DeviceObservation) async throws -> ActionReceipt {
        ActionReceipt(delivery: .sent)
    }
}

private struct FailingInputDriver: DeviceDriver {
    let capabilities: Set<DeviceCapability> = [.tap]

    func currentContext() async throws -> DeviceContext {
        DeviceContext(deviceID: "phone-1", foregroundAppID: "shop", observationRevision: 7)
    }

    func observe() async -> ObservationResult { .unavailable(.unsupported) }

    func perform(_ action: Action, using observation: DeviceObservation) async throws -> ActionReceipt {
        throw DeviceError.unavailable("Transport unavailable before input submission.")
    }
}

private actor HeldContextDriver: DeviceDriver {
    nonisolated let capabilities: Set<DeviceCapability> = [.tap]
    private let context: DeviceContext
    private var didStart = false
    private var contextWaiters: [CheckedContinuation<Void, Never>] = []
    private var contextContinuation: CheckedContinuation<DeviceContext, Never>?
    private var count = 0

    init(context: DeviceContext) {
        self.context = context
    }

    var performCount: Int { count }

    func waitUntilContextStarts() async {
        if didStart { return }
        await withCheckedContinuation { continuation in
            contextWaiters.append(continuation)
        }
    }

    func finishContext() {
        contextContinuation?.resume(returning: context)
        contextContinuation = nil
    }

    func currentContext() async throws -> DeviceContext {
        didStart = true
        let waiters = contextWaiters
        contextWaiters.removeAll()
        waiters.forEach { $0.resume() }
        return await withCheckedContinuation { continuation in
            contextContinuation = continuation
        }
    }

    func observe() async -> ObservationResult { .unavailable(.unsupported) }

    func perform(_ action: Action, using observation: DeviceObservation) async throws -> ActionReceipt {
        count += 1
        return ActionReceipt(delivery: .sent)
    }
}

private actor HeldInputDriver: DeviceDriver {
    nonisolated let capabilities: Set<DeviceCapability> = [.tap]
    private var count = 0
    private var performWaiters: [CheckedContinuation<Void, Never>] = []
    private var resultContinuation: CheckedContinuation<ActionReceipt, Never>?

    var performCount: Int { count }

    func currentContext() async throws -> DeviceContext {
        DeviceContext(deviceID: "phone-1", foregroundAppID: "shop", observationRevision: 7)
    }

    func observe() async -> ObservationResult { .unavailable(.unsupported) }

    func waitUntilPerformStarts() async {
        if count > 0 { return }
        await withCheckedContinuation { continuation in
            performWaiters.append(continuation)
        }
    }

    func finish(receipt: ActionReceipt) {
        resultContinuation?.resume(returning: receipt)
        resultContinuation = nil
    }

    func perform(_ action: Action, using observation: DeviceObservation) async throws -> ActionReceipt {
        count += 1
        let waiters = performWaiters
        performWaiters.removeAll()
        waiters.forEach { $0.resume() }
        return await withCheckedContinuation { continuation in
            resultContinuation = continuation
        }
    }
}

private actor SegmentedInputDriver: DeviceDriver {
    nonisolated let capabilities: Set<DeviceCapability> = [.textInput]
    private let totalSegments: Int
    private var sentSegments = 0
    private var segmentCountWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    init(totalSegments: Int) {
        self.totalSegments = totalSegments
    }

    var segmentCount: Int { sentSegments }

    func waitUntilSegmentCount(_ expected: Int) async {
        if sentSegments >= expected { return }
        await withCheckedContinuation { continuation in
            segmentCountWaiters.append((expected, continuation))
        }
    }

    func currentContext() async throws -> DeviceContext {
        DeviceContext(deviceID: "phone-1", foregroundAppID: "shop", observationRevision: 7, focusedElementID: "message")
    }

    func observe() async -> ObservationResult { .unavailable(.unsupported) }

    func perform(_ action: Action, using observation: DeviceObservation) async throws -> ActionReceipt {
        for _ in 0..<totalSegments {
            try Task.checkCancellation()
            sentSegments += 1
            let ready = segmentCountWaiters.filter { sentSegments >= $0.0 }
            segmentCountWaiters.removeAll { sentSegments >= $0.0 }
            ready.forEach { $0.1.resume() }
            do {
                try await Task.sleep(nanoseconds: 60_000_000_000)
            } catch is CancellationError {
                return ActionReceipt(delivery: .sent, detail: "Sent \(sentSegments) of \(totalSegments) segments before stop.")
            }
        }
        return ActionReceipt(delivery: .sent, detail: "Sent all \(totalSegments) segments.")
    }
}

private actor TestDriver: DeviceDriver {
    nonisolated let capabilities: Set<DeviceCapability> = Set(DeviceCapability.allCases)
    private let receipt: ActionReceipt
    private let delayNanoseconds: UInt64
    private let contextDelayNanoseconds: UInt64
    private var context: DeviceContext
    private let observationResult: ObservationResult
    private let throwsTransportFailureAfterCancellation: Bool
    private var count = 0
    private var didStartContextLookup = false
    private var contextStartWaiters: [CheckedContinuation<Void, Never>] = []
    private var performStartWaiters: [CheckedContinuation<Void, Never>] = []

    init(
        context: DeviceContext = DeviceContext(deviceID: "phone-1", foregroundAppID: "shop", observationRevision: 7),
        receipt: ActionReceipt = ActionReceipt(delivery: .notSent),
        delayNanoseconds: UInt64 = 0,
        contextDelayNanoseconds: UInt64 = 0,
        observationResult: ObservationResult = .unavailable(.unsupported),
        throwsTransportFailureAfterCancellation: Bool = false
    ) {
        self.context = context
        self.receipt = receipt
        self.delayNanoseconds = delayNanoseconds
        self.contextDelayNanoseconds = contextDelayNanoseconds
        self.observationResult = observationResult
        self.throwsTransportFailureAfterCancellation = throwsTransportFailureAfterCancellation
    }

    var performCount: Int { count }

    func updateContext(_ context: DeviceContext) {
        self.context = context
    }

    func waitUntilCurrentContextStarts() async {
        if didStartContextLookup { return }
        await withCheckedContinuation { continuation in
            contextStartWaiters.append(continuation)
        }
    }

    func waitUntilPerformStarts() async {
        if count > 0 { return }
        await withCheckedContinuation { continuation in
            performStartWaiters.append(continuation)
        }
    }

    func currentContext() async throws -> DeviceContext {
        didStartContextLookup = true
        let waiters = contextStartWaiters
        contextStartWaiters.removeAll()
        waiters.forEach { $0.resume() }
        if contextDelayNanoseconds > 0 { try await Task.sleep(nanoseconds: contextDelayNanoseconds) }
        return context
    }

    func observe() async -> ObservationResult { observationResult }

    func perform(_ action: Action, using observation: DeviceObservation) async throws -> ActionReceipt {
        count += 1
        let waiters = performStartWaiters
        performStartWaiters.removeAll()
        waiters.forEach { $0.resume() }
        if delayNanoseconds > 0 {
            do {
                try await Task.sleep(nanoseconds: delayNanoseconds)
            } catch {
                if throwsTransportFailureAfterCancellation { throw TestDriverFailure.transportClosed }
                throw error
            }
        }
        return receipt
    }
}

private enum TestDriverFailure: Error {
    case transportClosed
}
