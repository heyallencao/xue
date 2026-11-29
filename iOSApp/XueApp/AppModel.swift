import Foundation
import UIKit
import Observation
import XueCore
import XueAgent

@MainActor
@Observable
final class AppModel {
    var taskText = ""
    var isChecking = false
    var statusMessage: String?
    var provisioningWarning: String?
    var checklist = PreparationChecklist.initial
    let floatingWindow = ConversationFloatingWindow()
    var fullDeviceAccessEnabled = UserDefaults.standard.bool(forKey: "fullDeviceAccessEnabled") {
        didSet {
            UserDefaults.standard.set(fullDeviceAccessEnabled, forKey: "fullDeviceAccessEnabled")
            authorizer.fullAccessEnabled = fullDeviceAccessEnabled
        }
    }
    private(set) var showsFloatingSource = false
    var floatingConversationEnabled = UserDefaults.standard.bool(forKey: "floatingConversationEnabled") {
        didSet {
            UserDefaults.standard.set(floatingConversationEnabled, forKey: "floatingConversationEnabled")
            if !floatingConversationEnabled { dismissFloatingForForeground() }
            else {
                floatingWindow.attach()
                if chat.isRunning { startFloatingConversation() }
            }
        }
    }
    var liveProgressEnabled = UserDefaults.standard.object(forKey: "liveProgressEnabled") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(liveProgressEnabled, forKey: "liveProgressEnabled")
            syncExecutionPresentation()
        }
    }
    var executionNotice: String?
    var liveProgressNotice: String? { progressActivity.notice }
    var conversationReturnRequest: UUID?
    @ObservationIgnored private let progressActivity = TaskProgressActivity()
    @ObservationIgnored private var presentationWasRunning = false
    @ObservationIgnored private var runHadDeviceTools = false
    @ObservationIgnored private var initialToolCount = 0
    @ObservationIgnored private var lastDiagnosticPhase = ""

    var executionPhase: String {
        if chat.isStopping { return "正在停止…" }
        if interaction.prompt != nil { return "等待确认，请返回对话" }
        if let tool = chat.toolStatus { return tool }
        if chat.isRunning { return "正在回复…" }
        switch chat.conversation.status {
        case .failed: return "本轮未完成"
        case .stopped, .interrupted: return "本轮已停止"
        case .ready: return "本轮已结束"
        case .running: return "运行已中断"
        }
    }

    var floatingContent: FloatingConversationContent {
        let entries = chat.conversation.visibleEntries
        let userIndex = entries.lastIndex(where: { $0.role == .user })
        let question = userIndex.map { entries[$0].text } ?? ""
        let reply = userIndex.flatMap { index in
            entries.suffix(from: index + 1).last(where: { $0.role == .assistant })?.text
        }
        return FloatingConversationContent(phase: executionPhase, question: question,
            reply: interaction.prompt != nil ? "返回雪糕确认后继续。"
                : !chat.streamingText.isEmpty ? chat.streamingText
                : reply ?? (chat.isRunning ? "正在处理你的目标…" : "发送目标后，在这里查看对话与执行进度。"))
    }

    private func syncExecutionPresentation() {
        if chat.isRunning && !presentationWasRunning {
            initialToolCount = chat.conversation.visibleEntries.filter { $0.role == .tool }.count
            runHadDeviceTools = false
        }
        if chat.toolStatus != nil { runHadDeviceTools = true }
        // A device run operates the physical screen like a user would; an
        // auto-lock mid-run suspends the app and kills its network (2026-11-17
        // iPhone 11: every mid-run model call failed right after auto-lock,
        // while the same task passed with the screen held unlocked). Keep the
        // screen awake only while a device run is actually active.
        UIApplication.shared.isIdleTimerDisabled = chat.isRunning && runHadDeviceTools
        let steps = max(0, chat.conversation.visibleEntries.filter { $0.role == .tool }.count - initialToolCount)
        if runHadDeviceTools {
            progressActivity.update(conversationID: chat.conversation.id,
                state: TaskProgressAttributes.ContentState(phase: executionPhase, completedSteps: steps,
                    isRunning: chat.isRunning, needsAttention: interaction.prompt != nil || chat.conversation.status == .failed),
                enabled: liveProgressEnabled)
        } else if !liveProgressEnabled { progressActivity.end() }
        if executionPhase != lastDiagnosticPhase {
            lastDiagnosticPhase = executionPhase
            // Release-visible os_log phase line (B1); the DEBUG file channel
            // stays for runbook forensics.
            DiagnosticsLog.log("phase=\(executionPhase) steps=\(steps) liveActivity=\(progressActivity.isActive) pip=\(floatingWindow.isActive) pipSupported=\(floatingWindow.isSupported) pipStarting=\(floatingWindow.isStarting) source=\(showsFloatingSource) fullAccess=\(fullDeviceAccessEnabled)")
            #if DEBUG
            _ = Self.appendDiagnostics("execution-presentation.txt", "\(Date().ISO8601Format()) phase=\(executionPhase) steps=\(steps) liveActivity=\(progressActivity.isActive) pip=\(floatingWindow.isActive) pipSupported=\(floatingWindow.isSupported) pipStarting=\(floatingWindow.isStarting) source=\(showsFloatingSource) fullAccess=\(fullDeviceAccessEnabled)\n")
            #endif
        }
        if presentationWasRunning && !chat.isRunning { dismissFloatingForForeground() }
        presentationWasRunning = chat.isRunning
        updateAgentBackgroundExecution()
    }

    func startFloatingConversation() {
        guard floatingConversationEnabled else { return }
        showsFloatingSource = true
        floatingWindow.start()
    }

    func dismissFloatingForForeground() {
        showsFloatingSource = false
        floatingWindow.stop()
    }

    private func finishDeviceRun() async {
        // The last progress event may already have cleared isRunning before
        // this cleanup runs; make sure the screen can lock again.
        UIApplication.shared.isIdleTimerDisabled = false
        // Returning is cleanup, so a cancelled model run must not cancel it.
        let returned = await Task { [bridgeDriver] in await bridgeDriver.finishRun() }.value
        if returned { dismissFloatingForForeground() }
        conversationReturnRequest = UUID()
        #if DEBUG
        _ = Self.appendDiagnostics("execution-presentation.txt", "\(Date().ISO8601Format()) returnToConversation=\(returned ? "foregroundConfirmed" : "failed")\n")
        #endif
        if !returned {
            executionNotice = "本轮已结束，系统未能自动返回；请点实时活动或雪糕图标查看结果。"
        }
    }

    /// Task history for the current install, persisted as JSON in Application
    /// Support with the standard retention policy. Records stay on the phone
    /// and can be deleted by the user.
    let historyStore: TaskHistoryStore
    /// Durable task memory (F1): memory_save persists here and the per-run
    /// injection text rides on every device run's first tool result.
    let memoryStore: TaskMemoryStore
    // Explicit UI-test opt-in only. The snapshot reflects the actual tools'
    // terminal result, never assistant prose or the disappearance of a button.
    private(set) var uiTestRunEvidence = "{}"
    private var uiTestRunID: UUID?
    private var uiTestRunTools: DeviceAgentTools?
    private var uiTestRunGoal: String?
    private var capturesUITestEvidence: Bool {
        ProcessInfo.processInfo.arguments.contains("-xueUITestExecutionEvidence")
    }

    private func updateUITestEvidence(phase: String, verification: String = "unconfirmed", status: String = "unconfirmed") {
        guard capturesUITestEvidence, let id = uiTestRunID else { return }
        let body = ["runID": id.uuidString, "phase": phase, "verification": verification,
                    "status": status, "goal": uiTestRunGoal ?? ""]
        if let data = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]),
           let text = String(data: data, encoding: .utf8) { uiTestRunEvidence = text }
    }

    private func captureUITestRunFinished() async {
        guard capturesUITestEvidence, let id = uiTestRunID, let tools = uiTestRunTools else { return }
        let verified = await tools.verifiedResult
        let terminal = await tools.terminalStatus
        guard uiTestRunID == id else { return }
        let verification: String
        switch verified {
        case .achieved?: verification = "achieved"
        case .notAchieved?: verification = "notAchieved"
        default: verification = "unconfirmed"
        }
        let status: String
        switch terminal {
        case .completed?: status = "completed"
        case .notAchieved?: status = "notAchieved"
        case .stopped?: status = "stopped"
        case .rejected?: status = "rejected"
        case .budgetExhausted?: status = "budgetExhausted"
        default: status = "unconfirmed"
        }
        updateUITestEvidence(phase: "finished", verification: verification, status: status)
    }

    /// Drawer meta (refreshed on drawer open, never read inside body I/O).
    private(set) var taskRecordCount: Int = 0
    let chat: AgentConversationController
    let interaction = AgentInteractionHandler()

    // Keep one coordinator per device so every tool shares execution and revision state.
    // The bridge driver is the real cross-app driver: it drives both the
    // coordinator's actions and the preparation checklist's capability rows.
    private let bridgeDriver = BridgeDeviceDriver()
    private let authorizer = TaskNavigationAuthorizer()
    private let coordinator: ExecutionCoordinator
    private let prober = PreparationProber()
    private var runningSettings: ModelServiceSettings?
    @ObservationIgnored private var agentBackgroundTask: UIBackgroundTaskIdentifier = .invalid

    func updateAgentBackgroundExecution() {
        if chat.isRunning {
            if floatingWindow.isActive {
                endAgentBackgroundExecution()
                return
            }
            guard agentBackgroundTask == .invalid else { return }
            agentBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "xue-agent") { [weak self] in
                // UIKit invokes expiration on the main thread. End the lease
                // synchronously; scheduling another task can miss suspension.
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if !self.floatingWindow.isActive { self.chat.stop() }
                    self.endAgentBackgroundExecution()
                }
            }
        } else {
            endAgentBackgroundExecution()
        }
    }

    private func endAgentBackgroundExecution() {
        guard agentBackgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(agentBackgroundTask)
        agentBackgroundTask = .invalid
    }
    private static let settingsStore = AppStorageLocations.settingsStore
    static var modelHTTPTransport: any ModelHTTPTransport {
        if AgentUITestTransport.isEnabled { return AgentUITestTransport() }
        #if DEBUG
        return DebugRequestLoggingTransport(wrapping: URLSessionModelHTTPTransport())
        #else
        return URLSessionModelHTTPTransport()
        #endif
    }

    init() {
        // Must run before the history store reads its file below, so the
        // store's real load path sees the damaged file (UI-test fixture).
        // Present in ALL configurations: the Release UI-test runs exercise
        // the same damage-recovery path as Debug.
        Self.plantUIFixturesForUITestsIfRequested()
        let fm = FileManager.default
        let directory = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("xue", isDirectory: true)
        if let directory {
            try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
            self.historyStore = TaskHistoryStore(directory: directory, retention: .standard)
            self.memoryStore = TaskMemoryStore(directory: directory.appendingPathComponent("Memory", isDirectory: true))
        } else {
            self.historyStore = TaskHistoryStore()
            self.memoryStore = TaskMemoryStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent("xue-memory-fallback"))
        }
        self.coordinator = ExecutionCoordinator(driver: bridgeDriver, authorizer: authorizer)
        self.chat = AgentConversationController(
            store: ConversationStore(directory: directory?.appendingPathComponent("Conversations", isDirectory: true)),
            credentialProvider: KeychainCredentialProvider(),
            transport: Self.modelHTTPTransport
        )
        authorizer.fullAccessEnabled = fullDeviceAccessEnabled
        chat.onProgressChanged = { [weak self] in self?.syncExecutionPresentation() }
        chat.onRunFinished = { [weak self] usedDeviceTools in
            if usedDeviceTools { await self?.finishDeviceRun() }
            await self?.captureUITestRunFinished()
        }
        floatingWindow.content = { [weak self] in self?.floatingContent ?? FloatingConversationContent() }
        floatingWindow.onStopRequested = { [weak self] in self?.chat.stop() }
        floatingWindow.onStarted = { [weak self] in
            self?.updateAgentBackgroundExecution()
            #if DEBUG
            _ = Self.appendDiagnostics("execution-presentation.txt", "\(Date().ISO8601Format()) pipStarted=true\n")
            #endif
        }
        floatingWindow.onClosed = { [weak self] in
            self?.showsFloatingSource = false
            self?.updateAgentBackgroundExecution()
        }
        if floatingConversationEnabled { floatingWindow.attach() }
        interaction.onPromptChanged = { [weak self] in self?.syncExecutionPresentation() }
        interaction.beforePresenting = { [weak self] in
            guard let self else { return }
            _ = await self.bridgeDriver.presentApprovalConversation()
        }
        interaction.restoreTarget = { [weak self] appID in
            guard let self, !Task.isCancelled else { return false }
            self.startFloatingConversation()
            for _ in 0..<30 where self.floatingWindow.isStarting {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return false }
            }
            return await self.bridgeDriver.restoreAfterApproval(to: appID)
        }
        if ProcessInfo.processInfo.arguments.contains("-xueUITestResetExecutionDisplay") {
            floatingConversationEnabled = false
            liveProgressEnabled = true
            fullDeviceAccessEnabled = false
        }
    }

    func refreshStatus() async -> String? {
        guard !isChecking else { return nil }
        isChecking = true
        defer { isChecking = false }

        // Declared-capability mapping first, then the live probe: probe evidence wins.
        // The REAL bridge driver is the capability source; a stand-in here kept
        // showing "桥接尚未接入" after the bridge shipped.
        checklist = prober.refresh(
            checklist: checklist,
            driver: bridgeDriver,
            modelServiceConfigured: Self.modelServiceConfigured
        )
        let result = await coordinator.observe()
        checklist.recordObservationProbe(result)
        let message = message(for: result)
        statusMessage = message
        return message
    }

    /// Home composer gate, refreshed by `refreshModelServiceReadiness()` (page
    /// appear, return from subpages, after launch provisioning). Stored rather
    /// than computed on purpose: the underlying check reads the settings file
    /// and the Keychain, and the composer re-renders on every keystroke, so a
    /// computed property would put file and Keychain I/O on the main thread
    /// for each character typed. True only when a saved endpoint, model
    /// identifier, and endpoint-matched Keychain credential all exist;
    /// connectivity itself is only proven by a connection test or a real
    /// assistant reply.
    private(set) var isModelServiceConfigured = false

    /// Drawer metas show real state; call this when the drawer opens.
    func refreshDrawerCounts() async {
        taskRecordCount = await historyStore.allRecords().count
    }

    func refreshModelServiceReadiness() {
        let configured = Self.modelServiceConfigured
        isModelServiceConfigured = configured
        checklist.updateModelServiceConfiguration(isConfigured: configured)
        if chat.isRunning, Self.settingsStore.load() != runningSettings {
            chat.stop()
        }
    }

    @discardableResult
    func submitChat(_ text: String) -> Bool {
        guard let settings = Self.settingsStore.load(),
              let endpoint = ModelServiceEndpointValidator.validatedEndpointString(from: settings.endpointURLString),
              let url = URL(string: endpoint),
              KeychainCredentialStore().load(for: settings) != nil else { return false }
        if chat.isRunning, settings != runningSettings {
            chat.stop()
            return false
        }
        runningSettings = settings
        // Pixels follow the same switch as the payload gate: when off, the
        // driver never even captures; when on, sensitive screens are still
        // suppressed downstream per observation.
        bridgeDriver.screenshotEnabled = settings.includeScreenshot
        let tools = DeviceAgentTools(
            coordinator: coordinator,
            authorizer: authorizer,
            interaction: interaction,
            includeScreenshot: settings.includeScreenshot,
            redactedScreenContentAuthorized: true,
            modelIdentifier: settings.modelIdentifier,
            history: historyStore,
            memory: memoryStore
        )
        tools.setMemoryContext(memoryStore.injectionText(relevantTo: text))
        let wasRunning = chat.isRunning
        executionNotice = nil
        let accepted = chat.submit(text, configuration: ModelServiceConfiguration(
            endpointURL: url, modelIdentifier: settings.modelIdentifier, serviceProtocol: settings.serviceProtocol
        ), deviceTools: tools)
        if accepted {
            if !wasRunning && capturesUITestEvidence {
                uiTestRunID = UUID()
                uiTestRunTools = tools
                uiTestRunGoal = text
                updateUITestEvidence(phase: "running")
            }
            updateAgentBackgroundExecution()
            if !wasRunning && floatingConversationEnabled {
                showsFloatingSource = true
                floatingWindow.start()
            }
        }
        return accepted
    }

    private static var modelServiceConfigured: Bool {
        guard let settings = settingsStore.load(),
              !settings.endpointURLString.isEmpty,
              !settings.modelIdentifier.isEmpty else {
            return false
        }
        return KeychainCredentialStore().load(for: settings)?.isEmpty == false
    }

    // MARK: - Launch pipeline (provisioning, bridge probe, connection evidence)

    /// One-time work per launch: optional DEBUG provisioning import and a
    /// DEBUG connection test that leaves HTTP evidence in Documents for the
    /// runbook to pull with devicectl. No secret value is ever logged.
    /// The bridge probe deliberately does NOT run here: its runner-daemon
    /// session wedges testmanagerd and breaks any UI-test run that starts
    /// while the app is alive (2026-11-12 device regression). It stays
    /// on-demand in the settings page, and closes its session when done.
    func runLaunchTasks() async {
        #if DEBUG
        // P0 bridge verification: taps are unreliable in the iOS 26.4.2 test
        // window, so the probe can be driven by a launch argument instead.
        if ProcessInfo.processInfo.arguments.contains("-xueRunBridgeProbe") {
            let report = BridgeProbe.run()
            _ = Self.appendDiagnostics("tunnel-diagnostic.txt", "bridge probe summary: \(BridgeProbe.summary(report))")
        }
        // Explicit diagnostics use the same read-only driver path.
        if ProcessInfo.processInfo.arguments.contains("-xueStopTunnel") {
            // DNS-poisoning isolation: stop the tunnel so the network can be
            // tested without it.
            Task { @MainActor in
                let manager = LoopbackTunnelManager()
                await manager.stop()
                Self.appendDiagnostics("tunnel-diagnostic.txt", "tunnel stopped for isolation test")
            }
        }
        if ProcessInfo.processInfo.arguments.contains("-xueAutoObserve") {
            Task { await Self.runDriverValidation() }
        }
        provisioningWarning = await Self.importDebugProvisioning()
        let connectionWarning = await Self.debugConnectionTest()
        let warnings = [provisioningWarning, connectionWarning].compactMap { $0 }
        if !warnings.isEmpty {
            statusMessage = warnings.joined(separator: " ")
        }
        if ProcessInfo.processInfo.arguments.contains("-xueStandaloneHupuGoal") {
            await chat.newConversation()
            _ = submitChat("请先观察设备，再打开虎扑（bundleID 为 com.hupu.games.pro）。遇到开屏广告，只点击可见的跳过广告，不要点击广告正文；不要反复重开 App。进入首页后点击 NBA 分区或一条 NBA 新闻，读出一条实际看到的标题。请先在回复中给出读到的标题，再调用 device_verify 核对该页面。不要登录、发帖、发送、购买或操作账号。")
        }
        if ProcessInfo.processInfo.arguments.contains("-xueStandaloneSettingsGoal") {
            await chat.newConversation()
            _ = submitChat("请先观察设备，再打开系统设置（bundleID 为 com.apple.Preferences），只读观察主页面。必须调用 device_verify 核对实际可见的「设置」页面标题或一个实际读到的设置分组名称，再报告你看到的主要设置分组与核对结果。不要修改任何设置，不要登录或操作账号。若观察或核对失败，请如实报告失败，不要将打开 App 当作目标已验证完成。")
        }
        if ProcessInfo.processInfo.arguments.contains("-xueStandaloneSafariSearchGoal") {
            await chat.newConversation()
            _ = submitChat("请先观察设备，再打开 Safari（bundleID 为 com.apple.mobilesafari）。用搜索框搜索「SpaceX 星舰」：点击搜索框，输入关键词，确认后进入结果页。在结果页读出 2 到 3 条实际可见的搜索结果标题，并必须调用 device_verify 核对结果页可见内容。不要点击进入任何网页正文，不要点击广告，不要登录任何账号，不要修改 Safari 设置。若搜索框输入或核对失败，请如实报告失败，不要将打开 App 当作目标已验证完成。")
        }
        if ProcessInfo.processInfo.arguments.contains("-xueStandaloneXReadGoal") {
            await chat.newConversation()
            _ = submitChat("请先观察设备，再打开 X（bundleID 为 com.atebits.Tweetie2）。只读浏览：从首页时间线读出 3 条帖子的实际文字摘要，再点开其中至少 2 条查看详情并核对正文。不要点赞、关注、转帖、回复、私信，不要修改任何设置；遇到登录、验证码或付费墙立即停止并如实说明。最后用 device_verify 核对并报告你实际看到的内容。")
            // Temporary session-reuse probe: run one more short task right after
            // the first settles. A healthy retained session must answer without
            // a second system authorization prompt.
            Task { @MainActor [weak self] in
                while self?.chat.isRunning == true { try? await Task.sleep(for: .milliseconds(500)) }
                _ = Self.appendDiagnostics("x-reuse.txt", "\(Date().ISO8601Format()) firstTaskDone status=\(self?.chat.conversation.status.rawValue ?? "gone")\n")
                try? await Task.sleep(for: .seconds(2))
                guard let self, self.chat.isRunning == false else { return }
                _ = self.submitChat("请再观察一次设备，告诉我当前前台 App 和页面上最显眼的文字。")
                while self.chat.isRunning { try? await Task.sleep(for: .milliseconds(500)) }
                _ = Self.appendDiagnostics("x-reuse.txt", "\(Date().ISO8601Format()) secondTaskDone status=\(self.chat.conversation.status.rawValue)\n")
            }
        }
        #endif
    }

    /// One read-only sample; never synthesizes an unapproved diagnostic tap.
    #if DEBUG
    private static func runDriverValidation() async {
        let driver = BridgeDeviceDriver()
        switch await driver.observe() {
        case .available(let observation):
            let framed = observation.elements.filter { $0.frame != nil }.count
            appendDiagnostics("tunnel-diagnostic.txt", "driver validation: elements=\(observation.elements.count) framed=\(framed) revision=\(observation.revision)")
        case .unavailable:
            appendDiagnostics("tunnel-diagnostic.txt", "driver validation: unavailable")
        }
        await driver.stop()
    }
    #endif

    /// Appends a line to a Documents diagnostics file (created on first write).
    private nonisolated static func appendDiagnostics(_ fileName: String, _ line: String) -> Bool {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return false }
        let url = docs.appendingPathComponent(fileName)
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                let handle = try FileHandle(forWritingTo: url)
                do {
                    try handle.seekToEnd()
                    try handle.write(contentsOf: Data(line.utf8))
                    try handle.close()
                    return true
                } catch {
                    try? handle.close()
                    return false
                }
            }
            try Data(line.utf8).write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    /// UI-test fixture: with an explicit launch argument, writes an invalid
    /// file so the REAL store load path exercises the damage-recovery notice.
    /// Nothing is planted without the flag; the stores still do the parsing.
    /// All fixtures live under `Application Support/xue/`. Deliberately NOT
    /// DEBUG-only: Release test runs must exercise the identical path. The
    /// hook writes only fixed non-JSON bytes into this app's own sandbox and
    /// only clears this app's own settings/credential.
    private static func plantUIFixturesForUITestsIfRequested() {
        let arguments = ProcessInfo.processInfo.arguments
        let fixtureArguments = [
            "-xueUITestResetModelSettings",
            "-xueUITestResetHistory",
            "-xueUITestCorruptHistory",
            "-xueUITestCorruptSettings",
            "-xueUITestResetConversations",
            "-xueUITestResetMemory"
        ]
        guard arguments.contains(where: { fixtureArguments.contains($0) }) else { return }
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            preconditionFailure("UI-test fixture could not locate Application Support")
        }
        let directory = base.appendingPathComponent("xue", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            preconditionFailure("UI-test fixture could not create its directory: \(error)")
        }

        if arguments.contains("-xueUITestResetModelSettings") {
            // Tests asserting the unconfigured state must not inherit the
            // device's real configuration (2026-11-12 device run: a saved
            // config plus a Keychain credential kept the diagnostics row on
            // 已配置/配置不完整 and made the form longer than the simulators').
            // Remove the settings file and the credential so the page starts
            // truly unconfigured. Simulators, which never stored a
            // credential, are unaffected (no-op).
            removeUIFixtureFile(at: directory.appendingPathComponent("model-settings.json"), description: "model settings")
            do {
                try KeychainCredentialStore().delete()
            } catch {
                preconditionFailure("UI-test fixture failed to clear Keychain credentials: \(error)")
            }
        }
        if arguments.contains("-xueUITestResetConversations") {
            removeUIFixtureFile(
                at: directory.appendingPathComponent("Conversations/conversations.json"),
                description: "conversation history"
            )
        }
        if arguments.contains("-xueUITestResetMemory") {
            // The memory-manager test must not inherit entries saved by real
            // usage on the same device (2026-11-20: the device carries real
            // user memories).
            removeUIFixtureFile(
                at: directory.appendingPathComponent("Memory/memory.json"),
                description: "durable memory"
            )
        }
        if arguments.contains("-xueUITestResetHistory") {
            // The empty-state test must not inherit a corrupt or populated
            // history file left by an earlier run (the corrupt fixture
            // deliberately persists its file). Remove it so the store starts
            // from a genuinely clean slate.
            removeUIFixtureFile(at: directory.appendingPathComponent("task-history.json"), description: "task history")
        }
        if arguments.contains("-xueUITestCorruptHistory") {
            writeUIFixture("{ this is not valid history json ",
                           to: directory.appendingPathComponent("task-history.json"),
                           description: "corrupt history")
        }
        if arguments.contains("-xueUITestCorruptSettings") {
            writeUIFixture("{ this is not valid settings json ",
                           to: directory.appendingPathComponent("model-settings.json"),
                           description: "corrupt settings")
        }
    }

    private static func removeUIFixtureFile(at url: URL, description: String) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            preconditionFailure("UI-test fixture failed to remove \(description): \(error)")
        }
    }

    private static func writeUIFixture(_ text: String, to url: URL, description: String) {
        do {
            try Data(text.utf8).write(to: url, options: .atomic)
        } catch {
            preconditionFailure("UI-test fixture failed to write \(description): \(error)")
        }
    }

    #if DEBUG
    /// DEBUG-only device provisioning: protects and excludes Documents/xue-provision.json
    /// from backup before reading it, stores non-secret settings in Application
    /// Support and the credential in Keychain, then attempts to delete the file.
    /// A cleanup failure is surfaced so a credential is not silently left in
    /// Documents. The file is placed there by the operator with devicectl.
    private static func protectDebugProvisioningFile(at url: URL) throws {
        try FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.complete],
            ofItemAtPath: url.path
        )
        var protectedURL = url
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        try protectedURL.setResourceValues(resourceValues)
    }

    private static func importDebugProvisioning() async -> String? {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return nil }
        let url = docs.appendingPathComponent("xue-provision.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        struct ProvisionPayload: Decodable {
            let endpointURLString: String
            let modelIdentifier: String
            let includeScreenshot: Bool?
            let credential: String
        }
        var result: String
        do {
            try Self.protectDebugProvisioningFile(at: url)
            let payload = try JSONDecoder().decode(ProvisionPayload.self, from: Data(contentsOf: url))
            result = try CredentialBindingCoordinator.withLock {
                let endpoint = ModelServiceEndpointValidator.validatedEndpointString(from: payload.endpointURLString)
                    ?? payload.endpointURLString
                let previousSettings = settingsStore.load()
                let pendingSettings = ModelServiceSettings(
                    endpointURLString: endpoint,
                    modelIdentifier: payload.modelIdentifier,
                    includeScreenshot: payload.includeScreenshot ?? false,
                    serviceEndpointBinding: KeychainCredentialStore.pendingServiceEndpointBinding
                )
                try settingsStore.save(pendingSettings)
                do {
                    try KeychainCredentialStore().save(payload.credential)
                } catch {
                    if let previousSettings {
                        try? settingsStore.save(previousSettings)
                    }
                    throw error
                }
                var finalSettings = ModelServiceSettings(
                    endpointURLString: endpoint,
                    modelIdentifier: payload.modelIdentifier,
                    includeScreenshot: payload.includeScreenshot ?? false
                )
                finalSettings.serviceEndpointBinding = finalSettings.serviceBindingValue
                try settingsStore.save(finalSettings)
                return "provision: ok credential=已入钥匙串"
            }
        } catch {
            result = "provision: 失败（配置或钥匙串处理错误）"
        }

        let cleanupFailed: Bool
        do {
            try FileManager.default.removeItem(at: url)
            cleanupFailed = false
        } catch {
            cleanupFailed = FileManager.default.fileExists(atPath: url.path)
        }
        if cleanupFailed {
            result += "，临时文件删除失败"
        } else {
            result += "，临时文件已删除"
        }
        let diagnosticsSaved = appendDiagnostics("provision-result.txt", "\(Date()) \(result)\n")

        if cleanupFailed {
            let warning = "临时凭据文件未能删除，请立即用 devicectl 删除 Documents/xue-provision.json。"
            return diagnosticsSaved ? warning : warning + " Provisioning 诊断记录也未能写入。"
        }
        if result.hasPrefix("provision: 失败") {
            let warning = "DEBUG provisioning 未完成；请在模型服务设置中检查配置并重新保存。地址与凭据未匹配时，请求会保持阻断。"
            return diagnosticsSaved ? warning : warning + " Provisioning 诊断记录也未能写入。"
        }
        return diagnosticsSaved ? nil : "DEBUG provisioning 已完成，但诊断记录未能写入 Documents。"
    }

    /// DEBUG-only connectivity evidence: POSTs a minimal chat-completions
    /// request to the configured endpoint from the phone and writes the HTTP
    /// status and latency without recording response-body content.
    /// to Documents/connection-test.txt.
    private static func debugConnectionTest() async -> String? {
        guard let settings = settingsStore.load(),
              let credential = KeychainCredentialStore().load(for: settings),
              let url = URL(string: settings.endpointURLString) else {
            let saved = appendDiagnostics("connection-test.txt", "\(Date()) connection-test: 未配置或凭据未与服务地址匹配，未发送请求\n")
            return saved ? nil : "DEBUG 连接测试诊断记录未能写入 Documents。"
        }
        let line = await connectionTestLine(topic: "connection-test", url: url, model: settings.modelIdentifier, credential: credential, serviceProtocol: settings.serviceProtocol)
        return appendDiagnostics("connection-test.txt", line) ? nil : "DEBUG 连接测试诊断记录未能写入 Documents。"
    }
    #endif

    /// Shared minimal probe used by the DEBUG evidence file and the in-app
    /// connection test button; builds body and auth header per protocol.
    static func connectionTestLine(topic: String, url: URL, model: String, credential: String, serviceProtocol: ModelServiceProtocol) async -> String {
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any]
        switch serviceProtocol {
        case .openAICompletions:
            request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
            body = [
                "model": model,
                "messages": [["role": "user", "content": "回复两个字母：OK"]],
                "max_tokens": 16
            ]
        case .openAIResponses:
            request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
            body = [
                "model": model,
                "input": "回复两个字母：OK",
                "max_output_tokens": 16
            ]
        case .anthropicMessages:
            request.setValue(credential, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            body = [
                "model": model,
                "messages": [["role": "user", "content": "回复两个字母：OK"]],
                "max_tokens": 16
            ]
        }
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        let clock = Date()
        do {
            let (_, response) = try await modelHTTPTransport.data(for: request)
            let status = response.statusCode
            let ms = Int(Date().timeIntervalSince(clock) * 1000)
            return status == 200
                ? "\(Date()) \(topic): 成功 HTTP 200，\(ms) ms"
                : "\(Date()) \(topic): HTTP \(status)，\(ms) ms"
        } catch ModelHTTPTransportError.redirectBlocked {
            return "\(Date()) \(topic): 服务重定向到未绑定地址，已阻止发送"
        } catch ModelHTTPTransportError.network(let condition) {
            return "\(Date()) \(topic): \(ModelHTTPTransportError.networkCopy(condition))"
        } catch {
            return "\(Date()) \(topic): 网络请求失败"
        }
    }

    private func message(for result: ObservationResult) -> String {
        switch result {
        case .available:
            return "界面观察已返回；跨 App 读取仍未验证。"
        case .unavailable(.unsupported):
            return "当前设备未建立自动化会话：跨 App 读取与操作不可用；原因与状态见准备清单与诊断。"
        case .unavailable(.cancelled):
            return "检查已取消；跨 App 读取能力仍未验证。"
        case let .unavailable(.empty(source)):
            return "\(source.rawValue)返回空观察；能力仍未验证。"
        case let .unavailable(.failed(source, reason)):
            let sourceDescription = source.map { "（\($0.rawValue)）" } ?? ""
            return "检查失败\(sourceDescription)：\(reason)"
        }
    }
}

