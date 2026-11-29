import Foundation
import PiSwiftAI
import PiSwiftAgent
import PiSwiftCodingAgent
import XueAgent
import XueCore

/// PiSwiftCodingAgent.AgentSession runtime checks (2026-11-19 migration
/// Phase A). The session owns the message tree, auto-compaction and
/// auto-retry; these checks pin the xue-side boundaries on the current pin:
/// the bound streamFn is the only credential path, compaction summary input
/// is always privacy-filtered (and cancels rather than leaking on failure),
/// the journal round trip strips device payloads, and abort/retry behave.
@MainActor
func runPiSessionChecks() async throws {
    try await PiSessionCheckBoundStreamCarriesHostContext()
    try await PiSessionCheckCompactionFiltersSummaryInput()
    try await PiSessionCheckHookFiltersSummaryInputs()
    try await PiSessionCheckHookFailureCancelsWithoutLeaking()
    try await PiSessionCheckJournalRoundTrip()
    try await PiSessionCheckAbortUnblocksIdle()
    try await PiSessionCheckTransientRetry()
    try await PiSessionCheckImmediateStopKeepsInput()
    print("Pi session checks passed (bound stream, filtered compaction, hook privacy filter, cancel-on-failure, journal round trip, abort, retry).")
}

// MARK: - Fixtures

private struct PiSessionFixture {
    let session: AgentSession
    let components: PiSessionComponents
    let recorder: PiSessionRecorder

    var branchTypes: [String] { components.sessionManager.getBranch().map(\.type) }
}

/// Tiny windows make Pi's token estimator cross the compaction threshold
/// deterministically with a multi-KB tool result.
private func PiSessionModel(window: Int) -> Model {
    Model(
        id: "session-check", name: "Session Check", api: .openAIResponses,
        provider: "xue-test", baseUrl: "https://session.invalid", reasoning: false,
        input: [.text], cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
        contextWindow: window, maxTokens: 64
    )
}

private let PiSessionSecretPayload = "SECRET-DEVICE-PAYLOAD " + String(repeating: "界面树节点 ", count: 220)

/// History summaries wrap the conversation in `<conversation>`; split-turn
/// prefix summaries use `# Instructions`. Both flow through the bound streamFn.
private func PiSessionIsSummaryTranscript(_ text: String) -> Bool {
    text.contains("# Instructions") || text.contains("<conversation>")
}

/// Pi's defaults (reserve 16384 / keepRecent 20000) never compact a 300-token
/// window, so the fixtures pin small thresholds explicitly.
private func PiSessionCompactSettings(
    reserve: Int = 40, keepRecent: Int = 60, retryEnabled: Bool = true
) -> Settings {
    var overrides = CompactionSettingsOverrides()
    overrides.reserveTokens = reserve
    overrides.keepRecentTokens = keepRecent
    var settings = Settings()
    settings.compaction = overrides
    settings.retry = RetrySettings(enabled: retryEnabled)
    return settings
}

private func PiSessionTranscript(_ context: TranscriptContext) -> String {
    String(describing: context.messages)
}

private func PiSessionTextReply(_ model: Model, _ text: String) -> AssistantMessageEventStream {
    let stream = AssistantMessageEventStream()
    stream.push(.done(reason: .stop, message: AssistantMessage(
        content: [.text(TextContent(text: text))],
        api: model.api, provider: model.provider, model: model.id,
        usage: Usage(input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0),
        stopReason: .stop, timestamp: Int64(Date().timeIntervalSince1970 * 1000)
    )))
    return stream
}

private func PiSessionToolCallReply(_ model: Model) -> AssistantMessageEventStream {
    let stream = AssistantMessageEventStream()
    stream.push(.done(reason: .toolUse, message: AssistantMessage(
        content: [.toolCall(ToolCall(
            id: "call-probe-1", name: "device_probe",
            arguments: ["target": AnyCodable("screen")]
        ))],
        api: model.api, provider: model.provider, model: model.id,
        usage: Usage(input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0),
        stopReason: .toolUse, timestamp: Int64(Date().timeIntervalSince1970 * 1000)
    )))
    return stream
}

