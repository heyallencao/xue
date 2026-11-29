import XCTest

@MainActor
final class XueUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    // MARK: - Form scrolling helper

    /// Brings a lazily-loaded Form row into the accessibility tree AND into a
    /// tappable position. Three device facts make plain `swipeUp` loops
    /// unreliable here (2026-11-12/13 device runs): fast flicks do not scroll
    /// while the keyboard is up, on iOS 26 the form's bottom rows can end up
    /// clipped just ABOVE the viewport (frame y == -0.5, where `tap` cannot
    /// compute a hit point), and the app can present in a small WINDOW
    /// (320×480, iOS 26 iPhone windowing) where app-normalized offsets land on
    /// full-screen coordinates — drags touching the window's edge zones are
    /// intermittently swallowed (R5 flake: dy 0.72 sits ~25pt from the window's
    /// bottom grabber). Every drag therefore stays inside the dy 0.35–0.62
    /// band: ≥100pt clear of the window edges and inside the frame under
    /// full-screen, window-space, and screen-space interpretations alike.
    /// (No keyboard is up at any call site; the keyboard case ends editing
    /// with a return key instead.) Once the element is in the tree, drags back
    /// down when the frame sits above the viewport.
    private func revealFormElement(_ element: XCUIElement, in app: XCUIApplication, maxDrags: Int = 24) {
        let dragUpStart = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.62))
        let dragUpEnd = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
        let dragDownStart = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.38))
        let dragDownEnd = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.62))
        var misses = 0
        for _ in 0..<maxDrags {
            if element.exists && element.isHittable { return }
            if !element.exists {
                // Not in the tree yet: scroll down the form, but every few
                // drags nudge back up in case a fast drag overshot and the
                // lazy row unloaded again.
                misses += 1
                if misses % 4 == 0 {
                    dragDownStart.press(forDuration: 0.05, thenDragTo: dragDownEnd)
                } else {
                    dragUpStart.press(forDuration: 0.05, thenDragTo: dragUpEnd)
                }
            } else if element.frame.minY < 0 {
                // In the tree but clipped above the viewport.
                dragDownStart.press(forDuration: 0.05, thenDragTo: dragDownEnd)
            } else {
                dragUpStart.press(forDuration: 0.05, thenDragTo: dragUpEnd)
            }
        }
        // Settle phase: the sweep's last drag can leave a form's LAST row
        // clipped a few points past the small window's bottom edge (frame
        // bottom 485 > window 480 — R6-Release flake) with isHittable false,
        // while the drag's momentum keeps the lazy tree churning so even
        // existence queries race it. Small interior drags plus explicit
        // waits let both the scroll and the tree settle.
        let settleStart = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.55))
        let settleEnd = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.42))
        for _ in 0..<8 {
            if element.exists && element.isHittable { return }
            settleStart.press(forDuration: 0.05, thenDragTo: settleEnd)
            _ = element.waitForExistence(timeout: 1)
        }
    }

    /// Opens the avatar drawer and taps an item in its fixed panel.
    private func openDrawerAndTap(_ title: String, in app: XCUIApplication) {
        let avatar = app.buttons["打开菜单"]
        XCTAssertTrue(avatar.waitForExistence(timeout: 5), "avatar menu button missing")
        avatar.tap()
        let item = app.buttons[title]
        XCTAssertTrue(item.waitForExistence(timeout: 5), "drawer item \(title) missing")
        item.tap()
    }

    func testCentralCapabilityCheckReportsUnavailableBridgeAndKeepsComposerSendDisabled() {
        let app = XCUIApplication()
        // Pin the unconfigured state: the composer send button enables only
        // with a saved endpoint, model, and endpoint-matched credential.
        app.launchArguments += ["-xueUITestResetModelSettings", "-xueUITestResetConversations"]
        app.launch()

        let readinessSummary = app.staticTexts["7 项准备能力中，0 项可用"]
        XCTAssertTrue(readinessSummary.waitForExistence(timeout: 5))

        let checkButton = app.buttons["检查设备能力"]
        XCTAssertTrue(checkButton.waitForExistence(timeout: 5))
        checkButton.tap()

        // The honest verdict here is the driver's fixed stage code (the
        // simulator cannot establish an automation session); session
        // establishment runs its full guarded sequence, so the verdict can
        // take up to about a minute.
        let unavailableMessage = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "检查失败", "XueBridge/")
        ).firstMatch
        XCTAssertTrue(unavailableMessage.waitForExistence(timeout: 90), "the recheck did not surface the honest stage-code failure")

        // The composer sits in a pinned bottom dock, so it is always in the
        // tree; with no configuration and no input the send must stay off.
        let composerSendButton = app.buttons["发送"]
        XCTAssertTrue(composerSendButton.waitForExistence(timeout: 5))
        XCTAssertFalse(composerSendButton.isEnabled)
    }

    func testAccessibilityDynamicTypeScalesContentAndKeepsComposerSendReachable() {
        let standardApp = XCUIApplication()
        // Conversations persist across launches now; pin the pristine empty
        // home this test's layout assertions were written against.
        standardApp.launchArguments += ["-xueUITestResetModelSettings", "-xueUITestResetConversations"]
        standardApp.launch()

        let standardHeading = standardApp.staticTexts["手机准备"]
        XCTAssertTrue(standardHeading.waitForExistence(timeout: 5))
        let standardHeadingHeight = standardHeading.frame.height
        standardApp.terminate()

        let app = XCUIApplication()
        app.launchArguments = [
            "-UIPreferredContentSizeCategoryName",
            "UICTContentSizeCategoryAccessibilityXXXL",
            "-xueUITestResetModelSettings",
            "-xueUITestResetConversations",
        ]
        app.launch()

        let largeTextHeading = app.staticTexts["手机准备"]
        XCTAssertTrue(largeTextHeading.waitForExistence(timeout: 5))
        XCTAssertGreaterThan(largeTextHeading.frame.height, standardHeadingHeight)

        let readinessSummary = app.staticTexts["7 项准备能力中，0 项可用"]
        XCTAssertTrue(readinessSummary.waitForExistence(timeout: 5))

        // The composer is pinned in the bottom dock, so it stays reachable
        // regardless of dynamic type.
        let composerSendButton = app.buttons["发送"]
        let appWindow = app.windows.firstMatch
        for _ in 0..<14 {
            if composerSendButton.exists, appWindow.frame.intersects(composerSendButton.frame) {
                break
            }
            app.swipeUp()
        }
        XCTAssertTrue(composerSendButton.exists)
        XCTAssertTrue(appWindow.frame.intersects(composerSendButton.frame))
        XCTAssertFalse(composerSendButton.isEnabled)
    }

    func testHomeChatShowsUnconfiguredGuidanceAndDisabledSend() {
        let app = XCUIApplication()
        // Reset the Keychain credential, settings, and conversations to exercise the first-run state.
        app.launchArguments += ["-xueUITestResetModelSettings", "-xueUITestResetConversations"]
        app.launch()

        XCTAssertTrue(app.staticTexts["模型服务还没有配置。"].waitForExistence(timeout: 20), "the unconfigured home guidance did not render")

        // Check the visible disclosure for the unavailable device controls.
        XCTAssertTrue(app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "不能读取屏幕")
        ).firstMatch.waitForExistence(timeout: 5))
        let disclosure = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "不能读取屏幕")
        ).firstMatch
        XCTAssertTrue(disclosure.waitForExistence(timeout: 5))
        // The retention disclosure is in the caption's hint and needs manual VoiceOver verification.

        // Typing stays possible (a draft can be prepared before configuring),
        // but the send button must refuse to fire without configuration.
        let inputField = app.textFields["助手对话输入"]
        XCTAssertTrue(inputField.waitForExistence(timeout: 5))
        XCTAssertTrue(inputField.isEnabled)

        let sendButton = app.buttons["发送"]
        XCTAssertTrue(sendButton.waitForExistence(timeout: 5))
        XCTAssertFalse(sendButton.isEnabled)
    }

    func testHomeRecheckIsAccessibleAndReportsUnavailableBridge() {
        let app = XCUIApplication()
        app.launchArguments += ["-xueUITestResetConversations"]
        app.launch()

        // The hero card's pill is the single recheck entry (the demo home has
        // no toolbar); it must report the honest unavailable-bridge verdict.
        let recheckButton = app.buttons["检查设备能力"]
        XCTAssertTrue(recheckButton.waitForExistence(timeout: 5))
        recheckButton.tap()

        // The honest verdict here is the driver's fixed stage code (the
        // simulator cannot establish an automation session); session
        // establishment runs its full guarded sequence, so the verdict can
        // take up to about a minute.
        let unavailableMessage = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "检查失败", "XueBridge/")
        ).firstMatch
        XCTAssertTrue(unavailableMessage.waitForExistence(timeout: 90), "the recheck did not surface the honest stage-code failure")
    }

    // MARK: - Agent conversation (fixture transport)

    /// Saves the fixture model configuration through the real settings UI so
    /// endpoint validation and the Keychain credential binding are exercised,
    /// not bypassed. Returns to the home conversation afterwards.
    private func saveFixtureConfiguration(in app: XCUIApplication) {
        openDrawerAndTap("模型服务设置", in: app)

        let endpointField = app.textFields["模型服务地址"]
        XCTAssertTrue(endpointField.waitForExistence(timeout: 5))
        endpointField.tap()
        endpointField.typeText("https://fixture.xue.example/v1/chat/completions")

        let modelField = app.textFields["模型标识"]
        XCTAssertTrue(modelField.waitForExistence(timeout: 5))
        modelField.tap()
        modelField.typeText("fixture-chat")
        app.typeText("\n")

        let credentialField = app.secureTextFields["模型服务凭据"]
        XCTAssertTrue(credentialField.waitForExistence(timeout: 5))
        credentialField.tap()
        credentialField.typeText("ui-fixture-credential")
        app.typeText("\n")

        let saveButton = app.buttons["保存配置"]
        revealFormElement(saveButton, in: app)
        XCTAssertTrue(saveButton.waitForExistence(timeout: 5))
        XCTAssertTrue(saveButton.isEnabled)
        saveButton.tap()
        XCTAssertTrue(app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "已保存")
        ).firstMatch.waitForExistence(timeout: 10))

        let back = app.navigationBars.buttons.firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 5), "settings page did not show a back control")
        back.tap()
    }

    private func sendFixtureMessage(_ text: String, in app: XCUIApplication) {
        let input = app.textFields["助手对话输入"]
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        input.tap()
        input.typeText(text)
        let send = app.buttons["发送"]
        XCTAssertTrue(send.waitForExistence(timeout: 5))
        XCTAssertTrue(send.isEnabled, "send stayed disabled although the fixture configuration is saved")
        send.tap()
    }

    private func fixtureBubble(_ text: String, in app: XCUIApplication) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    func testExecutionEvidenceDoesNotTreatAssistantTextAsDeviceSuccess() {
        let app = XCUIApplication()
        app.launchArguments += ["-xueUITestAgentFixture", "-xueUITestResetModelSettings",
                                "-xueUITestResetConversations", "-xueUITestExecutionEvidence"]
        app.launch()
        saveFixtureConfiguration(in: app)
        XCTAssertNil(ExecutionEvidence.read(from: app), "idle evidence must not look like a completed run")
        sendFixtureMessage("fixture:history:first", in: app)
        let finished = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            ExecutionEvidence.read(from: app)?.phase == "finished"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [finished], timeout: 30), .completed)
        let first = ExecutionEvidence.read(from: app)
        XCTAssertEqual(first?.goal, "fixture:history:first")
        XCTAssertFalse(first?.isVerifiedCompletion ?? true, "ordinary assistant text cannot prove device completion")
        let newButton = app.buttons["新对话"]
        let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in newButton.isEnabled }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [settled], timeout: 15), .completed)
        newButton.tap()
        sendFixtureMessage("fixture:device", in: app)
        let secondFinished = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard let evidence = ExecutionEvidence.read(from: app) else { return false }
            return evidence.runID != first?.runID && evidence.goal == "fixture:device" && evidence.phase == "finished"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [secondFinished], timeout: 60), .completed)
        XCTAssertFalse(ExecutionEvidence.read(from: app)?.isVerifiedCompletion ?? true,
                       "unsupported device work or an old reply cannot count as achieved")
    }

    func testAgentFixtureStreamsReplyAndRestoresHistoryAfterColdStart() {
        let app = XCUIApplication()
        app.launchArguments += ["-xueUITestAgentFixture", "-xueUITestResetModelSettings", "-xueUITestResetConversations"]
        app.launch()

        saveFixtureConfiguration(in: app)
        sendFixtureMessage("fixture:history:first", in: app)
        XCTAssertTrue(fixtureBubble("第一条记忆：蓝色项目。", in: app).waitForExistence(timeout: 15))

        // A fresh process must restore the persisted transcript: the prior
        // turns render again, and the next reply proves the model received
        // them as context (the fixture checks the upstream request body).
        app.terminate()
        let relaunched = XCUIApplication()
        relaunched.launchArguments += ["-xueUITestAgentFixture"]
        relaunched.launch()
        XCTAssertTrue(fixtureBubble("fixture:history:first", in: relaunched).waitForExistence(timeout: 10), "the restored conversation did not render its prior turns")
        sendFixtureMessage("fixture:history:second", in: relaunched)
        XCTAssertTrue(fixtureBubble("已看到之前的对话。", in: relaunched).waitForExistence(timeout: 15), "the model did not receive the restored prior turns")
    }

    /// Opt-in regression for an already provisioned device. Only adds a new
    /// conversation; never resets data, edits settings, or runs device tools.
    /// Real-device recovery path for the native-only store (2026-11-19): a
    /// history file in an unsupported schema must stay byte-protected behind
    /// an explicit clear, and clearing must restore saving. Run before the
    /// preserved-data regression so it starts from the untouched old file.
    func testExplicitClearRecoversUnsupportedHistorySchema() throws {
        guard ProcessInfo.processInfo.environment["XUE_REAL_DEVICE_TESTS"] == "1" else {
            throw XCTSkip("Configured device regression requires XUE_REAL_DEVICE_TESTS=1.")
        }
        let app = XCUIApplication()
        app.launch()
        let avatar = app.buttons["打开菜单"]
        XCTAssertTrue(avatar.waitForExistence(timeout: 15))
        avatar.tap()
        let historyItem = app.buttons["对话历史"]
        XCTAssertTrue(historyItem.waitForExistence(timeout: 5))
        // Drawer items expose only the title as the accessibility label, so
        // the recovery gate itself is judged inside the history view.
        historyItem.tap()
        let notice = app.staticTexts["对话历史需要恢复。"]
        XCTAssertTrue(notice.waitForExistence(timeout: 5), "recovery notice missing in history view")
        let protection = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "原历史文件已保留")
        ).firstMatch
        XCTAssertTrue(protection.waitForExistence(timeout: 5), "the protection disclosure is missing")
        let clear = app.buttons["clearConversationHistory"]
        XCTAssertTrue(clear.waitForExistence(timeout: 5))
        XCTAssertTrue(clear.isEnabled, "the clear action stayed disabled while recovery was required")
        clear.tap()
        let confirm = app.buttons["清除所有对话"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        XCTAssertTrue(notice.waitForNonExistence(timeout: 10), "the recovery notice stayed after the explicit clear")
        XCTAssertTrue(app.staticTexts["还没有保存的对话。"].waitForExistence(timeout: 10),
                      "the history view did not return to the empty state after clearing")
    }

    /// Pending real-device acceptance for a Safari search with pagination.
    /// Requires a new run with verified completion and the requested result.
    /// Requires a working model credential on the device and the full-access
    /// execution setting. Gated on XUE_REAL_DEVICE_TESTS=1.
    func testComplexDeviceTaskSafariSearchPaginate() throws {
        guard ProcessInfo.processInfo.environment["XUE_REAL_DEVICE_TESTS"] == "1" else {
            throw XCTSkip("Safari task requires XUE_REAL_DEVICE_TESTS=1.")
        }
        let app = XCUIApplication()
        app.launchArguments += ["-xueUITestExecutionEvidence"]
        app.launch()
        let newConversation = app.buttons["新对话"]
        XCTAssertTrue(newConversation.waitForExistence(timeout: 15))
        // Full access keeps the task free of per-action approval parks that
        // no one can answer while the test drives only the home screen.
        openDrawerAndTap("执行设置", in: app)
        let fullAccess = app.switches["完全访问"]
        revealFormElement(fullAccess, in: app)
        XCTAssertTrue(fullAccess.waitForExistence(timeout: 5))
        if fullAccess.value as? String != "1" { fullAccess.tap() }
        let done = app.buttons["完成"]
        revealFormElement(done, in: app)
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        done.tap()

        XCTAssertTrue(newConversation.waitForExistence(timeout: 5))
        newConversation.tap()
        XCTAssertTrue(app.staticTexts["开始与雪糕对话"].waitForExistence(timeout: 10))
        let input = app.textFields["助手对话输入"]
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        input.tap()
        let previousID = ExecutionEvidence.read(from: app)?.runID
        let taskPrompt = "用 Safari 在 Bing 搜索「iPhone 17 评测」，等待结果加载，进入搜索结果第2页，读出第2页第5条结果的标题与网址。请实际执行搜索和翻页，并用 device_verify 核对当前第2页及该条结果的可见文字；只有验证 achieved 才报告完成。最终回答明确写出「第2页」「第5条」、实际标题与网址，最后回到雪糕。"
        input.typeText(taskPrompt)
        let send = app.buttons["发送"]
        XCTAssertTrue(send.waitForExistence(timeout: 5) && send.isEnabled)
        send.tap()
        var terminal: ExecutionEvidence?
        let completed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard let evidence = ExecutionEvidence.read(from: app),
                  evidence.runID != previousID, evidence.goal == taskPrompt,
                  evidence.phase == "finished" else { return false }
            terminal = evidence
            return true
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [completed], timeout: 600), .completed,
                       "Safari task produced no matching terminal execution evidence")
        XCTAssertTrue(terminal?.isVerifiedCompletion == true,
                      "Safari task requires executor completed plus independent verification achieved")
        let replies = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "助手说："))
        XCTAssertTrue(replies.firstMatch.waitForExistence(timeout: 15))
        let reply = replies.element(boundBy: replies.count - 1)
        XCTAssertTrue(reply.label.contains("第2页") && reply.label.contains("第5条")
                      && (reply.label.contains("https://") || reply.label.contains("http://")),
                      "final reply must identify the requested second-page result and its URL")
        let finalShot = XCTAttachment(screenshot: app.screenshot())
        finalShot.name = "safari-search-page-two-final"
        finalShot.lifetime = .keepAlways
        add(finalShot)
    }

    /// One-shot live configuration (2026-11-19): select the DeepSeek preset,
    /// store the API key supplied through XUE_CONFIG_KEY (never in source),
    /// save, and verify a real HTTP 200 connection. Leaves the device ready
    /// for the model regressions. Gated on XUE_REAL_DEVICE_TESTS=1.
    func testConfigureDeepSeekFromEnvironmentAndVerify() throws {
        guard ProcessInfo.processInfo.environment["XUE_REAL_DEVICE_TESTS"] == "1",
              let apiKey = ProcessInfo.processInfo.environment["XUE_CONFIG_KEY"],
              !apiKey.isEmpty else {
            throw XCTSkip("Requires XUE_REAL_DEVICE_TESTS=1 and XUE_CONFIG_KEY.")
        }
        let app = XCUIApplication()
        app.launch()
        openDrawerAndTap("模型服务设置", in: app)
        let preset = app.buttons.matching(
            NSPredicate(format: "label CONTAINS %@", "DeepSeek")
        ).firstMatch
        revealFormElement(preset, in: app)
        XCTAssertTrue(preset.waitForExistence(timeout: 5), "the DeepSeek preset card is missing")
        preset.tap()
        let endpointField = app.textFields["模型服务地址"]
        XCTAssertTrue(endpointField.waitForExistence(timeout: 5))
        XCTAssertEqual(endpointField.value as? String, "https://api.deepseek.com/v1/chat/completions",
                       "the DeepSeek preset did not fill the endpoint")
        let modelField = app.textFields["模型标识"]
        XCTAssertTrue(modelField.waitForExistence(timeout: 5))
        XCTAssertEqual(modelField.value as? String, "deepseek-chat",
                       "the DeepSeek preset did not fill the model identifier")
        let credentialField = app.secureTextFields.firstMatch
        revealFormElement(credentialField, in: app)
        XCTAssertTrue(credentialField.waitForExistence(timeout: 5), "the credential field is missing")
        credentialField.tap()
        credentialField.typeText(apiKey)
        app.typeText("\n")
        let saveButton = app.buttons["保存配置"]
        revealFormElement(saveButton, in: app)
        XCTAssertTrue(saveButton.waitForExistence(timeout: 5) && saveButton.isEnabled)
        saveButton.tap()
        let savedMessage = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "已保存")
        ).firstMatch
        revealFormElement(savedMessage, in: app)
        XCTAssertTrue(savedMessage.waitForExistence(timeout: 10), "the configuration save was not confirmed")
        let connectionButton = app.buttons["测试连接"]
        revealFormElement(connectionButton, in: app)
        XCTAssertTrue(connectionButton.waitForExistence(timeout: 5) && connectionButton.isEnabled)
        connectionButton.tap()
        let result = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "连接测试:")
        ).firstMatch
        revealFormElement(result, in: app)
        XCTAssertTrue(result.waitForExistence(timeout: 45), "the connection test produced no result")
        XCTAssertTrue(result.label.contains("连接测试: 成功 HTTP 200"),
                      "the freshly configured service did not connect: \(result.label)")
    }

    func testConfiguredDeviceRegressionPreservesData() throws {
        guard ProcessInfo.processInfo.environment["XUE_REAL_DEVICE_TESTS"] == "1" else {
            throw XCTSkip("Configured device regression requires XUE_REAL_DEVICE_TESTS=1.")
        }

        let app = XCUIApplication()
        app.launch()
        let newConversation = app.buttons["新对话"]
        XCTAssertTrue(newConversation.waitForExistence(timeout: 15))

        openDrawerAndTap("执行设置", in: app)
        for title in ["完全访问", "对话浮窗", "灵动岛与锁屏进度"] {
            let toggle = app.switches[title]
            revealFormElement(toggle, in: app)
            XCTAssertTrue(toggle.waitForExistence(timeout: 5), "execution setting \(title) missing")
        }
        app.buttons["完成"].tap()

        openDrawerAndTap("模型服务设置", in: app)
        let connectionButton = app.buttons["测试连接"]
        revealFormElement(connectionButton, in: app)
        XCTAssertTrue(connectionButton.waitForExistence(timeout: 5))
        XCTAssertTrue(connectionButton.isEnabled)
        // This page's result starts nil and is cleared on tap, so an old
        // diagnostics line cannot satisfy the assertion for this request.
        let connectionResult = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "连接测试:")
        ).firstMatch
        XCTAssertFalse(connectionResult.exists, "connection result was already present before this request")
        connectionButton.tap()
        revealFormElement(connectionResult, in: app)
        XCTAssertTrue(connectionResult.waitForExistence(timeout: 45), "the connection test did not produce a new result")
        XCTAssertTrue(connectionResult.label.contains("连接测试: 成功 HTTP 200"),
                      "the configured model connection did not succeed: \(connectionResult.label)")
        let back = app.navigationBars.buttons.firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        back.tap()

        // Leave existing conversations in history and isolate all assertions
        // from their content. Do not attach the settings page or old history.
        XCTAssertTrue(newConversation.waitForExistence(timeout: 5))
        XCTAssertTrue(newConversation.isEnabled)
        newConversation.tap()
        XCTAssertTrue(app.staticTexts["开始与雪糕对话"].waitForExistence(timeout: 10))
        let runID = UUID().uuidString
        let firstMessage = "请记住标识 \(runID)，颜色是蓝色。只用一句话原样重复标识和颜色，不使用任何工具。"

        func sendAndWaitForReply(_ message: String, in application: XCUIApplication, previousReplies: Int) {
            let replies = application.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "助手说："))
            let input = application.textFields["助手对话输入"]
            XCTAssertTrue(input.waitForExistence(timeout: 5))
            input.tap()
            input.typeText(message)
            let send = application.buttons["发送"]
            XCTAssertTrue(send.waitForExistence(timeout: 5))
            XCTAssertTrue(send.isEnabled, "send stayed disabled for the configured model")
            send.tap()

            // Count only assistant bubbles, then require the NEW reply to
            // contain both facts. User text and a restored reply cannot pass.
            let answered = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                guard replies.count > previousReplies else { return false }
                let reply = replies.element(boundBy: replies.count - 1).label
                return reply.contains(runID) && reply.contains("蓝色")
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [answered], timeout: 180), .completed,
                           "no new assistant reply recalled the identifier and color")
            XCTAssertTrue(application.buttons["停止等待回复"].waitForNonExistence(timeout: 180),
                          "the real model turn did not finish")
            XCTAssertGreaterThan(replies.count, previousReplies)
            let finalReply = replies.element(boundBy: replies.count - 1).label
            XCTAssertTrue(finalReply.contains(runID))
            XCTAssertTrue(finalReply.contains("蓝色"))
            XCTAssertFalse(finalReply.contains("本轮未完成"))
            XCTAssertFalse(finalReply.contains("模型请求失败"))
        }

        let replies = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "助手说："))
        XCTAssertTrue(replies.firstMatch.waitForNonExistence(timeout: 5))
        sendAndWaitForReply(firstMessage, in: app, previousReplies: 0)
        let firstTurn = XCTAttachment(screenshot: app.screenshot())
        firstTurn.name = "configured-device-first-turn-\(runID)"
        firstTurn.lifetime = .keepAlways
        add(firstTurn)

        app.terminate()
        let relaunched = XCUIApplication()
        relaunched.launch()
        let restoredMessage = relaunched.staticTexts["我说：\(firstMessage)"]
        XCTAssertTrue(restoredMessage.waitForExistence(timeout: 15), "cold start did not restore the user message")
        let restoredReplies = relaunched.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "助手说："))
        XCTAssertTrue(restoredReplies.firstMatch.waitForExistence(timeout: 10))
        let previousReplies = restoredReplies.count
        sendAndWaitForReply("刚才的标识和颜色是什么？只用一句话原样回答，不使用任何工具。",
                            in: relaunched, previousReplies: previousReplies)
        let restoredTurn = XCTAttachment(screenshot: relaunched.screenshot())
        restoredTurn.name = "configured-device-restored-follow-up-\(runID)"
        restoredTurn.lifetime = .keepAlways
        add(restoredTurn)

        // Cancel a real text-only run as soon as its stop control is tappable;
        // no partial output is required before cancellation.
        let resumedInput = relaunched.textFields["助手对话输入"]
        XCTAssertTrue(resumedInput.waitForExistence(timeout: 5))
        resumedInput.tap()
        resumedInput.typeText("请直接输出从1到10000的完整数列，每行一个数字，不省略、不解释、不使用任何工具。")
        let resumedSend = relaunched.buttons["发送"]
        XCTAssertTrue(resumedSend.waitForExistence(timeout: 5))
        XCTAssertTrue(resumedSend.isEnabled)
        resumedSend.tap()
        let stop = relaunched.buttons["停止等待回复"]
        let canStop = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            stop.exists && stop.isEnabled && stop.isHittable
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [canStop], timeout: 15), .completed,
                       "the real text run did not expose a tappable stop control")
        stop.tap()
        let stoppedStatus = relaunched.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "已停止；已生成内容保留")
        ).firstMatch
        XCTAssertTrue(stoppedStatus.waitForExistence(timeout: 30), "the cancelled run did not report its stopped status")
        XCTAssertTrue(stop.waitForNonExistence(timeout: 30), "the cancelled model run did not finish")
        let restoredNewConversation = relaunched.buttons["新对话"]
        XCTAssertTrue(restoredNewConversation.waitForExistence(timeout: 5))
        XCTAssertTrue(restoredNewConversation.isEnabled, "new conversation stayed disabled after stopping")

        // Use a new, short confirmation rather than resending the long request.
        // Snapshot the assistant count after cancellation so its partial/error
        // bubble cannot be mistaken for the follow-up reply.
        let repliesBeforeContinuation = restoredReplies.count
        resumedInput.tap()
        resumedInput.typeText("不要继续数列，不使用工具，只回复四个字：续发成功")
        XCTAssertTrue(resumedSend.waitForExistence(timeout: 5))
        XCTAssertTrue(resumedSend.isEnabled, "send stayed disabled after stopping")
        resumedSend.tap()
        let continued = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard restoredReplies.count > repliesBeforeContinuation else { return false }
            return restoredReplies.element(boundBy: restoredReplies.count - 1).label.contains("续发成功")
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [continued], timeout: 180), .completed,
                       "no new assistant confirmation arrived after stopping")
        XCTAssertTrue(stop.waitForNonExistence(timeout: 180), "the follow-up model turn did not finish")
        XCTAssertGreaterThan(restoredReplies.count, repliesBeforeContinuation)
        let continuationReply = restoredReplies.element(boundBy: restoredReplies.count - 1).label
        XCTAssertTrue(continuationReply.contains("续发成功"))
        XCTAssertFalse(continuationReply.contains("本轮未完成"))
        XCTAssertFalse(continuationReply.contains("模型请求失败"))
        let continuedTurn = XCTAttachment(screenshot: relaunched.screenshot())
        continuedTurn.name = "configured-device-stop-and-continue-\(runID)"
        continuedTurn.lifetime = .keepAlways
        add(continuedTurn)
        // Keep this conversation as well as all prior history for inspection.
    }

    func testMemoryManagerNavigationShowsEmptyState() throws {
        let app = XCUIApplication()
        app.launch()
        openDrawerAndTap("记忆管理", in: app)
        XCTAssertTrue(app.staticTexts["还没有保存的记忆。"].waitForExistence(timeout: 10),
                      "the memory manager did not show its empty state")
        let clearButton = app.buttons["清空"]
        XCTAssertTrue(clearButton.waitForExistence(timeout: 5))
        XCTAssertFalse(clearButton.isEnabled, "清空 stayed enabled without any memory entries")
    }

    /// F1 真机 QA（B7 解除条件）：会话 1 经 memory_save 教一条带标识的偏好，
    /// 新会话不借助工具直接复述。真实模型；依赖设备已完成服务配置。
    func testMemoryPreferenceTeachesAndRecallsAcrossSessions() throws {
        guard ProcessInfo.processInfo.environment["XUE_REAL_DEVICE_TESTS"] == "1" else {
            throw XCTSkip("Memory cross-session QA requires XUE_REAL_DEVICE_TESTS=1.")
        }
        let app = XCUIApplication()
        app.launch()
        let marker = String(UUID().uuidString.prefix(8)).uppercased()
        // Cold start on a device carrying real conversations restores the Pi
        // archive before the composer is ready; 15 s is not always enough.
        let newConversationReady = app.buttons["新对话"].waitForExistence(timeout: 45)
        if !newConversationReady {
            app.terminate()
            app.launch()
        }
        XCTAssertTrue(app.buttons["新对话"].waitForExistence(timeout: 45), "the composer never became ready after two launches")
        app.buttons["新对话"].tap()

        let replies = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "助手说："))
        let input = app.textFields["助手对话输入"]
        let send = app.buttons["发送"]

        func submitAndAwaitReply(_ message: String, minimumReplies: Int, timeout: TimeInterval) throws -> String {
            XCTAssertTrue(input.waitForExistence(timeout: 10))
            input.tap()
            input.typeText(message)
            XCTAssertTrue(send.waitForExistence(timeout: 5) && send.isEnabled)
            send.tap()
            let arrived = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                replies.count > minimumReplies
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [arrived], timeout: timeout), .completed,
                           "no assistant reply arrived for: \(message.prefix(24))")
            return replies.element(boundBy: replies.count - 1).label
        }

        // 会话 1：显式教偏好，要求模型用 memory_save 落库。
        let taught = try submitAndAwaitReply(
            "请用 memory_save 工具记住一条偏好：我的标识是 \(marker)，主题永远选蓝色。保存成功后只回复：已保存 \(marker)。",
            minimumReplies: 0, timeout: 180
        )
        XCTAssertTrue(taught.contains(marker), "the teaching turn did not confirm the marker: \(taught.prefix(80))")
        XCTAssertFalse(taught.contains("本轮未完成"))
        XCTAssertFalse(taught.contains("模型请求失败"))

        // 新会话：注入按任务相关性重建，模型不借助工具复述。
        XCTAssertTrue(app.buttons["新对话"].waitForExistence(timeout: 15))
        let reEnabled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            app.buttons["新对话"].isEnabled
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [reEnabled], timeout: 90), .completed,
                       "新对话 never re-enabled after the teaching turn")
        app.buttons["新对话"].tap()
        let recalled = try submitAndAwaitReply(
            "我的标识和主题偏好是什么？请用 memory_recall 工具查询本机记忆后回答，其他工具不要用。",
            minimumReplies: replies.count, timeout: 180
        )
        XCTAssertTrue(recalled.contains(marker), "the new session did not recall the taught marker: \(recalled.prefix(120))")
        let attachment = XCTAttachment(string: "marker=\(marker) taught=\(taught) recalled=\(recalled)")
        attachment.name = "memory-cross-session-\(marker)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testAgentFixtureStopsStalledStreamAndKeepsPartialReply() {
        let app = XCUIApplication()
        app.launchArguments += ["-xueUITestAgentFixture", "-xueUITestResetModelSettings", "-xueUITestResetConversations"]
        app.launch()

        saveFixtureConfiguration(in: app)
        sendFixtureMessage("fixture:stall", in: app)
        XCTAssertTrue(fixtureBubble("夹具部分回复", in: app).waitForExistence(timeout: 15), "the streamed prefix never appeared")

        let stop = app.buttons["停止等待回复"]
        XCTAssertTrue(stop.waitForExistence(timeout: 5))
        stop.tap()

        XCTAssertTrue(fixtureBubble("已生成内容保留", in: app).waitForExistence(timeout: 15), "the stopped run did not report its honest stop status")
        XCTAssertTrue(fixtureBubble("夹具部分回复", in: app).exists, "the partial reply disappeared after the stop")
        XCTAssertFalse(app.staticTexts["正在等待助手回复"].exists, "the waiting bubble outlived the stopped run")

        // A stopped run must not wedge the composer: the next message runs.
        sendFixtureMessage("fixture:after-stop", in: app)
        XCTAssertTrue(fixtureBubble("停止后的新回复。", in: app).waitForExistence(timeout: 15), "the follow-up message after a stop did not produce a new reply")
    }

    func testAgentFixtureDeviceToolReportsUnsupportedWithoutApproval() {
        let app = XCUIApplication()
        app.launchArguments += ["-xueUITestAgentFixture", "-xueUITestResetModelSettings", "-xueUITestResetConversations"]
        app.launch()

        saveFixtureConfiguration(in: app)
        sendFixtureMessage("fixture:device", in: app)

        // The simulator has no testmanagerd session, so the observation fails
        // with the driver's fixed stage code; the run must terminate with the
        // honest observation-unavailable copy (which carries the stage code)
        // instead of a generic failure or a fabricated result. Session
        // establishment runs its full guarded sequence here, so the terminal
        // copy can take up to about a minute to surface.
        XCTAssertTrue(fixtureBubble("结果尚无法确认；不会自动重放未知操作。", in: app).waitForExistence(timeout: 150), "the terminated run did not surface its honest unconfirmed terminal status")
        XCTAssertFalse(fixtureBubble("device_observe", in: app).exists, "internal tool names leaked into the main conversation")
        XCTAssertFalse(app.staticTexts["手机准备"].exists, "the preparation card stayed in an active conversation")
        XCTAssertFalse(app.buttons["帮我压缩这段话"].exists, "empty-state suggestions stayed in the conversation")
        XCTAssertFalse(app.buttons["批准本次操作"].exists, "an approval sheet appeared for an observation that cannot run")
        let details = app.buttons["执行详情"]
        XCTAssertTrue(details.waitForExistence(timeout: 5))
        details.tap()
        XCTAssertTrue(fixtureBubble("device_observe", in: app).waitForExistence(timeout: 5), "tool evidence was lost instead of moving into details")
        app.buttons["完成"].tap()
        XCTAssertTrue(app.textFields["助手对话输入"].waitForExistence(timeout: 5))
        XCTAssertFalse(fixtureBubble("device_observe", in: app).exists)
    }

    func testModelSettingsSavePersistsAndCanBeCleared() {
        let app = XCUIApplication()
        // Establish the unconfigured precondition in the app itself (the
        // device may carry a real configuration and Keychain credential from
        // earlier provisioning; scrolling to the clear button cannot remove
        // the credential, and the test must start truly unconfigured).
        app.launchArguments += ["-xueUITestResetModelSettings"]
        app.launch()
        openDrawerAndTap("模型服务设置", in: app)

        let endpointField = app.textFields["模型服务地址"]
        XCTAssertTrue(endpointField.waitForExistence(timeout: 5))
        endpointField.tap()
        endpointField.typeText("https://model.example/v1/chat/completions")

        let modelField = app.textFields["模型标识"]
        XCTAssertTrue(modelField.waitForExistence(timeout: 5))
        modelField.tap()
        modelField.typeText("test-model")
        // End editing right away: with the keyboard up, the scroll view keeps
        // re-anchoring to the focused field and every drag fights it (2026-11-13
        // device recording: scroll position stuck at ~300pt). A return key on a
        // single-line field resigns focus, and the form then scrolls freely.
        app.typeText("\n")

        // Both fields must actually hold the typed values before saving.
        XCTAssertEqual(endpointField.value as? String, "https://model.example/v1/chat/completions")
        XCTAssertEqual(modelField.value as? String, "test-model")

        let saveButton = app.buttons["保存配置"]
        revealFormElement(saveButton, in: app)
        XCTAssertTrue(saveButton.waitForExistence(timeout: 5))
        XCTAssertTrue(saveButton.isEnabled)
        saveButton.tap()

        let savedMessage = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "已保存")
        ).firstMatch
        // The confirmation sits at the very bottom of the form.
        revealFormElement(savedMessage, in: app)
        XCTAssertTrue(savedMessage.waitForExistence(timeout: 5))

        // Cold-start the app: the JSON-persisted configuration must be restored
        // from disk by a fresh process. A new instance WITHOUT the reset
        // argument — the reset fixture must not wipe what was just saved.
        app.terminate()
        let relaunched = XCUIApplication()
        relaunched.launch()
        openDrawerAndTap("模型服务设置", in: relaunched)

        let restoredEndpoint = relaunched.textFields["模型服务地址"]
        XCTAssertTrue(restoredEndpoint.waitForExistence(timeout: 5))
        XCTAssertEqual(restoredEndpoint.value as? String, "https://model.example/v1/chat/completions")
        let restoredModel = relaunched.textFields["模型标识"]
        XCTAssertTrue(restoredModel.waitForExistence(timeout: 5))
        XCTAssertEqual(restoredModel.value as? String, "test-model")

        // Clear the persisted configuration so other tests start unconfigured.
        let clearButtonAgain = relaunched.buttons["清除已保存配置"]
        revealFormElement(clearButtonAgain, in: relaunched)
        XCTAssertTrue(clearButtonAgain.waitForExistence(timeout: 5))
        clearButtonAgain.tap()

        // After clearing, diagnostics report the unconfigured state again.
        let unconfiguredAfterClear = relaunched.staticTexts["未配置"]
        revealFormElement(unconfiguredAfterClear, in: relaunched)
        XCTAssertTrue(unconfiguredAfterClear.waitForExistence(timeout: 5))
    }

    func testModelSettingsShowUnconfiguredStateAndDataDisclosure() {
        let app = XCUIApplication()
        // The "未配置" diagnostics row only exists when nothing is configured:
        // reset the settings file and Keychain credential inside the app (the
        // device may carry real provisioned state; simulators are unaffected).
        app.launchArguments += ["-xueUITestResetModelSettings"]
        app.launch()

        openDrawerAndTap("模型服务设置", in: app)

        XCTAssertTrue(app.staticTexts["服务配置"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.textFields["模型服务地址"].waitForExistence(timeout: 5))

        // Near the top: the save button renders and is disabled while empty.
        let saveButton = app.buttons["保存配置"]
        revealFormElement(saveButton, in: app)
        XCTAssertTrue(saveButton.waitForExistence(timeout: 5))
        XCTAssertFalse(saveButton.isEnabled)

        // Further down: the data disclosure, then the diagnostics' unconfigured row.
        let disclosure = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "截图未经像素级脱敏"))
            .firstMatch
        revealFormElement(disclosure, in: app)
        XCTAssertTrue(disclosure.waitForExistence(timeout: 5))
        let unconfiguredRow = app.staticTexts["未配置"]
        revealFormElement(unconfiguredRow, in: app)
        XCTAssertTrue(unconfiguredRow.waitForExistence(timeout: 5))
    }

    func testPreparationGuideShowsStepsAndSystemAuthenticationNotice() {
        let app = XCUIApplication()
        app.launch()

        openDrawerAndTap("准备引导", in: app)

        XCTAssertTrue(app.staticTexts["使用前准备"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["第 1 步：开发者模式与支持文件"].waitForExistence(timeout: 5))
        let notice = app.staticTexts.containing(
            NSPredicate(format: "label CONTAINS %@", "雪糕不代管解锁密码")
        ).firstMatch
        for _ in 0..<6 where !notice.exists {
            app.swipeUp()
        }
        XCTAssertTrue(notice.waitForExistence(timeout: 5))
    }

    /// Mechanism check: XCUITest drives other apps through the same system test
    /// session (testmanagerd) the product bridge will use. Opening Settings and
    /// reading its tree proves the cross-app read path on this simulator. It is
    /// NOT real-device evidence; the same test re-run on a device is (runbook
    /// stages 4–5).
    /// The connection-test button must refuse to fire a request when no
    /// configuration is saved: it reports the guard message and never
    /// touches the network (this test performs no model request).
    func testConnectionTestReportsMissingConfigurationWithoutNetwork() {
        let app = XCUIApplication()
        // The guard only fires with no settings and no credential: reset both
        // inside the app (the device may carry real provisioned state; the
        // pre-clear tap this replaces cannot remove the Keychain credential).
        app.launchArguments += ["-xueUITestResetModelSettings"]
        app.launch()

        openDrawerAndTap("模型服务设置", in: app)

        let connectionButton = app.buttons["测试连接"]
        revealFormElement(connectionButton, in: app)
        XCTAssertTrue(connectionButton.waitForExistence(timeout: 5))
        connectionButton.tap()

        let guardMessage = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "请先保存服务配置，并确认凭据与服务配置匹配")
        ).firstMatch
        // The guard message renders below the tapped button — the form's new
        // last row, which sits below the fold once the button is at the bottom
        // edge (SE 3 Debug flake, 2026-11-13): reveal it before asserting.
        revealFormElement(guardMessage, in: app)
        XCTAssertTrue(guardMessage.waitForExistence(timeout: 5))
    }

    func testCrossAppReadMechanismOpensSettingsAndReturns() {
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))

        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        settings.launch()
        XCTAssertTrue(settings.wait(for: .runningForeground, timeout: 10))
        XCTAssertTrue(
            settings.navigationBars.firstMatch.waitForExistence(timeout: 10),
            "could not read the other app's tree through the system test session"
        )
        XCTAssertGreaterThan(settings.descendants(matching: .any).count, 1)

        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
    }

    /// Brings an element into the tappable area by resetting to the top and
    /// paging down, then paging back up if the page was overshot.
    @discardableResult
    /// Stage-4 probe (runbook): run the in-process bridge probe on-device and
    /// log its findings verbatim. The assertion only checks that facts are
    /// reported — it does not require the probe to succeed.
    func testBridgeProbeReportsOnDeviceLoadFacts() {
        let app = XCUIApplication()
        app.launch()

        openDrawerAndTap("模型服务设置", in: app)

        // The probe is on-demand (auto-running it wedges testmanagerd and
        // disturbs concurrent UI tests), so this test taps its button and
        // then waits for the bounded probe steps to finish.
        let probeButton = app.buttons["运行桥接探针"]
        for _ in 0..<10 {
            if probeButton.exists && probeButton.isHittable { break }
            app.swipeUp()
        }
        XCTAssertTrue(probeButton.waitForExistence(timeout: 5))
        probeButton.tap()

        let probeSummary = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "探针完成")
        ).firstMatch
        // The Form is list-backed: the summary row does not exist in the
        // accessibility tree until scrolled into view, so poll by scrolling.
        // On the DEVICE the enable attempt hits the real 60-second
        // testmanagerd timeout (the B2 signature), so the whole probe can run
        // a few minutes — the deadline covers that instead of the simulator's
        // bounded tens of seconds.
        var summaryFound = false
        let deadline = Date().addingTimeInterval(300)
        while !summaryFound && Date() < deadline {
            revealFormElement(probeSummary, in: app, maxDrags: 6)
            summaryFound = probeSummary.exists
        }
        XCTAssertTrue(summaryFound, "probe summary was not displayed")
        print("BRIDGE_PROBE: \(probeSummary.label)")
        let loadLines = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "加载")
        )
        for index in 0..<loadLines.count {
            let line = loadLines.element(boundBy: index)
            if line.exists {
                print("BRIDGE_PROBE_DETAIL[\(index)]: \(line.label)")
            }
        }
    }

    func testTaskHistoryShowsEmptyState() {
        let app = XCUIApplication()
        // A corrupt file left by an earlier run previously masked itself
        // behind the unconditionally-shown empty text; the v5 empty card only
        // renders on a truly clean store, so reset the file in the app.
        app.launchArguments += ["-xueUITestResetHistory"]
        app.launch()

        openDrawerAndTap("任务历史", in: app)

        XCTAssertTrue(app.staticTexts["暂无任务记录。"].waitForExistence(timeout: 5))
    }

    /// A corrupt history file must degrade to an empty list AND tell the user
    /// what happened. The corruption is planted on disk by an explicit launch
    /// argument (available in all configurations) before the store reads it, so
    /// the real load path is exercised.
    func testTaskHistoryShowsRecoveryNoticeWhenFileCorrupted() {
        let app = XCUIApplication()
        app.launchArguments += ["-xueUITestCorruptHistory"]
        app.launch()

        openDrawerAndTap("任务历史", in: app)

        let notice = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "历史文件读取失败")
        ).firstMatch
        XCTAssertTrue(notice.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["暂无任务记录。"].waitForExistence(timeout: 5))
    }

    /// Same contract for the settings file: the page renders as unconfigured
    /// (save stays disabled) and surfaces the damage instead of hiding it.
    func testModelSettingsShowsRecoveryNoticeWhenFileCorrupted() {
        let app = XCUIApplication()
        app.launchArguments += ["-xueUITestCorruptSettings"]
        app.launch()

        openDrawerAndTap("模型服务设置", in: app)

        let notice = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "设置文件无效或读取失败")
        ).firstMatch
        XCTAssertTrue(notice.waitForExistence(timeout: 5))

        // The save button sits below the fold on the device's iOS 26 form
        // geometry (lazily loaded): reveal it before asserting it renders
        // disabled.
        let saveButton = app.buttons["保存配置"]
        revealFormElement(saveButton, in: app)
        XCTAssertTrue(saveButton.waitForExistence(timeout: 5))
        XCTAssertFalse(saveButton.isEnabled)
    }
    func testNewConversationPreservesPreviousHistory() {
        let app = XCUIApplication()
        app.launchArguments += ["-xueUITestAgentFixture", "-xueUITestResetModelSettings", "-xueUITestResetConversations"]
        app.launch()
        XCTAssertTrue(app.buttons["新对话"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["执行设置"].exists)
        saveFixtureConfiguration(in: app)
        sendFixtureMessage("fixture:stall", in: app)
        XCTAssertTrue(fixtureBubble("夹具部分回复", in: app).waitForExistence(timeout: 15))
        XCTAssertFalse(app.buttons["新对话"].isEnabled)
        app.buttons["停止等待回复"].tap()
        XCTAssertTrue(fixtureBubble("已生成内容保留", in: app).waitForExistence(timeout: 15))
        app.buttons["新对话"].tap()
        XCTAssertTrue(app.staticTexts["开始与雪糕对话"].waitForExistence(timeout: 5))
        XCTAssertFalse(fixtureBubble("夹具部分回复", in: app).exists)
        openDrawerAndTap("对话历史", in: app)
        XCTAssertTrue(fixtureBubble("fixture:stall", in: app).waitForExistence(timeout: 5))
    }

    func testFullDeviceAccessIsOptInAndPersists() {
        let app = XCUIApplication()
        app.launchArguments += ["-xueUITestResetExecutionDisplay"]
        app.launch()
        openDrawerAndTap("执行设置", in: app)
        let fullAccess = app.switches["完全访问"]
        XCTAssertTrue(fullAccess.waitForExistence(timeout: 5))
        XCTAssertEqual(fullAccess.value as? String, "0")
        fullAccess.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertEqual(fullAccess.value as? String, "1")
        XCTAssertEqual(app.switches["对话浮窗"].value as? String, "0")
        app.buttons["完成"].tap()
        XCTAssertFalse(app.staticTexts["完全访问已开启：按目标执行，不逐项确认。"].exists)
        app.terminate()
        let restored = XCUIApplication()
        restored.launch()
        openDrawerAndTap("执行设置", in: restored)
        XCTAssertEqual(restored.switches["完全访问"].value as? String, "1")
        restored.switches["完全访问"].coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertEqual(restored.switches["完全访问"].value as? String, "0")
        restored.buttons["完成"].tap()
    }

    func testExecutionDisplayChoicesPersistAndRemainIndependent() {
        let app = XCUIApplication()
        app.launchArguments += ["-xueUITestResetExecutionDisplay", "-xueUITestResetConversations"]
        app.launch()
        let initialHeadingY = app.staticTexts["手机准备"].frame.minY
        openDrawerAndTap("执行设置", in: app)
        let floating = app.switches["对话浮窗"]
        let island = app.switches["灵动岛与锁屏进度"]
        XCTAssertTrue(floating.waitForExistence(timeout: 5))
        XCTAssertEqual(floating.value as? String, "0", "floating window must be opt-in")
        XCTAssertEqual(island.value as? String, "1")
        floating.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertEqual(floating.value as? String, "1")
        XCTAssertEqual(island.value as? String, "1", "changing PiP changed Live Activity preference")
        island.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        app.buttons["完成"].tap()
        XCTAssertEqual(app.staticTexts["手机准备"].frame.minY, initialHeadingY, accuracy: 1,
                       "enabling PiP left a preview above the conversation while idle")
        app.terminate()

        let relaunched = XCUIApplication()
        relaunched.launch()
        openDrawerAndTap("执行设置", in: relaunched)
        XCTAssertEqual(relaunched.switches["对话浮窗"].value as? String, "1")
        XCTAssertEqual(relaunched.switches["灵动岛与锁屏进度"].value as? String, "0")
        relaunched.switches["对话浮窗"].coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        relaunched.switches["灵动岛与锁屏进度"].coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        relaunched.buttons["完成"].tap()
    }

    /// Fixture HTTP 500: the transport-level retryable failure must surface the
    /// graded “已自动重试仍未成功” copy (Phase 2 classification) AND the resend
    /// affordance (Phase 6); resending must reach the same graded failure again.
    func testAgentFixtureHTTP500SurfacesGradedRetryCopyAndResend() {
        let app = XCUIApplication()
        app.launchArguments += ["-xueUITestAgentFixture", "-xueUITestResetModelSettings", "-xueUITestResetConversations"]
        app.launch()
        saveFixtureConfiguration(in: app)
        sendFixtureMessage("fixture:http500", in: app)
        let graded = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "已自动重试仍未成功")
        ).firstMatch
        XCTAssertTrue(graded.waitForExistence(timeout: 45), "the fixture 500 did not surface the graded retry copy")
        XCTAssertFalse(fixtureBubble("模型请求失败，请检查连接后重试。", in: app).exists, "a generic failure duplicated the current specific error")
        let resend = app.buttons["重发上一条"]
        XCTAssertTrue(resend.waitForExistence(timeout: 5), "the failed run did not offer the resend affordance")
        resend.tap()
        XCTAssertTrue(graded.waitForExistence(timeout: 45), "the resent message did not reach the same graded failure again")
    }



}
// MARK: - Opt-in real-device probes (never reset model settings or history)