@MainActor
@Observable
final class AgentInteractionHandler: TextTaskInteractionHandler {
    struct Prompt: Identifiable {
        let id: UUID
        let title: String
        let details: String
    }

    private(set) var prompt: Prompt?
    @ObservationIgnored var onPromptChanged: (() -> Void)?
    @ObservationIgnored var beforePresenting: (() async -> Void)?
    @ObservationIgnored var restoreTarget: ((String) async -> Bool)?
    @ObservationIgnored private var continuation: CheckedContinuation<Bool, Never>?

    func decide(_ approval: ApprovalPrompt) async -> Bool {
        await beforePresenting?()
        return await request(
            title: "设备操作审批",
            details: "动作：\(approval.actionSummary)\n目标 App：\(approval.targetAppID)\n目标：\(approval.targetSummary)"
        )
    }

    func confirmSensitiveUpload(_ upload: SensitiveUploadPrompt) async -> Bool {
        await beforePresenting?()
        return await request(title: "确认发送界面内容", details: upload.explanation)
    }

    func resumeAfterApproval(in targetAppID: String) async -> Bool {
        guard !Task.isCancelled else { return false }
        return await restoreTarget?(targetAppID) ?? true
    }

    func resolve(_ approved: Bool) {
        guard let prompt else { return }
        resolve(id: prompt.id, approved: approved)
    }

    private func resolve(id: UUID, approved: Bool) {
        guard prompt?.id == id else { return }
        let pending = continuation
        continuation = nil
        prompt = nil
        onPromptChanged?()
        pending?.resume(returning: approved)
    }

    private func request(title: String, details: String) async -> Bool {
        guard !Task.isCancelled else { return false }
        resolve(false)
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: false)
                    return
                }
                self.continuation = continuation
                prompt = Prompt(id: id, title: title, details: details)
                onPromptChanged?()
            }
        } onCancel: {
            Task { @MainActor in self.resolve(id: id, approved: false) }
        }
    }
}