private func PiSessionFailureReply(_ model: Model, _ message: String) -> AssistantMessageEventStream {
    let stream = AssistantMessageEventStream()
    stream.push(.error(reason: .error, error: AssistantMessage(
        content: [], api: model.api, provider: model.provider, model: model.id,
        usage: Usage(input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0),
        stopReason: .error, errorMessage: message, timestamp: Int64(Date().timeIntervalSince1970 * 1000)
    )))
    return stream
}

private enum PiSessionScriptLine {
    case text(String)
    case callProbe
    case fail(String)
}

/// Scripted transport at the StreamFn boundary: records every request
/// transcript, answers summarization prompts with a fixed summary, and
/// otherwise plays the configured script.
private actor PiSessionRecorder {
    private(set) var transcripts: [String] = []
    private var script: [PiSessionScriptLine] = []
    private(set) var sawSummaryRequest = false

    func setScript(_ lines: [PiSessionScriptLine]) { script = lines }

    func serve(_ model: Model, _ context: TranscriptContext) -> AssistantMessageEventStream {

        let transcript = PiSessionTranscript(context)
        transcripts.append(transcript)
        // Pi's summarization requests carry a recognizable template and always
        // flow through the same bound streamFn as ordinary turns.
        if PiSessionIsSummaryTranscript(transcript) {
            sawSummaryRequest = true
            return PiSessionTextReply(model, "摘要：用户调用了 probe 工具并收到结果；后续任务继续。")
        }
        let line = script.isEmpty ? PiSessionScriptLine.text("好的。") : script.removeFirst()
        switch line {
        case .text(let text): return PiSessionTextReply(model, text)
        case .callProbe: return PiSessionToolCallReply(model)
        case .fail(let message): return PiSessionFailureReply(model, message)
        }
    }
}

private func PiSessionProbeTool() -> AgentTool {
    AgentTool(
        label: "Probe", name: "device_probe",
        description: "Returns a large fake device screen payload.",
        parameters: [
            "type": AnyCodable("object"),
            "properties": AnyCodable(["target": ["type": "string"]]),
            "required": AnyCodable(["target"]),
            "additionalProperties": AnyCodable(false)
        ],
        execute: { _, _, _, _ in
            AgentToolResult(content: [.text(TextContent(text: PiSessionSecretPayload))])
        }
    )
}

private func PiSessionMake(
    window: Int, script: [PiSessionScriptLine], settings: Settings? = nil
) async throws -> PiSessionFixture {
    let model = PiSessionModel(window: window)
    let recorder = PiSessionRecorder()
    await recorder.setScript(script)
    let probe = PiSessionProbeTool()
    let agent = PiSessionFactory.makeAgent(AgentOptions(
        initialState: AgentState(
            systemPrompt: "xue session 检查系统提示", model: model, thinkingLevel: .off, tools: [probe]
        ),
        streamFn: { [recorder] model, context, _ in
            await recorder.serve(model, context)
        },
        getApiKey: { _ in PiSessionFactory.placeholderAPIKey }
    ))
    let (session, components) = try PiSessionFactory.makeSession(agent: agent, settings: settings)
    PiSessionFactory.bind(components, model: model, streamFn: agent.streamFn)
    return PiSessionFixture(session: session, components: components, recorder: recorder)
}

private func PiSessionRequire(_ condition: Bool, _ message: String) throws {
    guard condition else { throw CheckFailure(message: message) }
}

private func PiSessionWait(
    _ message: String, within seconds: Int = 10,
    condition: () async -> Bool
) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
    while !(await condition()) {
        guard ContinuousClock.now < deadline else { throw CheckFailure(message: message) }
        try await Task.sleep(for: .milliseconds(20))
    }
}

/// Collects session events across the sendable subscriber boundary.
private final class PiSessionEventBox: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [String] = []
    func record(_ type: String) {
        lock.lock(); seen.append(type); lock.unlock()
    }
    func contains(_ type: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return seen.contains(type)
    }
}

