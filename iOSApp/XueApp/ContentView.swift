import SwiftUI
import UIKit
import XueCore
import XueAgent

/// Shared colors and spacing. Neutral colors follow the system appearance.
enum XGDesign {
    /// #2f6bf0 — the app accent.
    static let accent = Color(red: 47 / 255, green: 107 / 255, blue: 240 / 255)
    /// #2fa352 — completion green.
    static let ok = Color(red: 47 / 255, green: 163 / 255, blue: 82 / 255)
    /// #0d0d10 — the conversation ink. Used for the "me" bubble background in light
    /// mode; dark mode flips it to the label color (demo bubble stays
    /// high-contrast against the page background in both appearances).
    static let ink = Color(red: 13 / 255, green: 13 / 255, blue: 16 / 255)
    static let cornerRadius: CGFloat = 16
    static let pageMargin: CGFloat = 20
    static let gap: CGFloat = 12
    static let sectionSpacing: CGFloat = 30
}

// MARK: - Home conversation (route C: the home page IS the conversation)

/// Drawer destinations share the enclosing navigation stack.
private enum HomeDestination: String, Hashable {
    case conversations
    case history
    case memory
    case settings
    case guide
}

struct ContentView: View {
    @State private var model = AppModel()
    @State private var showDrawer = false
    @State private var showExecutionOptions = false
    @State private var showExecutionDetails = false
    /// Live drag offset (≤ 0) while the user pulls the open drawer; 0 when
    /// closed or at rest.
    @State private var drawerDragOffset: CGFloat = 0
    @State private var showReplyWave = false
    @State private var replyWaveTask: Task<Void, Never>?
    @State private var runConversationID: UUID?
    @State private var entriesBeforeRun: Set<String> = []
    @State private var destination: HomeDestination?

    @State private var draftText = ""
    @State private var draftError: String?
    @FocusState private var composerFocused: Bool

    #if DEBUG
    // P0 loopback-tunnel control (bridge plan §6). Debug builds only: this
    // surface is for mechanism verification, not a product entry yet.
    @State private var loopback = LoopbackTunnelManager()
    #endif

    private var turns: [ConversationVisibleEntry] {
        var entries = model.chat.conversation.visibleEntries.filter { $0.role != .tool }
        // A current, specific failure notice replaces its generic placeholder.
        // Historical failures and actual partial replies remain in the chat.
        if !isWaitingForReply, draftError == nil,
           let status = model.chat.statusMessage, !status.isEmpty,
           runConversationID == model.chat.conversation.id,
           let last = entries.last, last.isFailurePlaceholder,
           !entriesBeforeRun.contains(last.id) {
            entries.removeLast()
        }
        return entries
    }
    private var toolEntries: [ConversationVisibleEntry] {
        model.chat.conversation.visibleEntries.filter { $0.role == .tool }
    }
    private var hasConversation: Bool { turns.contains { $0.role == .user } }
    private var hasExecutionDetails: Bool {
        !toolEntries.isEmpty || model.chat.conversation.hasCompactedContext
    }
    private var isWaitingForReply: Bool { model.chat.isRunning }
    private var statusLine: String? {
        if let draftError { return draftError }
        guard !isWaitingForReply else { return nil }
        return model.chat.statusMessage ?? model.executionNotice
    }

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init() {
        // DEBUG visual QA only: "-xuePreviewHomeDraft <text>" prefills the
        // composer so screenshots can show the enabled send state without a
        // live keyboard; "-xuePreviewDrawer" opens the drawer on launch.
        // No effect in Release builds.
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if let index = arguments.firstIndex(of: "-xuePreviewHomeDraft"),
           arguments.indices.contains(index + 1) {
            _draftText = State(initialValue: arguments[index + 1])
        }
        if arguments.contains("-xuePreviewDrawer") {
            _showDrawer = State(initialValue: true)
        }
        #endif
    }