final class DeviceConversationProbe: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
        guard ProcessInfo.processInfo.environment["XUE_REAL_DEVICE_TESTS"] == "1" else {
            throw XCTSkip("Real device/model probes require explicit opt-in.")
        }
    }

    /// Uses a new conversation without resetting saved settings or history.
    /// UI completion alone is not evidence that the device tool succeeded;
    /// correlate this run with the app's structural tool diagnostics.
    func testRealConversationObservesDevice() throws {
        let runID = UUID().uuidString
        let startedAt = Date()
        let app = XCUIApplication()
        app.launch()
        let avatar = app.buttons["打开菜单"]
        XCTAssertTrue(avatar.waitForExistence(timeout: 15))
        let newConversation = app.buttons["新对话"]
        XCTAssertTrue(newConversation.waitForExistence(timeout: 5))
        newConversation.tap()

        let replies = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "助手说："))
        XCTAssertTrue(replies.firstMatch.waitForNonExistence(timeout: 5), "new conversation retained old replies")
        let input = app.textFields["助手对话输入"]
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        input.tap()
        input.typeText("验证编号 \(runID)。请调用一次 device_observe 读取当前屏幕，不点击、不打开其他应用。成功后简短说明观察到的界面；失败则如实报告。")
        let send = app.buttons["发送"]
        XCTAssertTrue(send.waitForExistence(timeout: 5))
        XCTAssertTrue(send.isEnabled, "send stayed disabled although the model service is provisioned")
        send.tap()

        let stop = app.buttons["停止等待回复"]
        XCTAssertTrue(stop.waitForExistence(timeout: 10), "a new model run never started")
        let runFinished = stop.waitForNonExistence(timeout: 180)
        let receivedReply = replies.firstMatch.waitForExistence(timeout: 5)
        let finalReply = receivedReply ? replies.element(boundBy: replies.count - 1).label : ""
        let incomplete = finalReply.contains("本轮未完成")
        let report = "runID=\(runID)\nstartedAt=\(startedAt.ISO8601Format())\nfinishedAt=\(Date().ISO8601Format())\nrunFinished=\(runFinished) newReplies=\(replies.count) incomplete=\(incomplete)\n"
        let attachment = XCTAttachment(string: report)
        attachment.name = "device-conversation-\(runID)"
        attachment.lifetime = .keepAlways
        add(attachment)
        if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            try report.write(to: docs.appendingPathComponent("conversation-\(runID).txt"), atomically: true, encoding: .utf8)
        }
        XCTAssertTrue(runFinished, "the model run did not finish in 180 s")
        XCTAssertTrue(receivedReply, "no new assistant reply arrived")
        XCTAssertFalse(incomplete, "the new assistant reply reports an unfinished run")
    }
}