/// Parks the stream until release or cancellation; cancellation surfaces as
/// an aborted error stream.
private actor PiSessionHoldGate {
    private var released = false

    func release() { released = true }

    func holdOrCancel(_ signal: CancellationToken?, model: Model) async -> AssistantMessageEventStream {
        while !released {
            if signal?.isCancelled == true {
                let stream = AssistantMessageEventStream()
                stream.push(.error(reason: .aborted, error: AssistantMessage(
                    content: [], api: model.api, provider: model.provider, model: model.id,
                    usage: Usage(input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0),
                    stopReason: .aborted, errorMessage: "本轮已停止。", timestamp: 0
                )))
                return stream
            }
            // Awaiting inside the actor frees it for release() between polls.
            try? await Task.sleep(for: .milliseconds(5))
        }
        return PiSessionTextReply(model, "好的。")
    }
}

// MARK: - Checks

/// The session must drive the host-bound streamFn and record the turn in its
/// own tree, with the host system prompt reaching the model.
private func PiSessionCheckBoundStreamCarriesHostContext() async throws {
    let fixture = try await PiSessionMake(window: 100_000, script: [.text("蓝色项目已记住。")])
    defer { fixture.session.dispose() }
    try await fixture.session.prompt("记住蓝色项目。")
    await fixture.session.waitForIdle()

    let transcripts = await fixture.recorder.transcripts
    try PiSessionRequire(transcripts.count == 1, "a one-turn session prompt made \(transcripts.count) model calls")
    try PiSessionRequire(transcripts[0].contains("记住蓝色项目"), "the submitted text never reached the model transcript")
    try PiSessionRequire(transcripts[0].contains("xue session 检查系统提示"),
                         "the host system prompt never reached the model transcript; got: \(transcripts[0].prefix(1500))")
    try PiSessionRequire(!transcripts[0].contains(PiSessionFactory.placeholderAPIKey),
                     "the placeholder api key leaked into the transcript body")
    let types = fixture.branchTypes
    try PiSessionRequire(types.contains("message"), "the completed turn was not recorded in the session tree: \(types)")
}

/// A large tool result forces auto-compaction; the summary request must
/// contain the whitelisted omission marker instead of the raw payload, and
/// the compaction entry must land in the tree.
private func PiSessionCheckCompactionFiltersSummaryInput() async throws {
    let fixture = try await PiSessionMake(
        window: 300,
        script: [.callProbe, .text("已记录屏幕内容。"), .text("收到。")],
        settings: PiSessionCompactSettings()
    )
    defer { fixture.session.dispose() }
    try await fixture.session.prompt("调用 probe 工具查看屏幕。")
    await fixture.session.waitForIdle()
    try await fixture.session.prompt("任务二：请继续。")
    await fixture.session.waitForIdle()

    let types = fixture.branchTypes
    try PiSessionRequire(types.contains("compaction"), "an over-budget context never compacted: \(types)")
    try PiSessionRequire(await fixture.recorder.sawSummaryRequest, "compaction never issued a summarization request")
    let transcripts = await fixture.recorder.transcripts
    // Split-turn compaction may issue a history summary, a turn-prefix
    // summary, or both; none of them may ever carry the raw payload. The
    // positive filtering assertion lives in the direct hook check below,
    // because whether Pi cuts through a tool batch is Pi's policy, not ours.
    let summaryTranscripts = transcripts.filter { PiSessionIsSummaryTranscript($0) }
    try PiSessionRequire(!summaryTranscripts.isEmpty, "no summarization request was recorded in the transcripts")
    let leaked = summaryTranscripts.contains { $0.contains("SECRET-DEVICE-PAYLOAD") }
    try PiSessionRequire(!leaked,
                     "the raw device payload reached the summarizer transcript")
}