    var body: some View {
        ZStack {
            NavigationStack {
                homeContent
                    .background(Color(uiColor: .systemGroupedBackground))
                    // The demo home has no title bar: the avatar row is the
                    // top. Pushed pages set their own titles and show the bar.
                    .toolbar(.hidden, for: .navigationBar)
                    // iOS drawer convention: a horizontal drag starting near
                    // the left screen edge pulls the drawer out (the avatar
                    // tap keeps working; simultaneous so vertical scrolling
                    // starting in the edge zone still scrolls).
                    .simultaneousGesture(edgeSwipeToOpen)
                    .navigationDestination(item: $destination) { dest in
                        switch dest {
                        case .conversations: ConversationHistoryView(controller: model.chat)
                        case .history: TaskHistoryView(store: model.historyStore)
                        case .memory: MemoryManagerView(store: model.memoryStore)
                        case .settings: ModelSettingsView()
                        case .guide: PreparationGuideView(checklist: model.checklist)
                        }
                    }
            }
            drawerOverlay
            if ProcessInfo.processInfo.arguments.contains("-xueUITestExecutionEvidence") {
                // Read-only accessibility channel enabled only by the test
                // runner. No task or UI state is changed by exposing it.
                Color.clear.frame(width: 1, height: 1)
                    .accessibilityElement()
                    .accessibilityIdentifier("xueExecutionEvidence")
                    .accessibilityLabel("执行验收证据")
                    .accessibilityValue(model.uiTestRunEvidence)
                    .allowsHitTesting(false)
            }
        }
        .tint(XGDesign.accent)
        .onDisappear { cancelReplyWave() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            model.dismissFloatingForForeground()
        }
        .onOpenURL { url in
            guard url.scheme == "xue", url.host == "conversation" else { return }
            destination = nil
            setDrawer(false)
            if let id = UUID(uuidString: url.lastPathComponent), id != model.chat.conversation.id {
                Task { await model.chat.openConversation(id: id) }
            }
        }
        .onChange(of: model.conversationReturnRequest) { _, _ in
            destination = nil
            showExecutionOptions = false
            setDrawer(false)
        }
        .task {
            // Refresh before the launch pipeline too: the DEBUG connection
            // test can take seconds over the network, and the composer gate
            // must not wait on it.
            model.refreshModelServiceReadiness()
            await model.chat.restoreLatest()
            await model.runLaunchTasks()
            model.refreshModelServiceReadiness()
        }
        .sheet(isPresented: $showExecutionOptions) {
            NavigationStack {
                Form {
                    Section {
                        Toggle("完全访问", isOn: $model.fullDeviceAccessEnabled)
                    } footer: {
                        Text("开启后，按你发送的目标执行；发送、付款、删除等操作不再逐项确认。")
                    }
                    Section {
                        Toggle("对话浮窗", isOn: $model.floatingConversationEnabled)
                        Toggle("灵动岛与锁屏进度", isOn: $model.liveProgressEnabled)
                        if !model.floatingWindow.isSupported {
                            Text("当前设备不支持对话浮窗。").font(.footnote).foregroundStyle(.secondary)
                        }
                    } footer: {
                        Text("任务结束后自动返回对话。浮窗暂停键可停止本轮操作。")
                    }
                    if let notice = model.liveProgressNotice {
                        Text(notice).font(.footnote).foregroundStyle(.secondary)
                    }
                    if model.floatingConversationEnabled && model.chat.isRunning && !model.floatingWindow.isActive {
                        Button("重试开启浮窗") { model.startFloatingConversation() }
                    }
                    if let budget = model.chat.lastRunBudget {
                        // Read-only budget transparency (B7): usage of the most
                        // recent run, no payloads.
                        Section {
                            Text("上一轮预算：模型调用 \(budget.modelCalls)/\(budget.maxModelCalls)，工具调用 \(budget.toolCalls)/\(budget.maxToolCalls)。")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .navigationTitle("执行设置")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showExecutionOptions = false }
                } }
            }
            .presentationDetents([.large])
        }
        .sheet(isPresented: $showExecutionDetails) {
            NavigationStack {
                List {
                    if let status = model.chat.toolStatus ?? model.chat.statusMessage {
                        Section("状态") { Text(status) }
                    }
                    if !toolEntries.isEmpty {
                        Section("执行记录") {
                            ForEach(toolEntries) { entry in
                                Label(entry.text, systemImage: entry.isError ? "exclamationmark.circle" : "checkmark.circle")
                                    .font(.footnote)
                            }
                        }
                    }
                    if model.chat.conversation.hasCompactedContext {
                        Section("对话整理") { compactionNotice }
                    }
                }
                .navigationTitle("执行详情")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showExecutionDetails = false }
                } }
            }
        }
        .sheet(isPresented: Binding(
            get: { model.interaction.prompt != nil },
            set: { if !$0 { model.interaction.resolve(false) } }
        )) {
            approvalSheet
        }
        .onChange(of: model.chat.conversation.id) { _, _ in
            // Drafts belong to the displayed conversation. History selection,
            // deep links, deletion, restore and New all switch through this ID.
            draftText = ""
            draftError = nil
            composerFocused = false
            cancelReplyWave()
            showExecutionDetails = false
            runConversationID = nil
            entriesBeforeRun = []
        }
        .onChange(of: model.chat.isRunning) { wasRunning, running in
            if running {
                cancelReplyWave()
                showExecutionDetails = false
                runConversationID = model.chat.conversation.id
                entriesBeforeRun = Set(model.chat.conversation.visibleEntries.map(\.id))
            }
            model.updateAgentBackgroundExecution()
            if wasRunning && !running {
                showNormalReplyWave()
                UIAccessibility.post(notification: .announcement, argument: model.chat.statusMessage ?? "助手已回复。")
                model.refreshModelServiceReadiness()
            }
        }
        .onChange(of: model.isChecking) { _, isChecking in
            guard isChecking else { return }
            UIAccessibility.post(notification: .announcement, argument: "正在检查手机能力。")
        }
        .onChange(of: model.provisioningWarning) { _, warning in
            guard let warning else { return }
            UIAccessibility.post(notification: .announcement, argument: warning)
        }
    }

    // MARK: Home column (top row + stream + bottom dock)

    private var homeContent: some View {
        VStack(spacing: 0) {
            topRow
                .padding(.horizontal, XGDesign.pageMargin)
                .padding(.top, 6)
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-xueShowDiagnostics") {
                loopbackDebugCard
            }
            #endif
            if let notice = model.floatingWindow.notice, model.floatingConversationEnabled {
                Text(notice).font(.caption).foregroundStyle(.secondary)
                    .padding(.horizontal, XGDesign.pageMargin)
            }
            chatStream
        }
        .safeAreaInset(edge: .bottom) { bottomDock }
        .onAppear { model.refreshModelServiceReadiness() }
    }

    #if DEBUG
    private var loopbackDebugCard: some View {
        HStack(spacing: 10) {
            Text("P0 回环隧道（调试）")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(loopbackStatusLabel)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .monospacedDigit()
            Spacer()
            if loopback.status == .connected {
                Button("停止") { Task { await loopback.stop() } }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.plain)
            } else {
                Button("启动") { Task { await loopback.start() } }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.plain)
                    .disabled(loopback.status == .connecting)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal, XGDesign.pageMargin)
        .padding(.bottom, 6)
        .accessibilityElement(children: .contain)
    }

    private var loopbackStatusLabel: String {
        switch loopback.status {
        case .idle: "未启动"
        case .connecting: "连接中…"
        case .connected: "已连接"
        case .stopping: "停止中…"
        case .failed(let message): message
        }
    }
    #endif

    private var topRow: some View {
        HStack {
            Button {
                setDrawer(true)
            } label: {
                Text("A")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color(uiColor: .systemBackground))
                    .frame(width: 36, height: 36)
                    .background(Circle().fill(Color(uiColor: .label)))
            }
            .buttonStyle(.plain)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
            .accessibilityLabel("打开菜单")
            .accessibilityHint("任务历史、模型服务设置与准备引导入口")
            Spacer()
            Text(Self.todayLine)
                .font(.footnote.weight(.medium))
                .foregroundStyle(.secondary)
                .monospacedDigit()
            Button {
                startNewConversation()
            } label: {
                Image(systemName: "square.and.pencil")
                    .font(.system(size: 19))
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel("新对话")
            .accessibilityHint("保留当前记录，开始新的对话。")
            .disabled(isWaitingForReply)
        }
    }

    // MARK: Chat stream

    private var chatStream: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if !hasConversation { heroCard }
                    ForEach(Array(turns.enumerated()), id: \.element.id) { index, entry in
                        if Self.showsStamp(turns: turns, index: index) {
                            Text(Self.stampFormatter.string(from: entry.timestamp))
                                .font(.caption2)
                                .foregroundStyle(Color(uiColor: .tertiaryLabel))
                                .monospacedDigit()
                                .padding(.horizontal, 4)
                                .padding(.top, 6)
                        }
                        bubble(for: entry)
                            .transition(.opacity.combined(with: .offset(y: 6)))
                    }
                    if !model.chat.streamingText.isEmpty {
                        messageBubble(text: model.chat.streamingText, isUser: false, isError: false)
                    }
                    if isWaitingForReply {
                        waitingBubble
                            .transition(.opacity.combined(with: .offset(y: 6)))
                    }
                    if showReplyWave {
                        XueMascotView(pose: .wave)
                            .frame(width: 40, height: 44)
                            .transition(.opacity)
                    }
                    if let statusLine {
                        Text(statusLine)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineSpacing(2)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 2)
                            .transition(.opacity.combined(with: .offset(y: 6)))
                    }
                    if model.showsFloatingSource {
                        ConversationFloatingSource(controller: model.floatingWindow)
                            .frame(height: 140)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                            .accessibilityIdentifier("floatingConversationSource")
                    }
                    if canResendLastMessage {
                        Button {
                            resendLastMessage()
                        } label: {
                            Text("重发上一条")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 13)
                                .padding(.vertical, 6)
                                .background(Color(uiColor: .secondarySystemGroupedBackground))
                                .clipShape(Capsule())
                                .overlay(Capsule().stroke(Color(uiColor: .separator), lineWidth: 0.5))
                        }
                        .buttonStyle(PressFeedbackButtonStyle())
                        .frame(minHeight: 44, alignment: .leading)
                        .accessibilityLabel("重发上一条")
                        .accessibilityHint("重新发送最近一条消息；已生成内容保留。")
                    }
                    if hasExecutionDetails && !isWaitingForReply {
                        Button("执行详情") { showExecutionDetails = true }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(minHeight: 44)
                            .buttonStyle(PressFeedbackButtonStyle())
                            .accessibilityHint("查看本次对话的工具记录与状态。")
                    }
                    if turns.isEmpty && !isWaitingForReply && statusLine == nil {
                        emptyState
                    }
                    Color.clear.frame(height: 1).id("chat-bottom")
                }
                .padding(.horizontal, XGDesign.pageMargin)
                .padding(.top, 10)
                .padding(.bottom, 12)
                // 新气泡/状态行轻进场（opacity + 6pt 上移）：只对插入/移除
                // 生效，流式文本增长不参与；reduceMotion 直接硬切。
                .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: turns.count)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: isWaitingForReply)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: statusLine)
            }
            .onChange(of: turns.count) { _, _ in
                scrollToBottom(proxy)
            }
            .onChange(of: model.showsFloatingSource) { _, shown in
                if shown { scrollToBottom(proxy) }
            }
            .onChange(of: isWaitingForReply) { _, waiting in
                if waiting { scrollToBottom(proxy) }
            }
            .onChange(of: statusLine) { _, _ in
                scrollToBottom(proxy)
            }
            // The streaming bubble grows in place; without this the reply
            // outgrows the visible area and the user loses the conversation
            // while the keyboard is up.
            .onChange(of: model.chat.streamingText) { _, _ in
                scrollToBottom(proxy)
            }
            // Scrolling to read earlier turns always dismisses the keyboard
            // (iPhone 11 real-device feedback: the keyboard could only be
            // dismissed by tapping send).
            .scrollDismissesKeyboard(.immediately)
        }
    }

    /// 跟随新内容滚到底部。轻微 ease-out 让"贴底"是连续的而不是瞬跳；
    /// reduceMotion 用户保持即时定位。
    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        if reduceMotion {
            proxy.scrollTo("chat-bottom", anchor: .bottom)
        } else {
            withAnimation(.easeOut(duration: 0.18)) {
                proxy.scrollTo("chat-bottom", anchor: .bottom)
            }
        }
    }

    /// Quiet notice once the model context has been compacted (Phase 6 压缩
    /// 提示): the local transcript keeps everything; only the model's request
    /// view is summarized, and the notice states exactly that.
    @ViewBuilder
    private var compactionNotice: some View {
        if model.chat.conversation.hasCompactedContext {
            Text("较早对话已整理为摘要；模型只看到最近内容，原文仍保存在本机。")
                .font(.caption2)
                .foregroundStyle(Color(uiColor: .tertiaryLabel))
                .lineSpacing(2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 4)
                .accessibilityLabel("较早对话已整理为摘要。模型只看到最近内容，原文仍保存在本机。")
        }
    }

    /// Show a timestamp after a pause of at least five minutes.
    private static func showsStamp(turns: [ConversationVisibleEntry], index: Int) -> Bool {
        guard turns.indices.contains(index) else { return false }
        if index == 0 { return true }
        return turns[index].timestamp.timeIntervalSince(turns[index - 1].timestamp) >= 300
    }

    private static let stampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "HH:mm"
        return f
    }()

    /// The readiness hero embedded at the top of the stream (same v5 hero
    /// vocabulary as the demo's 正在办 card; no task execution exists yet, so
    /// the honest embedded state is 手机准备).
    private var heroCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                // PulseDot is accessibility-hidden, so the Text below stays
                // the single accessible element titled 手机准备.
                PulseDot(color: XGDesign.accent, active: model.isChecking)
                Text("手机准备")
                    .font(.body.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
            }

            Text(model.isChecking
                ? "正在检查手机能力…"
                : (model.statusMessage ?? "先完成手机准备；未建立自动化会话前，跨 App 执行不可用。"))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineSpacing(3)
                .padding(.top, 5)
                .fixedSize(horizontal: false, vertical: true)

            ProgressTrack(fraction: Double(model.checklist.availableCount) / Double(max(1, model.checklist.totalCount)))
                .padding(.top, 11)

            HStack(alignment: .center) {
                Text("\(model.checklist.availableCount) 项可用")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .accessibilityLabel("\(model.checklist.totalCount) 项准备能力中，\(model.checklist.availableCount) 项可用")

                Spacer()

                Button {
                    checkCapabilities()
                } label: {
                    HStack(spacing: 6) {
                        if model.isChecking {
                            ProgressView().controlSize(.mini)
                        }
                        Text(model.isChecking ? "正在检查…" : "检查设备能力")
                    }
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 6)
                    .background(Color(uiColor: .secondarySystemGroupedBackground))
                    .clipShape(Capsule())
                    .overlay(Capsule().stroke(Color(uiColor: .separator), lineWidth: 0.5))
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(model.isChecking ? "正在检查手机能力" : "检查设备能力")
                .disabled(model.isChecking)
            }
            .padding(.top, 9)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(XGDesign.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: XGDesign.cornerRadius, style: .continuous))
        .padding(.bottom, 14)
    }

    @ViewBuilder
    private func bubble(for entry: ConversationVisibleEntry) -> some View {
            messageBubble(text: entry.text, isUser: entry.role == .user, isError: entry.isError,
                          isFailurePlaceholder: entry.isFailurePlaceholder)
    }

    private func messageBubble(text: String, isUser: Bool, isError: Bool, isFailurePlaceholder: Bool = false) -> some View {
        HStack(alignment: .top) {
            if isUser { Spacer(minLength: 48) }
            VStack(alignment: .leading, spacing: 4) {
                Text(text)
                    .font(.body)
                    .lineSpacing(3)
                if isError && !isFailurePlaceholder {
                    Image(systemName: "pause.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("回复未完成")
                }
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 9)
            .foregroundStyle(isUser ? meBubbleText : Color.primary)
            .background(isUser ? AnyShapeStyle(meBubbleBackground) : AnyShapeStyle(Color(uiColor: .secondarySystemGroupedBackground)),
                        in: UnevenRoundedRectangle(
                            topLeadingRadius: 18,
                            bottomLeadingRadius: isUser ? 18 : 4,
                            bottomTrailingRadius: isUser ? 4 : 18,
                            topTrailingRadius: 18,
                            style: .continuous))
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(isUser ? "我" : "助手")说：\(text)\(isError ? "，本轮未完成" : "")")
            if !isUser { Spacer(minLength: 48) }
        }
    }

    /// The "me" bubble uses the demo ink in light mode and flips to the
    /// label color in dark mode so it stays the high-contrast protagonist.
    private var meBubbleBackground: Color {
        colorScheme == .light ? XGDesign.ink : Color(uiColor: .label)
    }

    private var meBubbleText: Color {
        colorScheme == .light ? Color.white : Color(uiColor: .systemBackground)
    }

    private var waitingBubble: some View {
        HStack(spacing: 8) {
            XueMascotView(pose: model.chat.isStopping || model.chat.awaitingSystemAuthorization ? .idle : .running)
                .frame(width: 40, height: 44)
            Text(model.chat.isStopping ? "正在停止…"
                    : model.chat.awaitingSystemAuthorization ? "等待系统授权…"
                    : "正在处理…")
                .font(.body)
                .foregroundStyle(.secondary)
                .accessibilityLabel(model.chat.isStopping ? "正在停止"
                        : model.chat.awaitingSystemAuthorization ? "等待系统授权"
                        : "正在等待助手回复")
            Spacer(minLength: 48)
        }
    }

    private func cancelReplyWave() {
        replyWaveTask?.cancel()
        replyWaveTask = nil
        showReplyWave = false
    }

    private func showNormalReplyWave() {
        cancelReplyWave()
        let newEntries = model.chat.conversation.visibleEntries.filter { !entriesBeforeRun.contains($0.id) }
        guard runConversationID == model.chat.conversation.id,
              model.chat.conversation.status == .ready,
              model.chat.statusMessage == nil,
              model.executionNotice == nil,
              !newEntries.contains(where: { $0.role == .tool || $0.isError }),
              newEntries.contains(where: { $0.role == .assistant && !$0.isError }) else { return }
        showReplyWave = true
        replyWaveTask = Task { @MainActor in
            do { try await Task.sleep(for: .milliseconds(1200)) }
            catch { return }
            showReplyWave = false
            replyWaveTask = nil
        }
    }

    private func startNewConversation() {
        guard !isWaitingForReply else { return }
        Task { await model.chat.newConversation() }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            XueMascotView(pose: .idle)
                .frame(width: 88, height: 96)
                .padding(.bottom, 8)
            Text("开始与雪糕对话")
                .font(.subheadline.weight(.medium))
            if model.isModelServiceConfigured {
                Text("说出你想完成的事。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineSpacing(2)
            } else {
                Text("模型服务还没有配置。")
                    .font(.subheadline.weight(.medium))
                Text("助手不能读取屏幕或操作其他 App；先在菜单的「模型服务设置」保存服务地址与凭据。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineSpacing(2)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 30)
    }

    // MARK: Bottom dock

    private var bottomDock: some View {
        VStack(spacing: 8) {
            if !hasConversation {
                chipsBar
            }
            composerBar
        }
        .padding(.horizontal, XGDesign.pageMargin)
        .padding(.top, 6)
        .padding(.bottom, 10)
        .background(Color(uiColor: .systemGroupedBackground))
    }

    private static let suggestionChips: [(icon: String, text: String)] = [
        ("arrow.down.right.and.arrow.up.left", "帮我压缩这段话"),
        ("globe", "把这段话翻译成英文"),
        ("bubble.left.and.text.bubble.right", "给这条消息想三个回复")
    ]

    private var chipsBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Self.suggestionChips, id: \.text) { chip in
                    Button {
                        draftText = chip.text
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: chip.icon)
                                .font(.system(size: 12, weight: .medium))
                            Text(chip.text)
                                .font(.footnote.weight(.medium))
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 7)
                        .background(Color(uiColor: .secondarySystemGroupedBackground))
                        .clipShape(Capsule())
                        .overlay(Capsule().stroke(Color(uiColor: .separator), lineWidth: 0.5))
                    }
                    .buttonStyle(PressFeedbackButtonStyle())
                    .accessibilityHint("填入输入框，发送前可修改。")
                }
            }
        }
    }

    private var composerBar: some View {
        HStack(alignment: .bottom, spacing: 10) {
            // Demo's add-attachment tool; attachments are not implemented,
            // so the button stays disabled and says so.
            Button {
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 36, height: 36)
                    .background(Color(uiColor: .secondarySystemGroupedBackground))
                    .clipShape(Circle())
                    .overlay(Circle().stroke(Color(uiColor: .separator), lineWidth: 0.5))
            }
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
            .buttonStyle(.plain)
            .accessibilityLabel("添加附件")
            .accessibilityHint("附件功能未开放。")
            .disabled(true)

            TextField("跟雪糕说点什么…", text: $draftText, axis: .vertical)
                .focused($composerFocused)
                .lineLimit(1...4)
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
                .background(Color(uiColor: .secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(Color(uiColor: .separator), lineWidth: 0.5))
                .accessibilityLabel("助手对话输入")
                .accessibilityHint(model.isModelServiceConfigured
                    ? "对话内容会发送到你配置的模型服务。"
                    : "模型服务未配置，先到设置页保存服务地址与凭据。")

            if isWaitingForReply {
                Button {
                    model.chat.stop()
                } label: {
                    Image(systemName: "stop.fill")
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(PressFeedbackButtonStyle())
                .transition(.opacity.combined(with: .scale(scale: 0.85)))
                .accessibilityLabel("停止等待回复")
                .accessibilityHint("停止模型和工具调用；已交给系统的操作可能完成。")
                .disabled(model.chat.isStopping)
            }
            Button {
                sendDraft()
            } label: {
                Circle()
                    .fill(composerSendReady ? XGDesign.accent : Color(uiColor: .tertiarySystemFill))
                    .frame(width: 36, height: 36)
                    .overlay(
                        Image(systemName: "arrow.up")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(composerSendReady
                                ? AnyShapeStyle(Color.white)
                                : AnyShapeStyle(.tertiary))
                    )
            }
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
            .buttonStyle(PressFeedbackButtonStyle())
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: composerSendReady)
            .accessibilityLabel(isWaitingForReply ? "补充信息" : "发送")
            .accessibilityHint(isWaitingForReply
                ? "当前工具批次完成后，把补充信息交给模型。"
                : (model.isModelServiceConfigured
                    ? "把输入发送给助手。"
                    : "模型服务未配置，先到设置页保存服务地址与凭据。"))
            .disabled(!composerSendReady)
        }
    }

    private var composerSendReady: Bool {
        model.isModelServiceConfigured
            && !model.chat.isStopping
            && !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // MARK: Drawer

    @ViewBuilder
    private var drawerOverlay: some View {
        GeometryReader { geo in
            if showDrawer {
                let panelWidth = geo.size.width * 0.78
                // Mask: a real button so VoiceOver can close the drawer too.
                // The demo's 18% ink reads as blank space on a real screen,
                // so the mask is deepened to 40%; it fades as the panel is
                // dragged left.
                Button {
                    setDrawer(false)
                } label: {
                    Color.black
                        .opacity(0.40 * max(0, 1 + drawerDragOffset / panelWidth))
                        .ignoresSafeArea()
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭菜单")

                // Background paints the width-limited frame only, so the
                // home stream stays visible (dimmed by the mask) to the
                // right of the panel, as in the demo.
                drawerPanel
                    .background(Color(uiColor: .systemBackground))
                    .frame(width: panelWidth, alignment: .leading)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .ignoresSafeArea(edges: [.bottom])
                    // Demo .drawer box-shadow: 12px 0 40px rgba(13,13,16,.10).
                    .shadow(color: .black.opacity(0.10), radius: 20, x: 12, y: 0)
                    .offset(x: drawerDragOffset)
                    .gesture(drawerDragToClose(panelWidth: panelWidth))
                    .transition(.move(edge: .leading))
            }
        }
    }

    /// Horizontal drag starting within ~28pt of the left screen edge opens
    /// the drawer; mostly-vertical movement still belongs to the scroller.
    private var edgeSwipeToOpen: some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { value in
                guard !showDrawer,
                      value.startLocation.x < 28,
                      value.translation.width > 40,
                      abs(value.translation.width) > abs(value.translation.height) else { return }
                setDrawer(true)
            }
    }

    /// Live-tracks a leftward drag on the open panel. Releases past the
    /// distance threshold (or with enough predicted velocity) finish the
    /// close; anything else snaps back.
    private func drawerDragToClose(panelWidth: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 8)
            .onChanged { value in
                drawerDragOffset = min(0, value.translation.width)
            }
            .onEnded { value in
                let shouldClose = value.translation.width < -70
                    || value.predictedEndTranslation.width < -140
                if shouldClose {
                    if reduceMotion {
                        var transaction = Transaction()
                        transaction.disablesAnimations = true
                        withTransaction(transaction) {
                            showDrawer = false
                            drawerDragOffset = 0
                        }
                    } else {
                        withAnimation(.easeOut(duration: 0.2)) {
                            drawerDragOffset = -panelWidth
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                            var transaction = Transaction()
                            transaction.disablesAnimations = true
                            withTransaction(transaction) {
                                showDrawer = false
                                drawerDragOffset = 0
                            }
                        }
                    }
                } else {
                    withDrawerAnimation { drawerDragOffset = 0 }
                }
            }
    }

    private var drawerPanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 11) {
                Text("A")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color(uiColor: .systemBackground))
                    .frame(width: 38, height: 38)
                    .background(Circle().fill(Color(uiColor: .label)))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Allen")
                        .font(.subheadline.weight(.semibold))
                    Text("雪糕 · 个人搭子")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.top, 14)
            .padding(.bottom, 11)
            .accessibilityElement(children: .combine)

            Divider()
                .padding(.horizontal, 14)

            if model.chat.isRunning {
                HStack(spacing: 8) {
                    Circle()
                        .fill(Color.green)
                        .frame(width: 7, height: 7)
                    Text("任务执行中")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.top, 10)
                .accessibilityElement(children: .combine)
            }

            drawerItem(title: "对话历史", meta: model.chat.historyRequiresExplicitClear ? "需要恢复" : (model.chat.sessions.isEmpty ? "暂无会话" : "\(model.chat.sessions.count) 个会话"), hint: "恢复或删除本机对话。", symbol: "bubble.left.and.bubble.right") {
                destination = .conversations
                setDrawer(false)
            }
            drawerItem(title: "任务历史",
                       meta: model.taskRecordCount == 0 ? "暂无记录" : "\(model.taskRecordCount) 条记录",
                       hint: "本机记录；系统设备备份可能包含副本。",
                       symbol: "clock.arrow.circlepath") {
                destination = .history
                setDrawer(false)
            }
            drawerItem(title: "记忆管理",
                       meta: model.memoryStore.entries().isEmpty ? "暂无记忆" : "\(model.memoryStore.entries().count) 条",
                       hint: "查看与删除跨对话记忆；删除即刻生效。",
                       symbol: "memorychip") {
                destination = .memory
                setDrawer(false)
            }
            drawerItem(title: "执行设置",
                       meta: model.fullDeviceAccessEnabled ? "完全访问" : "标准模式",
                       hint: "完全访问、对话浮窗与灵动岛进度。",
                       symbol: "slider.horizontal.3") {
                setDrawer(false)
                showExecutionOptions = true
            }
            drawerItem(title: "模型服务设置",
                       meta: model.isModelServiceConfigured ? "已配置" : "未配置",
                       hint: model.isModelServiceConfigured
                           ? "连接测试与凭据管理。"
                           : "保存服务地址、模型与凭据。",
                       symbol: "sparkles") {
                destination = .settings
                setDrawer(false)
            }
            drawerItem(title: "准备引导",
                       meta: "\(model.checklist.availableCount)/\(model.checklist.totalCount) 项可用",
                       hint: "七步准备说明与系统限制。",
                       symbol: "checklist") {
                destination = .guide
                setDrawer(false)
            }

            Spacer()
        }
    }

    /// Single-line drawer row as in the demo (.mi): icon, title, right-aligned
    /// note, chevron. The fuller disclosure lives in the VoiceOver hint; the
    /// pushed pages repeat the complete wording.
    private func drawerItem(title: String, meta: String, hint: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 19, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 24)
                Text(title)
                    .font(.system(size: 14.5, weight: .medium))
                    .foregroundStyle(.primary)
                Spacer()
                Text(meta)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(title))
        .accessibilityHint(Text(hint))
    }

    private func setDrawer(_ open: Bool) {
        if open { Task { await model.refreshDrawerCounts() } }
        withDrawerAnimation { showDrawer = open }
    }

    /// Drawer state changes with the standard animation, honoring reduce
    /// motion.
    private func withDrawerAnimation(_ change: @escaping () -> Void) {
        if reduceMotion {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction, change)
        } else {
            withAnimation(.easeInOut(duration: 0.25), change)
        }
    }

    // MARK: Sending and approvals

    private func sendDraft() {
        let text = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        guard text.count <= AgentLimits.maxMessageCharacters else {
            draftError = "这条输入超过 \(AgentLimits.maxMessageCharacters) 字上限，未发送；请拆分后重试。"
            return
        }
        guard model.submitChat(text) else {
            draftError = model.isModelServiceConfigured
                ? "消息未发送；上一轮尚未结束或正在收尾，请稍后重试。"
                : "模型服务还没有配置；先在「模型服务设置」保存服务地址、模型与凭据。"
            return
        }
        draftText = ""
        draftError = nil
        // Real-device feedback: after sending, hand the whole screen back to
        // the conversation instead of leaving the keyboard up.
        composerFocused = false
        UIAccessibility.post(notification: .announcement, argument: isWaitingForReply ? "消息已接收。" : "已发送，正在等待回复。")
    }

    /// After a failed run, resend the most recent user message as-is. The
    /// failed turn's content stays in the transcript (Phase 6 重发按钮).
    private var canResendLastMessage: Bool {
        model.isModelServiceConfigured
            && model.chat.conversation.status == .failed
            && !model.chat.isRunning
            && !model.chat.isStopping
            && model.chat.conversation.visibleEntries.contains(where: { $0.role == .user })
    }

    private func resendLastMessage() {
        guard let text = model.chat.conversation.visibleEntries.last(where: { $0.role == .user })?.text,
              !text.isEmpty else { return }
        guard model.submitChat(text) else {
            draftError = model.isModelServiceConfigured
                ? "消息未发送；上一轮尚未结束或正在收尾，请稍后重试。"
                : "模型服务还没有配置；先在「模型服务设置」保存服务地址、模型与凭据。"
            return
        }
        draftError = nil
        UIAccessibility.post(notification: .announcement, argument: "已重发上一条消息。")
    }

    @ViewBuilder
    private var approvalSheet: some View {
        if let prompt = model.interaction.prompt {
            NavigationStack {
                Form {
                    Section(prompt.title) {
                        Text(prompt.details)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if model.chat.pendingInformationCount > 0 {
                        Text("已有补充信息排队；本次批准只适用于上方显示的操作。")
                            .font(.footnote)
                    }
                    Section {
                        Button("批准本次操作") { model.interaction.resolve(true) }
                        Button("拒绝", role: .cancel) { model.interaction.resolve(false) }
                        Button("停止任务", role: .destructive) { model.chat.stop() }
                    }
                }
                .navigationTitle("需要确认")
            }
            .interactiveDismissDisabled()
        }
    }

    @MainActor
    private func checkCapabilities() {
        Task { @MainActor in
            guard let message = await model.refreshStatus() else { return }
            UIAccessibility.post(notification: .announcement, argument: message)
        }
    }

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M月d日"
        return f
    }()
    private static let weekdayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "EEE"
        return f
    }()
    private static var todayLine: String {
        "\(dayFormatter.string(from: Date())) \(weekdayFormatter.string(from: Date()))"
    }
}