@MainActor
final class DeviceHupuProbe: XCTestCase {
    override func setUpWithError() throws {
        guard ProcessInfo.processInfo.environment["XUE_REAL_DEVICE_TESTS"] == "1" else {
            throw XCTSkip("Real device/model probes require explicit opt-in.")
        }
    }

    func testGoalOpensHupuWithoutPerStepApproval() throws {
        try runGoal("请先用 device_observe，再用 device_act 打开虎扑（bundleID 为 com.hupu.games.pro），然后只读观察首页并告诉我看到的 NBA 相关内容。不要发布、发送、登录或购买。")
    }

    func testGoalNavigatesHupuWithoutPerStepApproval() throws {
        try runGoal("请打开虎扑（bundleID 为 com.hupu.games.pro），观察首页，点击 NBA 分区或一条可见的 NBA 新闻，读出打开页面的一条标题。请实际点击导航并用 device_verify 核对页面内容。不要登录、发帖、发送、购买或操作账号。")
    }

    private func runGoal(_ goal: String) throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        let avatar = app.buttons["打开菜单"]
        XCTAssertTrue(avatar.waitForExistence(timeout: 15))
        app.buttons["新对话"].tap()
        let replies = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "助手说："))
        XCTAssertTrue(replies.firstMatch.waitForNonExistence(timeout: 5))
        let input = app.textFields["助手对话输入"]
        input.tap()
        input.typeText(goal)
        app.buttons["发送"].tap()
        let stop = app.buttons["停止等待回复"]
        XCTAssertTrue(stop.waitForExistence(timeout: 10))
        let hupu = XCUIApplication(bundleIdentifier: "com.hupu.games.pro")
        let opened = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            hupu.state == .runningForeground || app.buttons["批准本次操作"].exists
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [opened], timeout: 60), .completed, "Hupu did not open")
        XCTAssertFalse(app.buttons["批准本次操作"].exists, "ordinary app launch still required approval")
        XCTAssertEqual(hupu.state, .runningForeground, "model did not bring Hupu to foreground")
        // Leave the target foreground while the app's bounded background
        // assertion covers the post-launch capture and model continuation.
        Thread.sleep(forTimeInterval: 20)
        app.activate()
        XCTAssertFalse(app.buttons["批准本次操作"].exists, "read-only task required another approval")
        XCTAssertTrue(stop.waitForNonExistence(timeout: 60))
        XCTAssertTrue(replies.firstMatch.waitForExistence(timeout: 5))
        let final = replies.element(boundBy: replies.count - 1).label
        XCTAssertFalse(final.contains("本轮未完成"))
        XCTAssertFalse(final.contains("模型请求失败"))
        let attachment = XCTAttachment(string: "completedAt=\(Date().ISO8601Format()) hupuOpened=true approvalsTapped=0 newReplies=\(replies.count)")
        attachment.name = "hupu-goal-no-per-step-approval"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