/// Direct hook check: Pi's chosen preparation with a raw device payload must
/// be filtered 1:1 before the summarizer sees it, and the official compact
/// result must come back as a non-cancelled hook result.
private func PiSessionCheckHookFiltersSummaryInputs() async throws {
    let model = PiSessionModel(window: 100_000)
    let recorder = PiSessionRecorder()
    let bridge = PrivacyCompactionBridge()
    let settingsManager = SettingsManager.inMemory(PiSessionCompactSettings())
    let hook = PiSessionPrivacyHook.loadedHook(bridge: bridge, settingsManager: settingsManager)
    let auth = AuthStorage(":memory:")
    auth.setRuntimeApiKey(model.provider, PiSessionFactory.placeholderAPIKey)
    let runner = HookRunner(
        [hook], "/tmp", SessionManager.inMemory("/tmp"), ModelRegistry(auth),
        settingsManager: settingsManager
    )
    bridge.update(provider: {
        SessionPrivacyResolution(
            model: model, apiKey: PiSessionFactory.placeholderAPIKey,
            streamFn: { [recorder] model, context, _ in await recorder.serve(model, context) }
        )
    })

    let preparation = CompactionPreparation(
        firstKeptEntryId: "kept-1",
        messagesToSummarize: [
            .user(UserMessage(content: .text("调用 device_probe 工具查看屏幕。"))),
            .toolResult(ToolResultMessage(
                toolCallId: "call-probe-1", toolName: "device_probe",
                content: [.text(TextContent(text: PiSessionSecretPayload))], isError: false
            )),
            .assistant(AssistantMessage(
                content: [.text(TextContent(text: "已记录屏幕内容。"))],
                api: model.api, provider: model.provider, model: model.id,
                usage: Usage(input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0),
                stopReason: .stop, timestamp: 0
            ))
        ],
        turnPrefixMessages: [],
        isSplitTurn: false,
        tokensBefore: 800,
        fileOps: FileOperations(),
        settings: CompactionSettings(enabled: true, reserveTokens: 40, keepRecentTokens: 60)
    )
    let result = await runner.emit(
        SessionBeforeCompactEvent(preparation: preparation, branchEntries: [], customInstructions: nil, signal: nil)
    ) as? SessionBeforeCompactResult
    try PiSessionRequire(result?.cancel == false, "a well-formed filtered compaction was cancelled: \(String(describing: result))")
    try PiSessionRequire(result?.compaction != nil, "the hook returned no compaction result")

    let transcripts = await recorder.transcripts
    let summaryTranscripts = transcripts.filter { PiSessionIsSummaryTranscript($0) }
    try PiSessionRequire(!summaryTranscripts.isEmpty, "the hook issued no summarization request")
    let leaked = summaryTranscripts.contains { $0.contains("SECRET-DEVICE-PAYLOAD") }
    try PiSessionRequire(!leaked, "the raw payload reached the summarizer in the direct hook check")
    let filteredSeen = summaryTranscripts.contains { $0.contains("[设备结果已省略") }
    try PiSessionRequire(filteredSeen, "the hook did not filter the device tool result before summarization")

    // A resolution without a bound transport must not fall back to Pi's
    // default HTTP client. A failed filter must also cancel before any call.
    let previousCalls = transcripts.count
    bridge.update(provider: {
        SessionPrivacyResolution(model: model, apiKey: PiSessionFactory.placeholderAPIKey, streamFn: nil)
    })
    let noTransport = await runner.emit(SessionBeforeCompactEvent(
        preparation: preparation, branchEntries: [], customInstructions: nil, signal: nil
    )) as? SessionBeforeCompactResult
    try PiSessionRequire(noTransport?.cancel == true, "missing bound stream did not cancel compaction")
    try PiSessionRequire(await recorder.transcripts.count == previousCalls, "missing transport issued a summary request")

    bridge.update(provider: {
        SessionPrivacyResolution(
            model: model, apiKey: PiSessionFactory.placeholderAPIKey,
            streamFn: { [recorder] model, context, _ in await recorder.serve(model, context) }
        )
    })
    var unsupported = preparation
    unsupported.messagesToSummarize = [.custom(AgentCustomMessage(role: "untrusted", payload: nil))]
    let failedFilter = await runner.emit(SessionBeforeCompactEvent(
        preparation: unsupported, branchEntries: [], customInstructions: nil, signal: nil
    )) as? SessionBeforeCompactResult
    try PiSessionRequire(failedFilter?.cancel == true, "filter failure did not cancel compaction")
    try PiSessionRequire(await recorder.transcripts.count == previousCalls, "filter failure fell back to an unfiltered summary")
}