// MARK: - v5 building blocks

/// 8pt dot with the demo's expanding pulse; static when inactive.
struct PulseDot: View {
    let color: Color
    var active: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulsing = false

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 8, height: 8)
            .background(
                Circle()
                    .stroke(color.opacity(0.32), lineWidth: 3)
                    .frame(width: 8, height: 8)
                    .scaleEffect(pulsing ? 2.6 : 1)
                    .opacity(pulsing ? 0 : 1)
            )
            .onAppear(perform: synchronizePulse)
            .onChange(of: active) { _, _ in synchronizePulse() }
            .onChange(of: reduceMotion) { _, _ in synchronizePulse() }
            .accessibilityHidden(true)
    }

    private func synchronizePulse() {
        guard active, !reduceMotion else {
            if reduceMotion {
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) { pulsing = false }
            } else {
                withAnimation(.easeOut(duration: 0.2)) { pulsing = false }
            }
            return
        }

        withAnimation(.easeInOut(duration: 1.2).repeatForever(autoreverses: true)) {
            pulsing = true
        }
    }
}

/// 5pt capsule track with an accent fill (v5 .track/.fill).
/// 统一的轻按压反馈（v5 零装饰语言内）：按下微缩＋降不透明度，
/// 让 chips/发送/停止这类 plain 按钮有触觉上的"按到了"。
struct PressFeedbackButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .opacity(configuration.isPressed ? 0.7 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

struct ProgressTrack: View {
    let fraction: Double

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(XGDesign.accent.opacity(0.16))
                Capsule()
                    .fill(XGDesign.accent)
                    .frame(width: max(0, min(1, fraction)) * geo.size.width)
            }
        }
        .frame(height: 5)
        .accessibilityHidden(true)
    }
}

/// 26pt tinted glyph circle (v5 .g.done/.g.wait vocabulary).
struct CapabilityGlyph: View {
    let symbol: String
    let status: PreparationStatus

    var body: some View {
        ZStack {
            Circle()
                .fill(glyphBackground)
                .frame(width: 26, height: 26)
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(glyphTint)
        }
        .accessibilityHidden(true)
    }

    private var glyphBackground: Color {
        switch status {
        case .available: return XGDesign.ok.opacity(0.12)
        default: return Color(uiColor: .tertiarySystemFill)
        }
    }

    private var glyphTint: Color {
        switch status {
        case .available: return XGDesign.ok
        default: return Color(uiColor: .secondaryLabel)
        }
    }
}