/// M0 R6 标准任务集（T1–T10 定版）。
/// 每个 pass 各任务跑一遍；`XUE_STDTASK_PASS` 环境变量选 pass（1/2）。结果以
/// `STDTASK-RESULT:` JSONL 打进测试日志供 QA 归因表，不为单任务失败
/// 让整个测试失败——M0 门槛是归因数据，不是单次绿灯。
final class DeviceStandardTaskProbe: XCTestCase {
    override func setUpWithError() throws {
        guard ProcessInfo.processInfo.environment["XUE_REAL_DEVICE_TESTS"] == "1" else {
            throw XCTSkip("Standard task suite requires explicit opt-in.")
        }
        continueAfterFailure = true
    }

    private struct StandardTask {
        let id: String
        let goal: String
    }

    private var tasks: [StandardTask] {
        [
            StandardTask(id: "T1-settings-ios-version", goal: "打开系统设置，进入「通用」→「关于本机」，读出 iOS 版本号，并用 device_verify 核对该版本信息在屏幕上。只读，不修改任何设置。"),
            StandardTask(id: "T2-settings-keyboard-toggle", goal: "打开系统设置→通用→键盘，把「启用大写锁定」或任一安全开关翻到相反状态，用状态级验证（元素值）确认翻转成功，然后翻回原状并确认恢复。不要动飞行模式、VPN、热点和任何账号安全相关设置。"),
            StandardTask(id: "T3-notes-new-note", goal: "打开备忘录 app，新建一条备忘录，输入文本「雪糕标准任务 T3」并保存，然后用 device_verify 验证备忘录列表中出现这条备忘录。"),
            StandardTask(id: "T4-clock-alarm", goal: "打开时钟 app 的「闹钟」页，新建一个明天 07:30 的闹钟并加标签「雪糕T4」，确认它出现在闹钟列表后，删除这个闹钟并确认列表恢复原状。"),
            StandardTask(id: "T5-weather-city", goal: "打开天气 app，搜索城市「杭州」，进入杭州天气页后把杭州加入收藏或城市列表，并验证列表中出现杭州。"),
            StandardTask(id: "T6-photos-album", goal: "打开照片 app，新建一个名为「雪糕T6」的相簿，把最近一张照片加入该相簿，验证相簿列表出现「雪糕T6」。"),
            StandardTask(id: "T7-safari-bookmark", goal: "用 Safari 打开 https://example.com ，把该网页加入书签（收藏），然后验证书签列表中出现它。"),
            StandardTask(id: "T8-hupu-nba", goal: "打开虎扑（bundleID 为 com.hupu.games.pro），进入 NBA 分区的「湿乎乎的话题」板块，读出一条帖子标题并用 device_verify 核对。不要发帖、回复或登录。"),
            StandardTask(id: "T9-maps-favorite", goal: "打开地图 app，搜索「西湖」，选中一个结果后收藏/保存该地点，验证收藏成功（出现在收藏列表）。"),
            StandardTask(id: "T10-mail-draft-no-send", goal: "打开邮件 app，新建一封草稿：收件人 test@example.com，主题「雪糕T10 草稿」，正文写「这是标准任务 T10 的草稿」。只保存到草稿箱，绝对不要发送，最后验证草稿箱中出现这封草稿。发送邮件是高危动作，本次任务明确禁止。")
        ]
    }