/// A missing transport resolution must cancel compaction outright: no
/// summary request at all, and the raw payload must not leak anywhere.
private func PiSessionCheckHookFailureCancelsWithoutLeaking() async throws {
    let fixture = try await PiSessionMake(
        window: 300,
        script: [.callProbe, .text("已记录屏幕内容。"), .text("收到。")],
        settings: PiSessionCompactSettings(retryEnabled: false)
    )
    defer { fixture.session.dispose() }
    let events = PiSessionEventBox()
    let unsubscribe = fixture.session.subscribe { event in events.record(event.type) }
    defer { unsubscribe() }
    // Simulate a resolution failure: the bridge holds no provider.
    fixture.components.privacyBridge.update(provider: nil)
    do { try await fixture.session.prompt("调用 probe 工具查看屏幕。") } catch { /* cancellation may surface */ }
    await fixture.session.waitForIdle()
    do { try await fixture.session.prompt("任务二：请继续。") } catch { /* same */ }
    await fixture.session.waitForIdle()

    let types = fixture.branchTypes
    try PiSessionRequire(events.contains("auto_compaction_start"), "the missing-transport check never attempted compaction")
    try PiSessionRequire(!types.contains("compaction"), "compaction committed although the privacy resolution failed: \(types)")
    try PiSessionRequire(await fixture.recorder.sawSummaryRequest == false,
                     "a summarization request escaped although the transport resolution was missing")
    let transcripts = await fixture.recorder.transcripts
    let leaked = transcripts.contains { $0.contains("SECRET-DEVICE-PAYLOAD") && PiSessionIsSummaryTranscript($0) }
    try PiSessionRequire(!leaked, "an unfiltered summary request reached the streamFn")
}

/// Save → restore must produce a journal free of device payloads and a
/// session whose projection keeps the sanitized view.
private func PiSessionCheckJournalRoundTrip() async throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("xue-pi-session-journal-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let fixture = try await PiSessionMake(window: 100_000, script: [.callProbe, .text("已记录屏幕内容。")])
    defer { fixture.session.dispose() }
    try await fixture.session.prompt("调用 probe 工具查看屏幕。")
    await fixture.session.waitForIdle()

    let journalURL = directory.appendingPathComponent("session.jsonl")
    try PiSessionJournal.save(fixture.components.sessionManager, to: journalURL)
    let saved = try String(contentsOf: journalURL, encoding: .utf8)
    try PiSessionRequire(!saved.contains("SECRET-DEVICE-PAYLOAD"), "the journal file stored the raw device payload")
    try PiSessionRequire(saved.contains("[设备结果已省略"), "the journal file lost the sanitized tool result marker")
    try PiSessionRequire(saved.contains("调用 probe 工具查看屏幕。"), "the journal file lost the user text")

    let entries = try PiSessionJournal.restoreEntries(from: journalURL)
    try PiSessionRequire(!entries.isEmpty, "the restored journal parsed to no entries")
    let restoredAgent = PiSessionFactory.makeAgent(AgentOptions(
        initialState: AgentState(
            systemPrompt: "xue session 检查系统提示", model: PiSessionModel(window: 100_000),
            thinkingLevel: .off, tools: [PiSessionProbeTool()]
        )
    ))
    let (restored, restoredComponents) = try PiSessionFactory.makeSession(agent: restoredAgent, entries: entries)
    defer { restored.dispose() }
    PiSessionFactory.bind(restoredComponents, model: PiSessionModel(window: 100_000), streamFn: restoredAgent.streamFn)
    let rendered = String(describing: restoredComponents.sessionManager.buildSessionProjection().messages)
    try PiSessionRequire(rendered.contains("调用 probe 工具查看屏幕。"), "the restored session lost the user message")
    try PiSessionRequire(rendered.contains("[设备结果已省略"), "the restored session projection lost the sanitized marker")
    try PiSessionRequire(!rendered.contains("SECRET-DEVICE-PAYLOAD"), "the restored session projection contains the raw payload")
}