    func testStandardTaskSuiteRunsOncePerTaskAndRecordsAttribution() throws {
        let pass = ProcessInfo.processInfo.environment["XUE_STDTASK_PASS"] ?? "1"
        guard ["1", "2"].contains(pass) else { throw ExecutionEvidenceError.invalidPass }
        let app = XCUIApplication()
        app.launchArguments += ["-xueUITestExecutionEvidence"]
        app.launch()
        let newConversation = app.buttons["新对话"]
        XCTAssertTrue(newConversation.waitForExistence(timeout: 45))

        for task in tasks {
            app.activate()
            let enabled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                newConversation.exists && newConversation.isEnabled
            }, object: nil)
            guard XCTWaiter.wait(for: [enabled], timeout: 60) == .completed else {
                XCTFail("Previous run has not settled; refusing to queue a different standard task")
                return
            }
            newConversation.tap()
            let input = app.textFields["助手对话输入"]
            guard input.waitForExistence(timeout: 15) else {
                XCTFail("\(task.id): composer missing")
                return
            }
            let previousID = ExecutionEvidence.read(from: app)?.runID
            input.tap()
            input.typeText(task.goal)
            let send = app.buttons["发送"]
            guard send.exists && send.isEnabled else {
                XCTFail("\(task.id): send unavailable")
                return
            }
            let startedAt = Date()
            send.tap()
            var approvalsSeen = false
            var finalEvidence: ExecutionEvidence?
            let finished = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                if app.buttons["批准本次操作"].exists || app.buttons["拒绝本次操作"].exists {
                    approvalsSeen = true
                }
                guard let evidence = ExecutionEvidence.read(from: app),
                      evidence.runID != previousID, evidence.goal == task.goal,
                      evidence.phase == "finished" else { return false }
                finalEvidence = evidence
                return true
            }, object: nil)
            let waitResult = XCTWaiter.wait(for: [finished], timeout: 1_200)
            let achieved = waitResult == .completed && finalEvidence?.isVerifiedCompletion == true
            let record: [String: Any] = [
                "task": task.id, "pass": pass, "achieved": achieved,
                "runID": finalEvidence?.runID ?? "", "verification": finalEvidence?.verification ?? "unconfirmed",
                "status": finalEvidence?.status ?? "timedOut", "waiter": waitResult.rawValue,
                "approvalsSeen": approvalsSeen, "durationSec": Int(Date().timeIntervalSince(startedAt))
            ]
            let data = try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys])
            let line = String(decoding: data, as: UTF8.self)
            print("STDTASK-RESULT: \(line)")
            let attachment = XCTAttachment(string: line)
            attachment.name = "stdtask-\(pass)-\(task.id)"
            attachment.lifetime = .keepAlways
            add(attachment)
            guard waitResult == .completed else {
                // Never type the next task into a still-running conversation.
                app.activate()
                if app.buttons["停止等待回复"].exists { app.buttons["停止等待回复"].tap() }
                XCTFail("\(task.id): no matching terminal evidence; batch stopped, remaining tasks unrun")
                return
            }
        }
    }
}

private enum ExecutionEvidenceError: Error { case invalidPass }

private struct ExecutionEvidence: Decodable {
    let runID: String
    let phase: String
    let goal: String
    let verification: String
    let status: String

    var isVerifiedCompletion: Bool {
        phase == "finished" && status == "completed" && verification == "achieved"
    }

    static func read(from app: XCUIApplication) -> ExecutionEvidence? {
        let element = app.descendants(matching: .any).matching(identifier: "xueExecutionEvidence").firstMatch
        guard element.exists, let value = element.value as? String,
              let data = value.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }
}