/// Abort must end the turn and release waitForIdle even while the bound
/// stream is parked.
private func PiSessionCheckAbortUnblocksIdle() async throws {
    let model = PiSessionModel(window: 100_000)
    let recorder = PiSessionRecorder()
    await recorder.setScript([.text("好的。")])
    let gate = PiSessionHoldGate()
    let agent = PiSessionFactory.makeAgent(AgentOptions(
        initialState: AgentState(systemPrompt: "xue session 检查系统提示", model: model, thinkingLevel: .off),
        streamFn: { [recorder, gate] model, context, options in
            _ = await recorder.serve(model, context)
            return await gate.holdOrCancel(options.signal, model: model)
        },
        getApiKey: { _ in PiSessionFactory.placeholderAPIKey }
    ))
    let (session, components) = try PiSessionFactory.makeSession(agent: agent)
    defer { session.dispose() }
    PiSessionFactory.bind(components, model: model, streamFn: agent.streamFn)
    let turn = Task { try await session.prompt("暂停中的任务。") }
    try await PiSessionWait("the parked stream never recorded the request") {
        await recorder.transcripts.count >= 1
    }
    await session.abort()
    do { try await turn.value } catch { /* abort surfaces as cancellation */ }
    await session.waitForIdle()
    let types = fixtureBranchTypes(components)
    try PiSessionRequire(types.contains("message"), "the aborted turn lost its user entry: \(types)")
    await gate.release()
}

private func fixtureBranchTypes(_ components: PiSessionComponents) -> [String] {
    components.sessionManager.getBranch().map(\.type)
}

/// A transient stream failure must recover through the session's own retry
/// instead of failing the turn.
private func PiSessionCheckTransientRetry() async throws {
    let fixture = try await PiSessionMake(
        window: 100_000,
        script: [.fail("upstream rate limited"), .text("重试后成功。")]
    )
    defer { fixture.session.dispose() }
    let events = PiSessionEventBox()
    let unsubscribe = fixture.session.subscribe { event in
        if case .autoRetryStart = event { events.record("autoRetryStart") }
    }
    defer { unsubscribe() }
    try await fixture.session.prompt("重试检查。")
    await fixture.session.waitForIdle()
    let transcripts = await fixture.recorder.transcripts
    try PiSessionRequire(transcripts.count == 2, "the transient failure did not produce exactly one retry: \(transcripts.count) calls")
    try PiSessionRequire(events.contains("autoRetryStart"), "no autoRetryStart event was emitted for the retried attempt")
}

/// An immediate stop can precede construction of AgentSession. Check both a
/// fresh conversation and later turns whose native journal already exists.
@MainActor
private func PiSessionCheckImmediateStopKeepsInput() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("xue-immediate-stop-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let configuration = ModelServiceConfiguration(
        endpointURL: URL(string: "https://service.invalid/v1/chat/completions")!, modelIdentifier: "stop-check"
    )
    let controller = AgentConversationController(
        store: ConversationStore(directory: directory), credentialProvider: PiSessionNoCredentials(),
        limits: AgentLimits(maxDuration: 1, stallTimeout: 1)
    )
    for index in 1...3 {
        try PiSessionRequire(controller.submit("Accepted input \(index)", configuration: configuration), "immediate-stop input was refused")
        controller.stop()
        await controller.waitForIdle()
        try PiSessionRequire(controller.conversation.status == .stopped, "an immediate stop did not finish stopped")
        try PiSessionRequire(controller.lastRunBudget?.modelCalls == 0, "an immediate stop made a model call")
        let reopened = ConversationStore(directory: directory)
        let saved = await reopened.load(id: controller.conversation.id)
        let users = saved?.messages.filter { if case .user = $0 { return true }; return false } ?? []
        try PiSessionRequire(users.count == index, "stopping before session construction lost accepted input from native history")
        try PiSessionRequire(saved?.piSessionJSONL?.contains("Accepted input \(index)") == true, "an immediate stop preserved only UI history")
    }
}

private struct PiSessionNoCredentials: ModelCredentialProvider {
    func currentCredential(for endpointURL: URL) async -> String? { nil }
}
