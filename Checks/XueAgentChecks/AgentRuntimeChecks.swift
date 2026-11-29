import Foundation
import PiSwiftAI
import PiSwiftAgent
import PiSwiftCodingAgent
import XueAgent
import XueCore

@MainActor
func runAgentRuntimeChecks() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("xue-agent-runtime-checks-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let checks: [(String, @MainActor (URL) async throws -> Void)] = [
        ("streaming and restored conversation", AgentRuntimeCheckStreamingAndHistory),
        ("controller sessions stay isolated", AgentRuntimeCheckSessionIsolation),
        ("new conversation and stop switch rapidly", AgentRuntimeCheckRapidConversationSwitch),
        ("stop cancels Pi retry backoff", AgentRuntimeCheckStopDuringRetry),
        ("endpoint and credential binding", AgentRuntimeCheckEndpoints),
        ("host progress and cleanup lifecycle", AgentRuntimeCheckHostLifecycle),
        ("Swift tool round trip", AgentRuntimeCheckToolRoundTrip),
        ("device observation ordering", AgentRuntimeCheckDeviceObservationOrdering),
        ("batched navigation model calls", AgentRuntimeCheckBatchNavigationModelCalls),
        ("memory carries across sessions", AgentRuntimeCheckMemoryCarriesAcrossSessions),
        ("system prompt carries strategy layer", AgentRuntimeCheckSystemPromptStrategy),
        ("system authorization wait outlives stall watchdog", AgentRuntimeCheckSystemAuthorizationWait),
        ("stop cancels system authorization wait", AgentRuntimeCheckSystemAuthorizationStop),
        ("system authorization duration budget", AgentRuntimeCheckSystemAuthorizationBudget),
        ("stalled stream stop and late events", AgentRuntimeCheckStopAndLateEvents),
        ("credential and error privacy", AgentRuntimeCheckErrorPrivacy),
        ("model, tool, duration and context budgets", AgentRuntimeCheckBudgets),
        ("queued information at tool boundary", AgentRuntimeCheckQueuedInformation),
        ("duplicate queued inputs survive cold restore and stop", AgentRuntimeCheckQueuedInputReceipts),
        ("accepted input survives suspended pre-prompt compaction", AgentRuntimeCheckPrePromptCompactionReceipt),
        ("partial reply preservation", AgentRuntimeCheckPartialReply),
        ("pre-prompt persistence failure keeps input", AgentRuntimeCheckPrePromptPersistence),
        ("persistence failure overrides device cleanup stop", AgentRuntimeCheckPersistenceOverridesDeviceStop),
        ("partial reply whitelist", AgentRuntimeCheckPartialWhitelist),
        ("device terminal then follow-up turns", AgentRuntimeCheckDeviceTerminalThenFollowUpTurn),
        ("follow-up turn after mid-run failure", AgentRuntimeCheckFollowUpAfterMidRunFailure),
        ("transient network failure recovers", AgentRuntimeCheckTransientNetworkErrorRecovers),
        ("approval wait outlives stall watchdog", AgentRuntimeCheckApprovalWaitOutlivesStallWatchdog),
        ("transport retry classification", AgentRuntimeCheckTransportRetryClassification),
        ("stall watchdog aborts silent run", AgentRuntimeCheckStallWatchdogAbortsSilentRun),
        ("summary compaction across turns", AgentRuntimeCheckSummaryCompactionAcrossTurns),
        ("compaction keeps up across rounds", AgentRuntimeCheckCompactionKeepsUpAcrossRounds),
        ("hallucinated tool call keeps conversation usable", AgentRuntimeCheckHallucinatedToolCall)
    ]
    for (name, check) in checks {
        do { try await check(root.appendingPathComponent(name.replacingOccurrences(of: " ", with: "-"))) }
        catch let failure as AgentRuntimeCheckFailure {
            throw AgentRuntimeCheckFailure(description: "\(name): \(failure.description)")
        } catch {
            throw AgentRuntimeCheckFailure(description: "\(name): unexpected error type \(type(of: error))")
        }
    }
    print("Agent runtime checks passed (real Pi streaming, history, Swift tools, routing, cancellation, privacy, budgets and queued information).")
}

private struct AgentRuntimeCheckFailure: Error, CustomStringConvertible {
    let description: String
}

private func AgentRuntimeRequire(_ condition: Bool, _ message: String) throws {
    if !condition { throw AgentRuntimeCheckFailure(description: message) }
}

private let AgentRuntimeKey = "runtime-private-key-fixture"
private let AgentRuntimeRawError = "runtime-private-response-fixture"
// The controller's Pi AgentSession policy: two retries share one window,
// with 1s then 2s backoff. Provider and bound-transport retries are disabled.
private let AgentRuntimePiMaxRetries = 2
private let AgentRuntimePiRetryWait = 10
private let AgentRuntimeSummaryAnchor = "PI-COMPACTION-ANCHOR: earlier echo tasks completed; continue from fresh instructions."

/// Chat-completions content may be plain text or an array of text/image
/// blocks. Read the text semantically so routing never defaults to a different
/// fixture session merely because Pi selected the block representation.
private func AgentRuntimeContentText(_ message: [String: Any]) -> String {
    if let text = message["content"] as? String { return text }
    guard let blocks = message["content"] as? [[String: Any]] else { return "" }
    return blocks.compactMap { $0["text"] as? String }.joined(separator: "\n")
}

private func AgentRuntimeIsSummaryRequest(_ request: URLRequest) throws -> Bool {
    let messages = try AgentRuntimeMessages(request)
    return messages.contains { message in
        let content = AgentRuntimeContentText(message)
        if message["role"] as? String == "system" {
            return content.contains("context summarization assistant")
        }
        return message["role"] as? String == "user" &&
            (content.contains("<conversation>") || content.contains("# Instructions"))
    }
}

private func AgentRuntimeJournalEntries(_ conversation: AgentConversation) throws -> [SessionEntry] {
    guard let jsonl = conversation.piSessionJSONL, !jsonl.isEmpty else {
        throw AgentRuntimeCheckFailure(description: "a completed controller run has no authoritative Pi session journal")
    }
    let entries = parseSessionEntries(jsonl).compactMap { entry -> SessionEntry? in
        if case .entry(let value) = entry { return value }
        return nil
    }
    try AgentRuntimeRequire(!entries.isEmpty, "the controller journal did not parse as real Pi entries")
    return entries
}

private func AgentRuntimeJournalUserTexts(_ conversation: AgentConversation) throws -> [String] {
    try AgentRuntimeJournalEntries(conversation).compactMap { entry -> String? in
        guard case .message(let message) = entry, case .user(let user) = message.message else { return nil }
        switch user.content {
        case .text(let text): return text
        case .blocks(let blocks):
            return blocks.compactMap { if case .text(let text) = $0 { return text.text }; return nil }.joined(separator: "\n")
        }
    }
}

private func AgentRuntimeCompactions(_ conversation: AgentConversation) throws -> [CompactionEntry] {
    try AgentRuntimeJournalEntries(conversation).compactMap { entry in
        if case .compaction(let compaction) = entry { return compaction }
        return nil
    }
}

/// Provider IDs can recur in later batches. Each assistant batch must still
/// have exactly its paired tool results before a user or assistant follows.
private func AgentRuntimeRequireToolPairs(_ request: URLRequest) throws {
    var pending: [String] = []
    for message in try AgentRuntimeMessages(request) {
        let role = message["role"] as? String
        if role == "tool" {
            guard let id = message["tool_call_id"] as? String,
                  let index = pending.firstIndex(of: id) else {
                throw AgentRuntimeCheckFailure(description: "a real provider request contains an orphan or mismatched tool result")
            }
            pending.remove(at: index)
        } else {
            try AgentRuntimeRequire(pending.isEmpty, "a provider request split a tool-call/result batch")
            let calls = message["tool_calls"] as? [[String: Any]] ?? []
            pending = calls.compactMap { $0["id"] as? String }
            try AgentRuntimeRequire(pending.count == calls.count, "a projected tool call lost its provider ID")
        }
    }
    try AgentRuntimeRequire(pending.isEmpty, "a provider request ended with an unpaired tool call")
}

private func AgentRuntimeConfiguration(_ endpoint: String = "https://service.invalid/v1/chat/completions?api-version=2025-01-01-preview") -> ModelServiceConfiguration {
    ModelServiceConfiguration(endpointURL: URL(string: endpoint)!, modelIdentifier: "runtime-model")
}

@MainActor
private func AgentRuntimeWait(_ message: String, within seconds: Int = 5, condition: @MainActor () async -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
    while !(await condition()) {
        guard ContinuousClock.now < deadline else { throw AgentRuntimeCheckFailure(description: message) }
        try await Task.sleep(for: .milliseconds(5))
    }
}

@MainActor
private func AgentRuntimeWaitForIdle(_ controller: AgentConversationController, within seconds: Int = 5) async throws {
    try await AgentRuntimeWait("controller did not finish its real Pi run", within: seconds) { !controller.isRunning }
    await controller.waitForIdle()
}

/// One-way latch for observations made on detached tasks; reading it later
/// must not race the writer.
private final class AgentRuntimeAtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false
    var value: Bool { lock.withLock { raised } }
    func raise() { lock.withLock { raised = true } }
}

private func AgentRuntimeMessages(_ request: URLRequest) throws -> [[String: Any]] {
    guard let body = request.httpBody,
          let object = try JSONSerialization.jsonObject(with: body) as? [String: Any],
          let messages = object["messages"] as? [[String: Any]] else {
        throw AgentRuntimeCheckFailure(description: "Pi did not upload a chat-completions message body")
    }
    return messages
}

private func AgentRuntimeTranscript(_ conversation: AgentConversation) -> String {
    conversation.messages.compactMap(\.asMessage).map { messageToOrderedJSON($0).serialized() }.joined(separator: "\n")
}

private func AgentRuntimeDisk(_ directory: URL) throws -> String {
    String(decoding: try Data(contentsOf: directory.appendingPathComponent("conversations.json")), as: UTF8.self)
}

private func AgentRuntimeFrame(delta: [String: Any], reason: String? = nil) throws -> Data {
    let object: [String: Any] = [
        "id": "runtime-response", "object": "chat.completion.chunk", "created": 1, "model": "runtime-model",
        "choices": [["index": 0, "delta": delta, "finish_reason": reason as Any? ?? NSNull()]]
    ]
    let json = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    return Data("data: ".utf8) + json + Data("\n\n".utf8)
}

private func AgentRuntimeText(_ text: String) throws -> Data {
    try AgentRuntimeFrame(delta: ["role": "assistant", "content": text]) + AgentRuntimeEnd()
}

private func AgentRuntimeEnd(_ reason: String = "stop") throws -> Data {
    try AgentRuntimeFrame(delta: [:], reason: reason) + Data("data: [DONE]\n\n".utf8)
}

private func AgentRuntimeToolCalls(_ calls: [(String, String)]) throws -> Data {
    let values: [[String: Any]] = try calls.enumerated().map { index, call in
        let arguments = try JSONSerialization.data(withJSONObject: ["value": call.1])
        return [
            "index": index, "id": call.0, "type": "function",
            "function": ["name": "runtime_echo", "arguments": String(decoding: arguments, as: UTF8.self)]
        ]
    }
    return try AgentRuntimeFrame(delta: ["role": "assistant", "tool_calls": values]) + AgentRuntimeEnd("tool_calls")
}

private func AgentRuntimeChunks(_ data: Data) -> AsyncThrowingStream<Data, Error> {
    AsyncThrowingStream { continuation in
        // Split JSON, SSE delimiters, and multibyte text at arbitrary byte offsets.
        for offset in stride(from: 0, to: data.count, by: 7) {
            continuation.yield(data.subdata(in: offset..<min(offset + 7, data.count)))
        }
        continuation.finish()
    }
}

private func AgentRuntimeResponse(
    _ request: URLRequest,
    body: AsyncThrowingStream<Data, Error>,
    status: Int = 200
) throws -> (AsyncThrowingStream<Data, Error>, HTTPURLResponse) {
    guard let url = request.url,
          let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/event-stream"]) else {
        throw AgentRuntimeCheckFailure(description: "transport received no complete HTTP endpoint")
    }
    return (body, response)
}

@MainActor
private func AgentRuntimeCheckStreamingAndHistory(_ directory: URL) async throws {
    let configuration = AgentRuntimeConfiguration()
    let credentials = AgentRuntimeCredentials(endpoint: configuration.endpointURL)
    let first = AgentRuntimeControlledBody()
    defer { first.finish() }
    let transport = AgentRuntimeRecordingTransport { request, index in
        if index == 1 { return try AgentRuntimeResponse(request, body: first.open()) }
        let reply = index == 2 ? "The blue project is remembered." : "Restored blue project."
        return try AgentRuntimeResponse(request, body: AgentRuntimeChunks(AgentRuntimeText(reply)))
    }
    let store = ConversationStore(directory: directory)
    let controller = AgentConversationController(store: store, credentialProvider: credentials, transport: transport)
    controller.submit("Remember the blue project.", configuration: configuration)
    try await AgentRuntimeWait("Pi did not open its first HTTP byte stream") { first.isOpen }
    first.send(try AgentRuntimeFrame(delta: ["role": "assistant", "content": "Blue "]))
    try await AgentRuntimeWait("partial text was not delivered before response completion") { controller.streamingText == "Blue " }
    try AgentRuntimeRequire(controller.isRunning, "partial text was represented as an already finished run")
    first.send(try AgentRuntimeFrame(delta: ["content": "remembered.😀"]))
    try await AgentRuntimeWait("successive text deltas were not appended") { controller.streamingText == "Blue remembered.😀" }
    first.send(try AgentRuntimeEnd())
    first.finish()
    try await AgentRuntimeWaitForIdle(controller)
    try AgentRuntimeRequire(controller.conversation.status == .ready, "a successful streamed reply did not finish ready")
    try AgentRuntimeRequire(controller.streamingText.isEmpty && controller.conversation.visibleEntries.last?.text == "Blue remembered.😀", "the completed assistant reply was lost or duplicated in the streaming state")

    controller.submit("Which project should we continue?", configuration: configuration)
    try await AgentRuntimeWaitForIdle(controller)
    let requests = await transport.requests
    try AgentRuntimeRequire(requests.count == 2, "a text-only run made unexpected model calls")
    let secondBody = String(decoding: requests[1].httpBody ?? Data(), as: UTF8.self)
    try AgentRuntimeRequire(secondBody.contains("Remember the blue project.") && secondBody.contains("Blue remembered.") && secondBody.contains("Which project should we continue?"), "a second Pi run did not send the authoritative prior conversation")

    let restored = AgentConversationController(store: ConversationStore(directory: directory), credentialProvider: credentials, transport: transport)
    await restored.restoreLatest()
    try AgentRuntimeRequire(restored.conversation.id == controller.conversation.id, "restore did not reopen the saved conversation")
    restored.submit("Continue after reopening.", configuration: configuration)
    try await AgentRuntimeWaitForIdle(restored)
    let afterRestore = await transport.requests
    try AgentRuntimeRequire(afterRestore.count == 3, "a restored run made unexpected model calls")
    let restoredBody = String(decoding: afterRestore[2].httpBody ?? Data(), as: UTF8.self)
    try AgentRuntimeRequire(restoredBody.contains("Remember the blue project.") && restoredBody.contains("The blue project is remembered.") && restoredBody.contains("Continue after reopening."), "reopened UI history was not restored into the real model request")
    try AgentRuntimeRequire(!AgentRuntimeDisk(directory).contains(AgentRuntimeKey), "model credentials entered persisted text history")
}

@MainActor
private func AgentRuntimeCheckSessionIsolation(_ directory: URL) async throws {
    let configuration = AgentRuntimeConfiguration()
    let credentials = AgentRuntimeCredentials(endpoint: configuration.endpointURL)
    let probe = AgentRuntimeEchoProbe()
    let transport = AgentRuntimeRecordingTransport { request, _ in
        let messages = try AgentRuntimeMessages(request)
        let latest = messages.last { $0["role"] as? String == "user" }.map(AgentRuntimeContentText) ?? ""
        let value: String
        if latest.contains("SESSION-ALPHA") { value = "SESSION-ALPHA" }
        else if latest.contains("SESSION-BETA") { value = "SESSION-BETA" }
        else { throw AgentRuntimeCheckFailure(description: "isolation fixture could not decode the current user's session marker") }
        let hasResult = messages.contains {
            $0["role"] as? String == "tool" && AgentRuntimeContentText($0).contains("echo-result:\(value)")
        }
        let data = try hasResult ? AgentRuntimeText("Saved \(value).") : AgentRuntimeToolCalls([("shared-provider-id", value)])
        return try AgentRuntimeResponse(request, body: AgentRuntimeChunks(data))
    }
    let controller = AgentConversationController(store: ConversationStore(directory: directory), credentialProvider: credentials, transport: transport)
    let echo = AgentRuntimeEchoTool(probe)
    controller.submit("Remember SESSION-ALPHA.", configuration: configuration, additionalTools: [echo])
    try await AgentRuntimeWaitForIdle(controller)
    try AgentRuntimeRequire(controller.conversation.status == .ready, "the first isolated session did not finish ready")
    let firstExecutions = await probe.values
    try AgentRuntimeRequire(firstExecutions == ["SESSION-ALPHA"], "the isolation fixture routed the initial Alpha request to the wrong Swift tool value: \(firstExecutions)")
    let alphaID = controller.conversation.id
    let alphaJournal = controller.conversation.piSessionJSONL
    try AgentRuntimeRequire(try AgentRuntimeJournalEntries(controller.conversation).count > 0, "the first session did not persist Pi history")

    await controller.newConversation()
    controller.submit("Remember SESSION-BETA.", configuration: configuration, additionalTools: [echo])
    try await AgentRuntimeWaitForIdle(controller)
    let betaID = controller.conversation.id
    try AgentRuntimeRequire(controller.conversation.status == .ready && betaID != alphaID, "newConversation reused the previous session identity")
    let bothExecutions = await probe.values
    try AgentRuntimeRequire(bothExecutions == ["SESSION-ALPHA", "SESSION-BETA"], "the isolation fixture did not execute the two distinct session values: \(bothExecutions)")
    try AgentRuntimeRequire(!(controller.conversation.piSessionJSONL ?? "").contains("SESSION-ALPHA"), "the new Pi journal contains the previous session")

    await controller.openConversation(id: alphaID)
    try AgentRuntimeRequire(controller.conversation.piSessionJSONL == alphaJournal, "opening another conversation replaced its authoritative Pi branch")
    controller.submit("Continue SESSION-ALPHA.", configuration: configuration, additionalTools: [echo])
    try await AgentRuntimeWaitForIdle(controller)
    try AgentRuntimeRequire(controller.conversation.status == .ready, "the reopened first session could not continue")
    let alphaRequest = (await transport.requests).last!
    let alphaBody = String(decoding: alphaRequest.httpBody ?? Data(), as: UTF8.self)
    try AgentRuntimeRequire(alphaBody.contains("Saved SESSION-ALPHA.") && !alphaBody.contains("SESSION-BETA"), "reopening the first Pi session mixed the second session's history")

    await controller.openConversation(id: betaID)
    controller.submit("Continue SESSION-BETA.", configuration: configuration, additionalTools: [echo])
    try await AgentRuntimeWaitForIdle(controller)
    let requests = await transport.requests
    let betaBody = String(decoding: requests.last!.httpBody ?? Data(), as: UTF8.self)
    try AgentRuntimeRequire(controller.conversation.status == .ready && betaBody.contains("Saved SESSION-BETA.") && !betaBody.contains("SESSION-ALPHA"), "reopening the second Pi session mixed the first session's history")
    let executions = await probe.values
    try AgentRuntimeRequire(requests.count == 6 && executions == ["SESSION-ALPHA", "SESSION-BETA"], "switching sessions replayed a previously completed tool")
    for request in requests { try AgentRuntimeRequireToolPairs(request) }
    let persisted = await ConversationStore(directory: directory).all()
    try AgentRuntimeRequire(persisted.count == 2 && persisted.allSatisfy { $0.piSessionJSONL != nil }, "session switching failed to persist two independent Pi journals")
}

@MainActor
private func AgentRuntimeCheckRapidConversationSwitch(_ directory: URL) async throws {
    let configuration = AgentRuntimeConfiguration()
    let old = AgentRuntimeControlledBody()
    let fresh = AgentRuntimeControlledBody()
    defer { old.finish(); fresh.finish() }
    let cleanupGate = AgentRuntimeHostCleanupGate()
    defer { Task { await cleanupGate.release() } }
    let transport = AgentRuntimeRecordingTransport { request, index in
        if index == 1 { return try AgentRuntimeResponse(request, body: old.open()) }
        if index == 2 { return try AgentRuntimeResponse(request, body: fresh.open()) }
        return try AgentRuntimeResponse(request, body: AgentRuntimeChunks(AgentRuntimeText("Final independent session.")))
    }
    let store = ConversationStore(directory: directory)
    let controller = AgentConversationController(store: store, credentialProvider: AgentRuntimeCredentials(endpoint: configuration.endpointURL), transport: transport)
    defer { controller.stop() }
    var finishingFirst = false
    var finishes = 0
    controller.onRunFinished = { _ in
        finishes += 1
        if finishes == 1 {
            finishingFirst = true
            await cleanupGate.wait()
        }
    }
    controller.submit("RAPID-OLD-USER", configuration: configuration)
    try await AgentRuntimeWait("the old stream did not open before rapid switching") { old.isOpen }
    old.send(try AgentRuntimeFrame(delta: ["role": "assistant", "content": "RAPID-OLD-PARTIAL"]))
    try await AgentRuntimeWait("the old partial did not arrive before switching") { controller.streamingText == "RAPID-OLD-PARTIAL" }
    let oldID = controller.conversation.id
    controller.stop()
    let switching = Task { @MainActor in await controller.newConversation() }
    try await AgentRuntimeWait("newConversation did not await the stopped run's host cleanup") { finishingFirst && controller.isSwitchingConversation }
    let acceptedWhileSwitching = controller.submit("MUST-NOT-QUEUE-DURING-SWITCH", configuration: configuration)
    try AgentRuntimeRequire(!acceptedWhileSwitching && controller.pendingInformationCount == 0, "a rapid submission was accepted into a session being replaced")
    await cleanupGate.release()
    await switching.value
    try AgentRuntimeRequire(!controller.isRunning && !controller.isStopping && !controller.isSwitchingConversation && controller.conversation.id != oldID, "newConversation completed with stale run or switch state")
    try AgentRuntimeRequire(controller.submit("RAPID-FRESH-USER", configuration: configuration), "the first submission after rapid stop/new was rejected")
    try await AgentRuntimeWait("rapid switching did not start a fresh Pi session") { fresh.isOpen }
    old.send(try AgentRuntimeText("OBSOLETE-SWITCH-EVENT"))
    old.finish()
    fresh.send(try AgentRuntimeFrame(delta: ["role": "assistant", "content": "Fresh switch reply."]))
    try await AgentRuntimeWait("the fresh session did not own streamed events") { controller.streamingText == "Fresh switch reply." }
    let middleID = controller.conversation.id
    controller.stop()
    await controller.newConversation()
    try AgentRuntimeRequire(controller.conversation.id != middleID && controller.conversation.visibleEntries.isEmpty, "a second immediate stop/new retained the stopped session")
    try AgentRuntimeRequire(controller.submit("RAPID-FINAL-USER", configuration: configuration), "a second rapid stop/new left the controller busy")
    try await AgentRuntimeWaitForIdle(controller)
    let requests = await transport.requests
    try AgentRuntimeRequire(requests.count == 3 && finishes == 3 && controller.conversation.status == .ready, "rapid switching duplicated model runs or host cleanup")
    for request in requests.dropFirst() {
        let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
        try AgentRuntimeRequire(!body.contains("RAPID-OLD") && !body.contains("OBSOLETE-SWITCH-EVENT") && !body.contains("MUST-NOT-QUEUE"), "a replaced session's messages entered a fresh model request")
    }
    let stopped = await store.load(id: oldID)
    try AgentRuntimeRequire(stopped?.status == .stopped && stopped?.visibleEntries.contains { $0.text == "RAPID-OLD-PARTIAL" } == true, "rapid switching lost the stopped session's partial reply")
    try AgentRuntimeRequire(!(controller.conversation.piSessionJSONL ?? "").contains("RAPID-OLD"), "late stopped-session events entered the final Pi journal")
}

@MainActor
private func AgentRuntimeCheckStopDuringRetry(_ directory: URL) async throws {
    let configuration = AgentRuntimeConfiguration()
    let transport = AgentRuntimeRecordingTransport { request, _ in
        let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
        if body.contains("AFTER-RETRY-STOP") {
            return try AgentRuntimeResponse(request, body: AgentRuntimeChunks(AgentRuntimeText("Fresh turn after retry stop.")))
        }
        return try AgentRuntimeResponse(request, body: AgentRuntimeChunks(Data("discarded upstream error".utf8)), status: 503)
    }
    let controller = AgentConversationController(store: ConversationStore(directory: directory), credentialProvider: AgentRuntimeCredentials(endpoint: configuration.endpointURL), transport: transport)
    defer { controller.stop() }
    controller.submit("STOP-DURING-PI-RETRY", configuration: configuration)
    try await AgentRuntimeWait("Pi did not schedule an automatic retry") {
        let requestCount = await transport.requests.count
        return controller.isRunning && controller.toolStatus?.contains("正在重试") == true && requestCount == 1
    }
    let stoppedAt = ContinuousClock.now
    controller.stop()
    try await AgentRuntimeWaitForIdle(controller, within: 2)
    try AgentRuntimeRequire(controller.conversation.status == .stopped && stoppedAt.duration(to: .now) < .seconds(2), "abort did not promptly stop Pi's retry backoff")
    // Cross the entire 1s + 2s retry window; an orphan post-run retry task
    // would open another HTTP request during this interval.
    try await Task.sleep(for: .milliseconds(3_300))
    try AgentRuntimeRequire(await transport.requests.count == 1, "a stopped Pi retry task opened a later HTTP request")
    try AgentRuntimeRequire(controller.submit("AFTER-RETRY-STOP", configuration: configuration), "stopping automatic retry left the controller busy")
    try await AgentRuntimeWaitForIdle(controller)
    let requestCount = await transport.requests.count
    try AgentRuntimeRequire(controller.conversation.status == .ready && requestCount == 2, "a turn after aborting retry did not start exactly one clean request")
    try AgentRuntimeRequire(controller.conversation.visibleEntries.last?.text == "Fresh turn after retry stop.", "the post-retry-stop reply was lost")
}

private actor AgentRuntimeObservationDriver: DeviceDriver {
    nonisolated let capabilities: Set<DeviceCapability> = [.accessibilityRead, .openApp]
    private(set) var observationCount = 0
    private(set) var executionCount = 0
    private let authorization: AgentRuntimeSystemAuthorization?

    init(authorization: AgentRuntimeSystemAuthorization? = nil) { self.authorization = authorization }

    var awaitingSystemAuthorization: Bool {
        get async { authorization?.isWaiting ?? false }
    }

    func observe() async -> ObservationResult {
        observationCount += 1
        if observationCount == 1, let authorization, !(await authorization.wait()) {
            return .unavailable(.cancelled)
        }
        return .available(DeviceObservation(deviceID: "phone", foregroundAppID: "reader", revision: UInt64(observationCount), source: .accessibilityTree, elements: [ObservedElement(identifier: "news", label: "NBA")]))
    }
    func currentContext() async throws -> DeviceContext {
        DeviceContext(deviceID: "phone", foregroundAppID: "reader", observationRevision: UInt64(observationCount))
    }
    func perform(_ action: Action, using observation: DeviceObservation) async throws -> ActionReceipt {
        executionCount += 1
        return ActionReceipt(delivery: .sent)
    }
}

/// Models one system permission request that remains inside observe until allowed
/// or cancelled. Status reads use a separate lock and never await that request.
private final class AgentRuntimeSystemAuthorization: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting = false
    private var allowed = false
    private var cancelled = false

    var isWaiting: Bool { lock.withLock { waiting } }
    var wasCancelled: Bool { lock.withLock { cancelled } }
    func allow() { lock.withLock { allowed = true } }

    func wait() async -> Bool {
        lock.withLock { waiting = true }
        defer { lock.withLock { waiting = false } }
        do {
            while !lock.withLock({ allowed }) {
                try Task.checkCancellation()
                try await Task.sleep(for: .milliseconds(5))
            }
            try Task.checkCancellation()
            return true
        } catch {
            lock.withLock { cancelled = true }
            return false
        }
    }
}

private func AgentRuntimeAuthorizationCalls(includeAction: Bool = false) throws -> Data {
    var calls: [[String: Any]] = [
        ["index": 0, "id": "authorization-observe", "type": "function",
         "function": ["name": "device_observe", "arguments": "{}"]]
    ]
    if includeAction {
        let arguments: [String: Any] = ["observationRevision": "1", "action": ["kind": "openApp", "bundleID": "app.reader"]]
        calls.append(["index": 1, "id": "authorization-act", "type": "function",
                      "function": ["name": "device_act", "arguments": String(decoding: try JSONSerialization.data(withJSONObject: arguments), as: UTF8.self)]])
    }
    return try AgentRuntimeFrame(delta: ["role": "assistant", "tool_calls": calls]) + AgentRuntimeEnd("tool_calls")
}

@MainActor
private func AgentRuntimeCheckSystemAuthorizationWait(_ directory: URL) async throws {
    let configuration = AgentRuntimeConfiguration()
    let authorization = AgentRuntimeSystemAuthorization()
    let driver = AgentRuntimeObservationDriver(authorization: authorization)
    let policy = TaskNavigationAuthorizer()
    let coordinator = ExecutionCoordinator(driver: driver, authorizer: policy)
    let tools = DeviceAgentTools(coordinator: coordinator, authorizer: policy, modelIdentifier: configuration.modelIdentifier)
    try AgentRuntimeRequire(await UnavailableDeviceDriver().awaitingSystemAuthorization == false, "the default driver reported a permission wait")
    try AgentRuntimeRequire(await tools.awaitingSystemAuthorization == false, "idle device tools reported a permission wait")
    let followUp = AgentRuntimeControlledBody()
    defer { followUp.finish() }
    let transport = AgentRuntimeRecordingTransport { request, index in
        try AgentRuntimeResponse(request, body: index == 1 ? AgentRuntimeChunks(AgentRuntimeAuthorizationCalls()) : followUp.open())
    }
    let controller = AgentConversationController(
        store: ConversationStore(directory: directory), credentialProvider: AgentRuntimeCredentials(endpoint: configuration.endpointURL),
        transport: transport, limits: AgentLimits(stallTimeout: 1)
    )
    defer { controller.stop() }
    var progress: [Bool] = []
    controller.onProgressChanged = { [weak controller] in progress.append(controller?.awaitingSystemAuthorization ?? false) }
    controller.submit("Wait for system permission, then read the screen.", configuration: configuration, deviceTools: tools)
    try await AgentRuntimeWait("observation did not enter the pending permission request") { authorization.isWaiting }
    try AgentRuntimeRequire(await coordinator.awaitingSystemAuthorization, "the coordinator did not forward pending system permission")
    try AgentRuntimeRequire(await tools.awaitingSystemAuthorization, "active device tools did not forward pending system permission")
    try await Task.sleep(for: .milliseconds(1_600))
    try AgentRuntimeRequire(controller.isRunning && !authorization.wasCancelled, "pending system permission was killed by the short stall watchdog")
    try AgentRuntimeRequire(controller.awaitingSystemAuthorization && progress.contains(true), "the host did not receive the permission wait state")
    try AgentRuntimeRequire(controller.toolStatus == "正在观察设备…", "the permission wait changed the existing tool status mapping")
    try AgentRuntimeRequire(await transport.requests.count == 1, "pending permission escaped observe or advanced the model loop")
    authorization.allow()
    try await AgentRuntimeWait("permission completion did not resume the model loop") { followUp.isOpen }
    try await AgentRuntimeWait("permission completion did not clear the host wait state") { !controller.awaitingSystemAuthorization }
    // No Pi event follows until the frame below: leaving the wait must grant a
    // fresh stall interval instead of reusing the time spent awaiting permission.
    try await Task.sleep(for: .milliseconds(600))
    try AgentRuntimeRequire(controller.isRunning, "leaving the permission wait immediately tripped the stale activity clock")
    followUp.send(try AgentRuntimeText("System permission granted; observation completed."))
    followUp.finish()
    try await AgentRuntimeWaitForIdle(controller)
    try AgentRuntimeRequire(controller.conversation.status == .ready && controller.conversation.visibleEntries.last?.text == "System permission granted; observation completed.", "the authorized observation did not finish successfully")
    try AgentRuntimeRequire(!controller.awaitingSystemAuthorization && progress.last == false, "successful finish left the host permission state set")
    try AgentRuntimeRequire(await tools.awaitingSystemAuthorization == false, "finished tools retained the permission wait state")
    let observationCount = await driver.observationCount
    let executionCount = await driver.executionCount
    try AgentRuntimeRequire(observationCount == 1 && executionCount == 0, "permission completion duplicated observation or submitted input")
}

@MainActor
private func AgentRuntimeCheckSystemAuthorizationStop(_ directory: URL) async throws {
    let configuration = AgentRuntimeConfiguration()
    let authorization = AgentRuntimeSystemAuthorization()
    let driver = AgentRuntimeObservationDriver(authorization: authorization)
    let policy = TaskNavigationAuthorizer()
    let tools = DeviceAgentTools(coordinator: ExecutionCoordinator(driver: driver, authorizer: policy), authorizer: policy, modelIdentifier: configuration.modelIdentifier)
    let fresh = AgentRuntimeControlledBody()
    defer { fresh.finish() }
    let transport = AgentRuntimeRecordingTransport { request, index in
        try AgentRuntimeResponse(request, body: index == 1 ? AgentRuntimeChunks(AgentRuntimeAuthorizationCalls(includeAction: true)) : fresh.open())
    }
    let controller = AgentConversationController(
        store: ConversationStore(directory: directory), credentialProvider: AgentRuntimeCredentials(endpoint: configuration.endpointURL),
        transport: transport, limits: AgentLimits(stallTimeout: 1)
    )
    defer { controller.stop() }
    controller.submit("Stop while system permission is pending.", configuration: configuration, deviceTools: tools)
    try await AgentRuntimeWait("the host never exposed pending system permission before stop") { controller.awaitingSystemAuthorization }
    let stoppedAt = ContinuousClock.now
    controller.stop()
    try await AgentRuntimeWait("stop did not promptly finish the permission wait", within: 1) { !controller.isRunning }
    await controller.waitForIdle()
    try AgentRuntimeRequire(stoppedAt.duration(to: .now) < .seconds(1), "stopping permission waited for its external answer")
    try AgentRuntimeRequire(controller.conversation.status == .stopped && authorization.wasCancelled && !authorization.isWaiting, "stop did not cancel the real pending observation")
    let toolsWaitingAfterStop = await tools.awaitingSystemAuthorization
    try AgentRuntimeRequire(!controller.awaitingSystemAuthorization && !toolsWaitingAfterStop, "stop retained a permission wait flag")
    try AgentRuntimeRequire(await transport.requests.count == 1, "stop advanced the old model loop")
    controller.submit("Continue with a fresh chat turn.", configuration: configuration, deviceTools: tools)
    try await AgentRuntimeWait("a turn after permission cancellation did not start") { fresh.isOpen }
    authorization.allow()
    try await Task.sleep(for: .milliseconds(350))
    try AgentRuntimeRequire(controller.isRunning && !controller.awaitingSystemAuthorization, "a late permission answer polluted the next run")
    let executionCount = await driver.executionCount
    let observationCount = await driver.observationCount
    try AgentRuntimeRequire(executionCount == 0 && observationCount == 1, "a late permission answer dispatched the queued old action")
    fresh.send(try AgentRuntimeText("Fresh turn after permission stop."))
    fresh.finish()
    try await AgentRuntimeWaitForIdle(controller)
    try AgentRuntimeRequire(controller.conversation.status == .ready && !controller.awaitingSystemAuthorization, "the next turn did not recover from the permission stop")
    try AgentRuntimeRequire(await transport.requests.count == 2, "permission cancellation retried or replayed the old run")
}

@MainActor
private func AgentRuntimeCheckSystemAuthorizationBudget(_ directory: URL) async throws {
    let configuration = AgentRuntimeConfiguration()
    let authorization = AgentRuntimeSystemAuthorization()
    let driver = AgentRuntimeObservationDriver(authorization: authorization)
    let policy = TaskNavigationAuthorizer()
    let tools = DeviceAgentTools(coordinator: ExecutionCoordinator(driver: driver, authorizer: policy), authorizer: policy, modelIdentifier: configuration.modelIdentifier)
    let transport = AgentRuntimeRecordingTransport { request, _ in
        try AgentRuntimeResponse(request, body: AgentRuntimeChunks(AgentRuntimeAuthorizationCalls(includeAction: true)))
    }
    let controller = AgentConversationController(
        store: ConversationStore(directory: directory), credentialProvider: AgentRuntimeCredentials(endpoint: configuration.endpointURL),
        transport: transport, limits: AgentLimits(maxDuration: 1, stallTimeout: 1)
    )
    defer { controller.stop() }
    controller.submit("System permission must respect the duration budget.", configuration: configuration, deviceTools: tools)
    try await AgentRuntimeWait("the budget check never entered system permission wait") { controller.awaitingSystemAuthorization }
    try await AgentRuntimeWait("system permission bypassed maxDuration", within: 3) { !controller.isRunning }
    await controller.waitForIdle()
    try AgentRuntimeRequire(controller.conversation.status == .failed && controller.statusMessage == AgentServiceError.budgetExhausted("运行时长达到上限").errorDescription, "device stopped masked the system permission duration budget")
    try AgentRuntimeRequire(authorization.wasCancelled && !controller.awaitingSystemAuthorization, "duration exhaustion left permission waiting")
    try AgentRuntimeRequire(await tools.awaitingSystemAuthorization == false, "budget exhaustion left tools awaiting permission")
    let requestCount = await transport.requests.count
    let executionCount = await driver.executionCount
    try AgentRuntimeRequire(requestCount == 1 && executionCount == 0, "duration exhaustion allowed another model call or device input")
    try AgentRuntimeRequire(controller.lastRunBudget?.modelCalls == 1 && controller.lastRunBudget?.toolCalls == 1, "pending permission corrupted real budget accounting")
}

@MainActor
private func AgentRuntimeCheckDeviceObservationOrdering(_ directory: URL) async throws {
    let configuration = AgentRuntimeConfiguration()
    let driver = AgentRuntimeObservationDriver()
    let policy = TaskNavigationAuthorizer()
    let tools = DeviceAgentTools(coordinator: ExecutionCoordinator(driver: driver, authorizer: policy), authorizer: policy, modelIdentifier: configuration.modelIdentifier)
    let transport = AgentRuntimeRecordingTransport { request, index in
        if index <= 2 {
            if index == 2 {
                let messages = try AgentRuntimeMessages(request)
                let text = String(decoding: try JSONSerialization.data(withJSONObject: messages), as: UTF8.self)
                try AgentRuntimeRequire(text.contains("device_observe"), "ordering correction never reached the model")
            }
            let name = index == 1 ? "device_act" : "device_observe"
            let arguments: [String: Any] = index == 1 ? ["observationRevision": "0", "action": ["kind": "openApp", "bundleID": "app.reader"]] : [:]
            let json = String(decoding: try JSONSerialization.data(withJSONObject: arguments), as: UTF8.self)
            let frame = try AgentRuntimeFrame(delta: ["role": "assistant", "tool_calls": [["index": 0, "id": "ordering-\(index)", "type": "function", "function": ["name": name, "arguments": json]]]]) + AgentRuntimeEnd("tool_calls")
            return try AgentRuntimeResponse(request, body: AgentRuntimeChunks(frame))
        }
        return try AgentRuntimeResponse(request, body: AgentRuntimeChunks(AgentRuntimeText("Observed after correcting tool order.")))
    }
    let controller = AgentConversationController(store: ConversationStore(directory: directory), credentialProvider: AgentRuntimeCredentials(endpoint: configuration.endpointURL), transport: transport)
    var deviceCleanupCalls = 0
    controller.onRunFinished = { usedDeviceTools in if usedDeviceTools { deviceCleanupCalls += 1 } }
    controller.submit("Read the news", configuration: configuration, deviceTools: tools)
    try await AgentRuntimeWaitForIdle(controller)
    try AgentRuntimeRequire(deviceCleanupCalls == 1, "device usage was not reported to the host cleanup")
    try AgentRuntimeRequire(await driver.executionCount == 0, "an action without an observation reached the driver")
    try AgentRuntimeRequire(await driver.observationCount == 1, "the model could not recover by observing")
    try AgentRuntimeRequire(await transport.requests.count == 3, "ordering correction did not resume the Pi loop")
    try AgentRuntimeRequire(controller.conversation.visibleEntries.last?.text == "Observed after correcting tool order.", "ordering correction lost the final reply")
}

private actor AgentRuntimeBatchDriver: DeviceDriver {
    nonisolated let capabilities: Set<DeviceCapability> = Set(DeviceCapability.allCases)
    private(set) var observationCount = 0
    private(set) var executionCount = 0
    private(set) var executedRevisions: [UInt64] = []

    func observe() async -> ObservationResult {
        observationCount += 1
        // Real navigation changes the visible content on every step; the
        // labels evolving is what keeps stall detection (signal A) quiet.
        return .available(DeviceObservation(
            deviceID: "phone", foregroundAppID: "reader", revision: UInt64(observationCount),
            source: .accessibilityTree,
            elements: (1...8).map { index in
                ObservedElement(identifier: "el\(index)", label: "Item \(observationCount)-\(index)")
            }
        ))
    }

    func currentContext() async throws -> DeviceContext {
        DeviceContext(deviceID: "phone", foregroundAppID: "reader", observationRevision: UInt64(observationCount))
    }

    func perform(_ action: Action, using observation: DeviceObservation) async throws -> ActionReceipt {
        executionCount += 1
        executedRevisions.append(observation.revision)
        return ActionReceipt(delivery: .sent)
    }
}

private func AgentRuntimeBatchTapStep(_ element: String) -> [String: Any] { ["action": ["kind": "tap", "elementID": element]] }

@MainActor
private func AgentRuntimeCheckBatchNavigationModelCalls(_ directory: URL) async throws {
    // A 15-step navigation in three model calls: one response carries the
    // observation plus an eight-step batch, the next a seven-step batch, the
    // last the final reply. The steps chain on fresh post-action observations
    // inside the batches, so no step is blind.
    let configuration = AgentRuntimeConfiguration()
    let driver = AgentRuntimeBatchDriver()
    let policy = TaskNavigationAuthorizer()
    let tools = DeviceAgentTools(coordinator: ExecutionCoordinator(driver: driver, authorizer: policy), authorizer: policy, modelIdentifier: configuration.modelIdentifier)
    let transport = AgentRuntimeRecordingTransport { request, index in
        if index == 1 {
            let arguments: [String: Any] = ["observationRevision": "1", "steps": (1...8).map { AgentRuntimeBatchTapStep("el\($0)") }]
            let calls: [[String: Any]] = [
                ["index": 0, "id": "batch-observe", "type": "function",
                 "function": ["name": "device_observe", "arguments": "{}"]],
                ["index": 1, "id": "batch-first", "type": "function",
                 "function": ["name": "device_act", "arguments": String(decoding: try JSONSerialization.data(withJSONObject: arguments), as: UTF8.self)]]
            ]
            let frame = try AgentRuntimeFrame(delta: ["role": "assistant", "tool_calls": calls]) + AgentRuntimeEnd("tool_calls")
            return try AgentRuntimeResponse(request, body: AgentRuntimeChunks(frame))
        }
        if index == 2 {
            let arguments: [String: Any] = ["observationRevision": "9", "steps": (1...7).map { AgentRuntimeBatchTapStep("el\($0)") }]
            let calls: [[String: Any]] = [
                ["index": 0, "id": "batch-second", "type": "function",
                 "function": ["name": "device_act", "arguments": String(decoding: try JSONSerialization.data(withJSONObject: arguments), as: UTF8.self)]]
            ]
            let frame = try AgentRuntimeFrame(delta: ["role": "assistant", "tool_calls": calls]) + AgentRuntimeEnd("tool_calls")
            return try AgentRuntimeResponse(request, body: AgentRuntimeChunks(frame))
        }
        return try AgentRuntimeResponse(request, body: AgentRuntimeChunks(AgentRuntimeText("Batch navigation finished.")))
    }
    let controller = AgentConversationController(store: ConversationStore(directory: directory), credentialProvider: AgentRuntimeCredentials(endpoint: configuration.endpointURL), transport: transport)
    controller.submit("Open the reader and tap through fifteen items", configuration: configuration, deviceTools: tools)
    try await AgentRuntimeWaitForIdle(controller, within: 60)
    try AgentRuntimeRequire(await transport.requests.count == 3, "a 15-step batched navigation made \(await transport.requests.count) model calls instead of 3")
    try AgentRuntimeRequire(await driver.executionCount == 15, "the batched navigation did not deliver all fifteen steps")
    let revisions = await driver.executedRevisions
    try AgentRuntimeRequire(revisions == Array(UInt64(1)...UInt64(15)), "batch steps did not chain on fresh observations in order")
    try AgentRuntimeRequire(controller.conversation.status == .ready, "the batched navigation did not finish ready")
    try AgentRuntimeRequire(controller.conversation.visibleEntries.last?.text == "Batch navigation finished.", "the final reply was lost after batching")
}

@MainActor
private func AgentRuntimeCheckMemoryCarriesAcrossSessions(_ directory: URL) async throws {
    // Teach a preference in one session (memory_save), then a fresh session
    // with the same store receives the memory block in its first model
    // request — the "like last time" loop end to end.
    let configuration = AgentRuntimeConfiguration()
    let directory_ = directory.appendingPathComponent("memory-store")
    let store = TaskMemoryStore(directory: directory_)
    let tools = DeviceAgentTools(
        coordinator: ExecutionCoordinator(driver: AgentRuntimeBatchDriver(), authorizer: TaskNavigationAuthorizer()),
        authorizer: TaskNavigationAuthorizer(), modelIdentifier: configuration.modelIdentifier, memory: store
    )
    let teachTransport = AgentRuntimeRecordingTransport { request, index in
        if index == 1 {
            let arguments: [String: Any] = ["kind": "preference", "content": "用户常去虎扑看 NBA"]
            let calls: [[String: Any]] = [
                ["index": 0, "id": "memory-save", "type": "function",
                 "function": ["name": "memory_save", "arguments": String(decoding: try JSONSerialization.data(withJSONObject: arguments), as: UTF8.self)]]
            ]
            let frame = try AgentRuntimeFrame(delta: ["role": "assistant", "tool_calls": calls]) + AgentRuntimeEnd("tool_calls")
            return try AgentRuntimeResponse(request, body: AgentRuntimeChunks(frame))
        }
        return try AgentRuntimeResponse(request, body: AgentRuntimeChunks(AgentRuntimeText("记住了。")))
    }
    let teacher = AgentConversationController(store: ConversationStore(directory: directory.appendingPathComponent("teach")), credentialProvider: AgentRuntimeCredentials(endpoint: configuration.endpointURL), transport: teachTransport)
    teacher.submit("记住：用户常去虎扑看 NBA", configuration: configuration, deviceTools: tools)
    try await AgentRuntimeWaitForIdle(teacher)
    try AgentRuntimeRequire(await teachTransport.requests.count == 2, "the memory_save run did not complete in two calls")

    let freshTools = DeviceAgentTools(
        coordinator: ExecutionCoordinator(driver: AgentRuntimeBatchDriver(), authorizer: TaskNavigationAuthorizer()),
        authorizer: TaskNavigationAuthorizer(), modelIdentifier: configuration.modelIdentifier, memory: store
    )
    freshTools.setMemoryContext(store.injectionText())
    // A device task observes first, so the memory block rides in with the
    // observation assembly (the device-task path; conversation-level
    // injection is host wiring outside tonight's scope).
    let replyTransport = AgentRuntimeRecordingTransport { request, index in
        if index == 1 {
            let calls: [[String: Any]] = [
                ["index": 0, "id": "fresh-observe", "type": "function",
                 "function": ["name": "device_observe", "arguments": "{}"]]
            ]
            let frame = try AgentRuntimeFrame(delta: ["role": "assistant", "tool_calls": calls]) + AgentRuntimeEnd("tool_calls")
            return try AgentRuntimeResponse(request, body: AgentRuntimeChunks(frame))
        }
        return try AgentRuntimeResponse(request, body: AgentRuntimeChunks(AgentRuntimeText("好的，虎扑看球。")))
    }
    let fresh = AgentConversationController(store: ConversationStore(directory: directory.appendingPathComponent("fresh")), credentialProvider: AgentRuntimeCredentials(endpoint: configuration.endpointURL), transport: replyTransport)
    fresh.submit("去虎扑看球", configuration: configuration, deviceTools: freshTools)
    try await AgentRuntimeWaitForIdle(fresh)
    let requests = await replyTransport.requests
    try AgentRuntimeRequire(requests.count == 2, "the fresh session made unexpected model calls")
    let body = String(decoding: requests[1].httpBody ?? Data(), as: UTF8.self)
    try AgentRuntimeRequire(body.contains("用户常去虎扑看 NBA"), "the fresh session's observation request lost the memory block")
    try AgentRuntimeRequire(body.contains("【记忆】"), "the memory block lost its header")
}

@MainActor
private func AgentRuntimeCheckSystemPromptStrategy(_ directory: URL) async throws {
    // The system prompt must carry the multi-task strategy layer: plan
    // narration, the twice-then-diverge rule, budget triage and honest
    // verification boundaries.
    let configuration = AgentRuntimeConfiguration()
    let transport = AgentRuntimeRecordingTransport { request, _ in
        try AgentRuntimeResponse(request, body: AgentRuntimeChunks(AgentRuntimeText("策略提示已就位。")))
    }
    let controller = AgentConversationController(store: ConversationStore(directory: directory), credentialProvider: AgentRuntimeCredentials(endpoint: configuration.endpointURL), transport: transport)
    controller.submit("长任务怎么执行？", configuration: configuration)
    try await AgentRuntimeWaitForIdle(controller)
    let requests = await transport.requests
    try AgentRuntimeRequire(requests.count == 1, "the strategy check made unexpected model calls")
    let body = String(decoding: requests[0].httpBody ?? Data(), as: UTF8.self)
    try AgentRuntimeRequire(body.contains("步骤顺序"), "the system prompt lost the plan-narration rule")
    try AgentRuntimeRequire(body.contains("连续失败两次"), "the system prompt lost the twice-then-diverge rule")
    try AgentRuntimeRequire(body.contains("最关键的一步"), "the system prompt lost the budget-triage rule")
    try AgentRuntimeRequire(body.contains("无法验证时明确说明"), "the system prompt lost the honest verification rule")
}

@MainActor
private func AgentRuntimeCheckHostLifecycle(_ directory: URL) async throws {
    for scenario in ["success", "failure", "stop"] {
        let configuration = AgentRuntimeConfiguration()
        let body = AgentRuntimeControlledBody()
        defer { body.finish() }
        let transport = AgentRuntimeRecordingTransport { request, _ in
            try AgentRuntimeResponse(request,
                body: scenario == "stop" ? body.open() : AgentRuntimeChunks(AgentRuntimeText("host-lifecycle-reply")),
                status: scenario == "failure" ? 401 : 200)
        }
        let store = ConversationStore(directory: directory.appendingPathComponent(scenario))
        let controller = AgentConversationController(store: store,
            credentialProvider: AgentRuntimeCredentials(endpoint: configuration.endpointURL), transport: transport)
        var completions = 0
        var receivedDeviceFlag = false
        var persistedBeforeCleanup = false
        var cleanupFinished = false
        var progressStates: [Bool] = []
        controller.onProgressChanged = { [weak controller] in progressStates.append(controller?.isRunning ?? false) }
        controller.onRunFinished = { [weak controller] usedDeviceTools in
            completions += 1
            receivedDeviceFlag = usedDeviceTools
            let saved = await store.all()
            persistedBeforeCleanup = saved.first?.status == controller?.conversation.status && saved.first?.status != .running
            await Task.yield()
            cleanupFinished = true
        }
        controller.submit("host lifecycle", configuration: configuration)
        if scenario == "stop" {
            try await AgentRuntimeWait("stop scenario did not start") { body.isOpen }
            controller.stop()
        }
        try await AgentRuntimeWaitForIdle(controller)
        try AgentRuntimeRequire(completions == 1 && cleanupFinished, "host cleanup did not finish exactly once before idle: \(scenario)")
        try AgentRuntimeRequire(persistedBeforeCleanup, "host returned before the final transcript was saved: \(scenario)")
        try AgentRuntimeRequire(!receivedDeviceFlag, "a text-only run requested a device return: \(scenario)")
        try AgentRuntimeRequire(progressStates.first == true && progressStates.last == false,
                                "background presentation did not receive both lifecycle boundaries: \(scenario)")
    }
}

@MainActor
private func AgentRuntimeCheckEndpoints(_ directory: URL) async throws {
    for (index, endpoint) in [
        "https://service.invalid/v1",
        "https://service.invalid/v1/",
        "https://service.invalid/v1/chat/completions",
        "https://service.invalid/v1/chat/completions/",
        "https://service.invalid/openai/deployments/chat/chat/completions?api-version=2025-01-01-preview"
    ].enumerated() {
        let configuration = AgentRuntimeConfiguration(endpoint)
        let credentials = AgentRuntimeCredentials(endpoint: configuration.endpointURL)
        let transport = AgentRuntimeRecordingTransport { request, _ in
            try AgentRuntimeResponse(request, body: AgentRuntimeChunks(AgentRuntimeText("route accepted")))
        }
        let store = ConversationStore(directory: directory.appendingPathComponent(String(index)))
        let controller = AgentConversationController(store: store, credentialProvider: credentials, transport: transport)
        controller.submit("Check this bound route.", configuration: configuration)
        try await AgentRuntimeWaitForIdle(controller)
        let requests = await transport.requests
        let lookups = await credentials.endpoints
        try AgentRuntimeRequire(controller.conversation.status == .ready && requests.count == 1, "Pi's generated route could not map to a configured full endpoint")
        let request = requests[0]
        try AgentRuntimeRequire(request.url?.absoluteString == endpoint && lookups == [configuration.endpointURL], "the final URL or credential lookup did not preserve the full endpoint binding")
        try AgentRuntimeRequire(request.httpMethod == "POST" && request.value(forHTTPHeaderField: "Authorization") == "Bearer \(AgentRuntimeKey)", "the provider request did not receive its endpoint-bound credential")
        try AgentRuntimeRequire(request.value(forHTTPHeaderField: "Content-Type") == "application/json" && request.value(forHTTPHeaderField: "Accept") == "text/event-stream", "the provider's HTTP content headers were lost")
        try AgentRuntimeRequire(request.value(forHTTPHeaderField: "User-Agent") == "xue", "the controlled model client was bypassed")
        let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
        try AgentRuntimeRequire(!body.contains(AgentRuntimeKey) && !body.contains("xue-keychain-managed") && !body.contains("Authorization"), "a real or placeholder credential entered the Pi JSON payload")
        let messages = try AgentRuntimeMessages(request)
        try AgentRuntimeRequire(messages.contains { $0["role"] as? String == "user" && AgentRuntimeContentText($0) == "Check this bound route." }, "the HTTP payload lost the user's message")
        try AgentRuntimeRequire(await transport.bufferedCalls == 0, "the Pi bridge collected an entire response instead of using bytes")
    }
}

@MainActor
private func AgentRuntimeCheckPartialReply(_ directory: URL) async throws {
    let configuration = AgentRuntimeConfiguration()
    let credentials = AgentRuntimeCredentials(endpoint: configuration.endpointURL)
    let body = AgentRuntimeControlledBody()
    defer { body.finish() }
    let transport = AgentRuntimeRecordingTransport { request, index in
        if index == 1 { return try AgentRuntimeResponse(request, body: body.open()) }
        return try AgentRuntimeResponse(request, body: AgentRuntimeChunks(AgentRuntimeText("Continued after the stop.")))
    }
    let store = ConversationStore(directory: directory)
    let controller = AgentConversationController(store: store, credentialProvider: credentials, transport: transport)
    controller.submit("Stop halfway through.", configuration: configuration)
    try await AgentRuntimeWait("Pi did not open its HTTP byte stream") { body.isOpen }
    body.send(try AgentRuntimeFrame(delta: ["role": "assistant", "content": "Partial reply kept."]))
    try await AgentRuntimeWait("the streamed prefix was not surfaced") { controller.streamingText == "Partial reply kept." }
    controller.stop()
    try await AgentRuntimeWaitForIdle(controller)
    try AgentRuntimeRequire(controller.conversation.status == .stopped, "a stopped run did not record the stopped status")
    try AgentRuntimeRequire(controller.conversation.visibleEntries.contains { $0.role == .assistant && $0.text.contains("Partial reply kept.") }, "the partial reply was not preserved after the stop")
    let disk = try AgentRuntimeDisk(directory)
    try AgentRuntimeRequire(disk.contains("Partial reply kept.") && disk.contains(ConversationPartialReply.role) && disk.contains("custom_message"), "the partial reply was not persisted through Pi's native custom message")

    let resumed = AgentConversationController(store: ConversationStore(directory: directory), credentialProvider: credentials, transport: transport)
    await resumed.restoreLatest()
    try AgentRuntimeRequire(resumed.conversation.id == controller.conversation.id, "restore did not reopen the stopped conversation")
    resumed.submit("Continue after the stop.", configuration: configuration)
    try await AgentRuntimeWaitForIdle(resumed)
    let requests = await transport.requests
    try AgentRuntimeRequire(requests.count == 2, "the resumed run made unexpected model calls")
    let resumedBody = String(decoding: requests[1].httpBody ?? Data(), as: UTF8.self)
    try AgentRuntimeRequire(resumedBody.contains("Partial reply kept.") && resumedBody.contains("Continue after the stop."), "the restored partial reply did not reach the model context as assistant prose")
}

@MainActor
private func AgentRuntimeCheckPrePromptPersistence(_ directory: URL) async throws {
    let configuration = AgentRuntimeConfiguration()
    let credentials = AgentRuntimeCredentials(endpoint: configuration.endpointURL)
    let transport = AgentRuntimeRecordingTransport { request, _ in
        try AgentRuntimeResponse(request, body: AgentRuntimeChunks(AgentRuntimeText("must never be requested")))
    }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try Data("not-json".utf8).write(to: directory.appendingPathComponent("conversations.json"))
    let store = ConversationStore(directory: directory)
    let controller = AgentConversationController(store: store, credentialProvider: credentials, transport: transport)
    controller.submit("Keep this input after failure.", configuration: configuration)
    try await AgentRuntimeWaitForIdle(controller)
    try AgentRuntimeRequire(controller.conversation.status == .failed, "a persistence failure did not fail the run")
    try AgentRuntimeRequire(controller.statusMessage == AgentServiceError.persistence.errorDescription, "the first-save failure was not reported with the fixed persistence copy")
    try AgentRuntimeRequire(controller.conversation.visibleEntries.contains { $0.role == .user && $0.text == "Keep this input after failure." }, "the submitted user message was dropped when the first save failed")
    let requests = await transport.requests
    try AgentRuntimeRequire(requests.isEmpty, "a run whose first save failed still contacted the model")
}

/// A mid-run persistence failure is terminal infrastructure damage. Stopping
/// the device tools on the way out is only cleanup and must not replace the
/// failed verdict with an ordinary user stop, in the conversation or in the
/// device task record.
@MainActor
private func AgentRuntimeCheckPersistenceOverridesDeviceStop(_ directory: URL) async throws {
    let configuration = AgentRuntimeConfiguration()
    let authorization = AgentRuntimeSystemAuthorization()
    let driver = AgentRuntimeObservationDriver(authorization: authorization)
    let policy = TaskNavigationAuthorizer()
    let coordinator = ExecutionCoordinator(driver: driver, authorizer: policy)
    let tools = DeviceAgentTools(coordinator: coordinator, authorizer: policy, modelIdentifier: configuration.modelIdentifier)
    let followUp = AgentRuntimeControlledBody()
    defer { followUp.finish() }
    let storeDirectory = directory.appendingPathComponent("native")
    try FileManager.default.createDirectory(at: storeDirectory, withIntermediateDirectories: true)
    let store = ConversationStore(directory: storeDirectory)
    let checkpointFailureObserved = AgentRuntimeAtomicFlag()
    let transport = AgentRuntimeRecordingTransport { request, index in
        if index == 1 {
            return try AgentRuntimeResponse(request, body: AgentRuntimeChunks(AgentRuntimeAuthorizationCalls()))
        }
        // Transient fault: the read-only directory fails only the checkpoint
        // persists. The restore below re-enables the final save so the verdict
        // under test comes from the mid-run failure, not from the last write.
        // The successful final save clears persistenceError, so the observation
        // is captured here instead of asserted afterwards.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: storeDirectory.path)
        Task.detached {
            while await store.persistenceError == nil {
                try? await Task.sleep(for: .milliseconds(10))
            }
            checkpointFailureObserved.raise()
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: storeDirectory.path)
        }
        return try AgentRuntimeResponse(request, body: followUp.open())
    }
    let controller = AgentConversationController(
        store: store, credentialProvider: AgentRuntimeCredentials(endpoint: configuration.endpointURL),
        transport: transport, limits: AgentLimits(stallTimeout: 1)
    )
    defer { controller.stop() }
    controller.submit("Observe the screen, then report.", configuration: configuration, deviceTools: tools)
    try await AgentRuntimeWait("observation did not request system permission") { authorization.isWaiting }
    authorization.allow()
    try await AgentRuntimeWait("permission completion did not resume the model loop") { followUp.isOpen }
    followUp.send(try AgentRuntimeText("Observation completed."))
    followUp.finish()
    try await AgentRuntimeWaitForIdle(controller)
    try AgentRuntimeRequire(checkpointFailureObserved.value, "the checkpoint persist never recorded its failure")
    try AgentRuntimeRequire(controller.conversation.status == .failed,
        "a mid-run persistence failure was masked by the device cleanup stop: \(controller.conversation.status.rawValue)")
    try AgentRuntimeRequire(controller.statusMessage == AgentServiceError.persistence.errorDescription,
        "the mid-run persistence failure lost its fixed copy")
    // The final save succeeded, so the failed verdict was committed to disk.
    let reloaded = ConversationStore(directory: storeDirectory)
    guard let restored = await reloaded.load(id: controller.conversation.id) else {
        throw AgentRuntimeCheckFailure(description: "the post-failure save did not commit the conversation")
    }
    try AgentRuntimeRequire(restored.status == .failed, "the committed record did not keep the failed verdict")
    guard let record = await tools.finalRecord() else {
        throw AgentRuntimeCheckFailure(description: "the used device tools left no task record")
    }
    guard case .unconfirmed(let reason) = record.status else {
        throw AgentRuntimeCheckFailure(description: "the persistence failure let the cleanup write \(record.status)")
    }
    // Task records reduce caller reasons to fixed copies; the persistence
    // cause itself stays in the conversation status and status message above.
    try AgentRuntimeRequire(reason == "无法确认设备任务结果。",
        "the unconfirmed record lost its fixed copy: \(reason)")
}

@MainActor
private func AgentRuntimeCheckPartialWhitelist(_ directory: URL) async throws {
    let store = ConversationStore(directory: directory)
    let assistant = AssistantMessage(
        content: [.text(TextContent(text: "aborted"))], api: .openAICompletions, provider: "runtime", model: "runtime-model",
        usage: Usage(input: 1, output: 1, cacheRead: 0, cacheWrite: 0, totalTokens: 2),
        stopReason: .aborted
    )
    guard let partial = ConversationPartialReply.message(text: "Partial reply kept.", basedOn: assistant) else {
        throw AgentRuntimeCheckFailure(description: "a non-empty partial reply was rejected")
    }
    guard ConversationPartialReply.message(text: "   ", basedOn: assistant) == nil else {
        throw AgentRuntimeCheckFailure(description: "an empty partial reply was not rejected")
    }
    let conversation = try nativeConversationFixture(messages: [.user(UserMessage(content: .text("One question."))), .custom(partial)])
    try await store.save(conversation)
    let reloaded = await store.load(id: conversation.id)
    guard case .custom(let restoredCustom)? = reloaded?.messages.last else {
        throw AgentRuntimeCheckFailure(description: "the persisted partial reply did not restore as a custom message")
    }
    try AgentRuntimeRequire(restoredCustom.role == ConversationPartialReply.role, "the restored partial reply lost its first-party role")
    try AgentRuntimeRequire(AgentRuntimeDisk(directory).contains("custom_message"), "the native Pi partial was not persisted")
    let entries = conversation.visibleEntries
    try AgentRuntimeRequire(entries.last?.role == .assistant && entries.last?.text == "Partial reply kept." && entries.last?.isError == true, "the partial reply was not surfaced as interrupted assistant prose")

    do {
        let foreign = try nativeConversationFixture(messages: [.custom(AgentCustomMessage(role: "notice", payload: AnyCodable(["body": "raw"])))])
        try await store.save(foreign)
        throw AgentRuntimeCheckFailure(description: "a foreign custom message was persisted")
    } catch let error as ConversationStoreError {
        try AgentRuntimeRequire(error == .unsupportedCustomMessage, "a foreign custom message failed with the wrong error")
    }

    let corruptDirectory = directory.appendingPathComponent("corrupt-partial")
    try FileManager.default.createDirectory(at: corruptDirectory, withIntermediateDirectories: true)
    var record = try JSONSerialization.jsonObject(with: JSONEncoder().encode(conversation)) as! [String: Any]
    var lines = conversation.piSessionJSONL!.split(separator: "\n").map {
        try! JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any]
    }
    let index = lines.firstIndex { $0["type"] as? String == "custom_message" }!
    lines[index]["content"] = ""
    record["piSessionJSONL"] = try lines.map {
        String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self)
    }.joined(separator: "\n") + "\n"
    try JSONSerialization.data(withJSONObject: ["schemaVersion": 2, "conversations": [record]])
        .write(to: corruptDirectory.appendingPathComponent("conversations.json"))
    let corruptStore = ConversationStore(directory: corruptDirectory)
    try AgentRuntimeRequire(await corruptStore.persistenceError != nil, "a corrupt native partial did not fail the load")
}

private actor AgentRuntimeEchoProbe {
    private(set) var values: [String] = []
    func record(_ value: String) { values.append(value) }
}

/// Host cleanup inherits the stopped run's cancelled task. Unlike a tool
/// wait, this fixture must remain parked until its explicit host release.
private actor AgentRuntimeHostCleanupGate {
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !released else { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func release() {
        released = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}

private actor AgentRuntimeGate {
    private var released = false
    func release() { released = true }
    func wait(signal: CancellationToken?) async throws {
        while !released {
            try Task.checkCancellation()
            if signal?.isCancelled == true { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

private func AgentRuntimeEchoTool(_ probe: AgentRuntimeEchoProbe, gate: AgentRuntimeGate? = nil) -> AgentTool {
    AgentTool(
        label: "Runtime echo", name: "runtime_echo", description: "Return the supplied value without side effects.",
        parameters: [
            "type": AnyCodable("object"),
            "properties": AnyCodable(["value": ["type": "string"]]),
            "required": AnyCodable(["value"]), "additionalProperties": AnyCodable(false)
        ],
        execute: { _, arguments, signal, _ in
            guard let value = arguments["value"]?.value as? String else {
                throw AgentRuntimeCheckFailure(description: "Pi did not decode the typed echo arguments")
            }
            await probe.record(value)
            try await gate?.wait(signal: signal)
            return AgentToolResult(content: [.text(TextContent(text: "echo-result:\(value)"))])
        }
    )
}

@MainActor
private func AgentRuntimeCheckToolRoundTrip(_ directory: URL) async throws {
    let configuration = AgentRuntimeConfiguration()
    let credentials = AgentRuntimeCredentials(endpoint: configuration.endpointURL)
    let probe = AgentRuntimeEchoProbe()
    let transport = AgentRuntimeRecordingTransport { request, index in
        let data = try index == 1
            ? AgentRuntimeToolCalls([("runtime-echo-call", "blue")])
            : AgentRuntimeText("Echo result received: blue.")
        return try AgentRuntimeResponse(request, body: AgentRuntimeChunks(data))
    }
    let controller = AgentConversationController(store: ConversationStore(directory: directory), credentialProvider: credentials, transport: transport)
    controller.submit("Call the Swift echo tool with blue.", configuration: configuration, additionalTools: [AgentRuntimeEchoTool(probe)])
    try await AgentRuntimeWaitForIdle(controller)
    let requests = await transport.requests
    try AgentRuntimeRequire(controller.conversation.status == .ready && requests.count == 2, "Pi did not complete a real tool-result/model follow-up loop")
    try AgentRuntimeRequire(await probe.values == ["blue"], "the Swift tool did not execute exactly once with parsed arguments")
    let second = try AgentRuntimeMessages(requests[1])
    try AgentRuntimeRequire(second.contains { $0["role"] as? String == "tool" && $0["tool_call_id"] as? String == "runtime-echo-call" && AgentRuntimeContentText($0).contains("echo-result:blue") }, "the follow-up request did not contain the paired real Swift tool result")
    try AgentRuntimeRequire(controller.conversation.visibleEntries.last?.text == "Echo result received: blue.", "the assistant did not consume the tool result into its final reply")
    let results = controller.conversation.messages.compactMap { message -> ToolResultMessage? in
        if case .toolResult(let result) = message { return result }; return nil
    }
    try AgentRuntimeRequire(results.count == 1 && results[0].toolCallId == "runtime-echo-call" && !results[0].isError, "the saved transcript lost its successful tool/result pair")
    try AgentRuntimeRequire(!AgentRuntimeDisk(directory).contains(AgentRuntimeKey), "a tool round trip persisted the model key")
}

@MainActor
private func AgentRuntimeCheckStopAndLateEvents(_ directory: URL) async throws {
    let configuration = AgentRuntimeConfiguration()
    let credentials = AgentRuntimeCredentials(endpoint: configuration.endpointURL)
    let old = AgentRuntimeControlledBody()
    let fresh = AgentRuntimeControlledBody()
    defer { old.finish(); fresh.finish() }
    let transport = AgentRuntimeRecordingTransport { request, index in
        try AgentRuntimeResponse(request, body: index == 1 ? old.open() : fresh.open())
    }
    let controller = AgentConversationController(store: ConversationStore(directory: directory), credentialProvider: credentials, transport: transport)
    controller.submit("old-user-turn", configuration: configuration)
    try await AgentRuntimeWait("first cancellation stream did not open") { old.isOpen }
    old.send(try AgentRuntimeFrame(delta: ["role": "assistant", "content": "old-partial"]))
    try await AgentRuntimeWait("first cancellation stream produced no text") { controller.streamingText == "old-partial" }
    controller.stop()
    try await AgentRuntimeWaitForIdle(controller)
    try await AgentRuntimeWait("stop did not cancel a stalled underlying HTTP stream") { old.wasCancelled }
    try AgentRuntimeRequire(controller.conversation.status == .stopped && controller.streamingText.isEmpty, "stop was misreported as completion or left a live draft")
    let oldID = controller.conversation.id
    await controller.newConversation()
    controller.submit("fresh-user-turn", configuration: configuration)
    try await AgentRuntimeWait("next run did not open an independent HTTP stream") { fresh.isOpen }
    fresh.send(try AgentRuntimeFrame(delta: ["role": "assistant", "content": "fresh-partial"]))
    try await AgentRuntimeWait("next run did not publish its own text") { controller.streamingText == "fresh-partial" }
    old.send(try AgentRuntimeFrame(delta: ["content": "obsolete-late-event"]))
    old.send(try AgentRuntimeEnd())
    old.finish()
    await Task.yield()
    try AgentRuntimeRequire(controller.streamingText == "fresh-partial" && controller.conversation.id != oldID, "late bytes from a stopped run polluted the new run")
    fresh.send(try AgentRuntimeEnd())
    fresh.finish()
    try await AgentRuntimeWaitForIdle(controller)
    let transcript = AgentRuntimeTranscript(controller.conversation)
    try AgentRuntimeRequire(controller.conversation.status == .ready && !transcript.contains("old-user-turn") && !transcript.contains("old-partial") && !transcript.contains("obsolete-late-event"), "a new conversation retained stopped-run messages or late events")
    let requests = await transport.requests
    try AgentRuntimeRequire(requests.count == 2 && !(String(decoding: requests[1].httpBody ?? Data(), as: UTF8.self).contains("old-user-turn")), "stopping retried the old request or reused old context")
}

@MainActor
private func AgentRuntimeCheckErrorPrivacy(_ directory: URL) async throws {
    let configuration = AgentRuntimeConfiguration()
    for (index, boundEndpoint) in [configuration.endpointURL, URL(string: "https://other.invalid/v1/chat/completions")!].enumerated() {
        let credentials = AgentRuntimeCredentials(endpoint: boundEndpoint, key: index == 0 ? nil : AgentRuntimeKey)
        let transport = AgentRuntimeRecordingTransport { request, _ in
            try AgentRuntimeResponse(request, body: AgentRuntimeChunks(AgentRuntimeText("must not send")))
        }
        let location = directory.appendingPathComponent("credential-\(index)")
        let controller = AgentConversationController(store: ConversationStore(directory: location), credentialProvider: credentials, transport: transport)
        controller.submit("No credential may leave its endpoint binding.", configuration: configuration)
        try await AgentRuntimeWaitForIdle(controller)
        try AgentRuntimeRequire(controller.conversation.status == .failed && controller.statusMessage == AgentServiceError.credentialMissing.errorDescription, "missing or differently bound credentials did not fail explicitly")
        try AgentRuntimeRequire(await transport.requests.isEmpty, "an unbound or missing key reached the HTTP transport")
        try AgentRuntimeRequire(!AgentRuntimeDisk(location).contains(AgentRuntimeKey), "a rejected credential entered the history file")
    }
    for status in [401, 429, 500] {
        let credentials = AgentRuntimeCredentials(endpoint: configuration.endpointURL)
        let raw = Data("{\"error\":{\"message\":\"\(AgentRuntimeRawError) \(AgentRuntimeKey)\"}}".utf8)
        let transport = AgentRuntimeRecordingTransport { request, _ in
            try AgentRuntimeResponse(request, body: AgentRuntimeChunks(raw), status: status)
        }
        let location = directory.appendingPathComponent("http-\(status)")
        let controller = AgentConversationController(store: ConversationStore(directory: location), credentialProvider: credentials, transport: transport)
        controller.submit("Handle the provider error safely.", configuration: configuration)
        try await AgentRuntimeWaitForIdle(controller, within: AgentRuntimePiRetryWait)
        try AgentRuntimeRequire(controller.conversation.status == .failed && controller.statusMessage == AgentServiceError.http(status).errorDescription, "upstream HTTP status was not reported as a structured safe error")
        // Transient statuses are retried before the body byte; 401 is not.
        let attempts = AgentServiceError.retryableHTTPStatuses.contains(status) ? AgentRuntimePiMaxRetries + 1 : 1
        try AgentRuntimeRequire(await transport.requests.count == attempts, "an HTTP failure made unexpected model calls (\(await transport.requests.count), expected \(attempts))")
        // A failed run must stay submittable: the follow-up starts a new run
        // and fails cleanly again instead of wedging the controller.
        controller.submit("Retry after the failure.", configuration: configuration)
        try await AgentRuntimeWaitForIdle(controller, within: AgentRuntimePiRetryWait)
        let retryCount = await transport.requests.count
        try AgentRuntimeRequire(controller.conversation.status == .failed && retryCount == attempts * 2, "a follow-up after a failed run did not start a clean second run")
        let disk = try AgentRuntimeDisk(location)
        let transcript = AgentRuntimeTranscript(controller.conversation)
        try AgentRuntimeRequire(!disk.contains(AgentRuntimeRawError) && !disk.contains(AgentRuntimeKey) && !transcript.contains(AgentRuntimeRawError) && !transcript.contains(AgentRuntimeKey), "upstream raw HTTP errors or request keys entered messages or persistence")
        try AgentRuntimeRequire(!controller.conversation.visibleEntries.contains { $0.text.contains(AgentRuntimeRawError) }, "a raw provider error reached visible conversation entries")
    }
}

@MainActor
private func AgentRuntimeCheckBudgets(_ directory: URL) async throws {
    let configuration = AgentRuntimeConfiguration()
    for toolBudget in [false, true] {
        let credentials = AgentRuntimeCredentials(endpoint: configuration.endpointURL)
        let probe = AgentRuntimeEchoProbe()
        let transport = AgentRuntimeRecordingTransport { request, _ in
            let calls = toolBudget ? [("budget-a", "first"), ("budget-b", "second")] : [("budget-a", "first")]
            return try AgentRuntimeResponse(request, body: AgentRuntimeChunks(AgentRuntimeToolCalls(calls)))
        }
        let limits = AgentLimits(maxModelCalls: toolBudget ? 5 : 1, maxToolCalls: 1)
        let controller = AgentConversationController(store: ConversationStore(directory: directory.appendingPathComponent(toolBudget ? "tools" : "model")), credentialProvider: credentials, transport: transport, limits: limits)
        controller.submit("Observe the configured call budget.", configuration: configuration, additionalTools: [AgentRuntimeEchoTool(probe)])
        try await AgentRuntimeWaitForIdle(controller)
        try AgentRuntimeRequire(controller.conversation.status == .failed && controller.statusMessage?.contains("预算已耗尽") == true, "call budget exhaustion was hidden or represented as success")
        let requests = await transport.requests.count
        let toolValues = await probe.values
        try AgentRuntimeRequire(requests == 1 && toolValues == ["first"], "budget exhaustion allowed another model request or tool execution")
    }

    let credentials = AgentRuntimeCredentials(endpoint: configuration.endpointURL)
    let stalled = AgentRuntimeControlledBody()
    defer { stalled.finish() }
    let transport = AgentRuntimeRecordingTransport { request, _ in
        try AgentRuntimeResponse(request, body: stalled.open())
    }
    let controller = AgentConversationController(store: ConversationStore(directory: directory.appendingPathComponent("duration")), credentialProvider: credentials, transport: transport, limits: AgentLimits(maxDuration: 1))
    controller.submit("Wait for the run deadline.", configuration: configuration)
    try await AgentRuntimeWaitForIdle(controller)
    try AgentRuntimeRequire(controller.conversation.status == .failed && controller.statusMessage?.contains("预算已耗尽") == true, "the run duration did not stop an indefinitely stalled SSE response")
    try await AgentRuntimeWait("duration exhaustion did not cancel the underlying HTTP stream") { stalled.wasCancelled }

    let contextTransport = AgentRuntimeRecordingTransport { request, _ in
        try AgentRuntimeResponse(request, body: AgentRuntimeChunks(AgentRuntimeText("must not send")))
    }
    let context = AgentConversationController(store: ConversationStore(directory: directory.appendingPathComponent("context")), credentialProvider: credentials, transport: contextTransport, limits: AgentLimits(contextWindow: 4_096, outputReserve: 2_048))
    // Legal user text alone fits Pi's /4 estimate. A large, active tool
    // declaration cannot be compacted away and must trip the request gate.
    let oversized = "Keep this legal input when the active tool declaration exceeds the context budget."
    let uncompressible = AgentTool(
        label: "Oversized schema", name: "runtime_oversized_schema",
        description: String(repeating: "active-tool-schema ", count: 2_000),
        parameters: ["type": AnyCodable("object"), "properties": AnyCodable([String: String]())],
        execute: { _, _, _, _ in
            throw AgentRuntimeCheckFailure(description: "a tool from a rejected context was executed")
        }
    )
    context.submit(oversized, configuration: configuration, additionalTools: [uncompressible])
    try await AgentRuntimeWaitForIdle(context)
    try AgentRuntimeRequire(context.conversation.status == .failed && context.statusMessage == AgentServiceError.contextBudget.errorDescription, "an uncompressible latest message bypassed the runtime's context gate")
    try AgentRuntimeRequire(await contextTransport.requests.isEmpty && context.conversation.visibleEntries.first?.text == oversized, "context overflow sent a request or discarded the authoritative user message")
}

@MainActor
private func AgentRuntimeCheckQueuedInformation(_ directory: URL) async throws {
    let configuration = AgentRuntimeConfiguration()
    let credentials = AgentRuntimeCredentials(endpoint: configuration.endpointURL)
    let gate = AgentRuntimeGate()
    let probe = AgentRuntimeEchoProbe()
    let transport = AgentRuntimeRecordingTransport { request, index in
        let data = try index == 1
            ? AgentRuntimeToolCalls([("queued-a", "first"), ("queued-b", "second")])
            : AgentRuntimeText("Both echoes and the extra information were received.")
        return try AgentRuntimeResponse(request, body: AgentRuntimeChunks(data))
    }
    let controller = AgentConversationController(store: ConversationStore(directory: directory), credentialProvider: credentials, transport: transport)
    controller.submit("Run a two-tool batch.", configuration: configuration, additionalTools: [AgentRuntimeEchoTool(probe, gate: gate)])
    try await AgentRuntimeWait("the first Swift tool did not enter its batch") { await probe.values == ["first"] }
    controller.submit("Extra information: keep the blue project.", configuration: configuration)
    try AgentRuntimeRequire(controller.pendingInformationCount == 1 && controller.isRunning, "supplemental information was not queued during the current tool batch")
    try AgentRuntimeRequire(await transport.requests.count == 1, "queued information started a model request before the tool batch ended")
    await gate.release()
    try await AgentRuntimeWaitForIdle(controller)
    let requests = await transport.requests
    try AgentRuntimeRequire(controller.conversation.status == .ready && requests.count == 2 && controller.pendingInformationCount == 0, "queued information did not drain into one safe follow-up request")
    try AgentRuntimeRequire(await probe.values == ["first", "second"], "supplemental information interrupted or replayed the sequential Swift tool batch")
    let messages = try AgentRuntimeMessages(requests[1])
    let results = messages.indices.filter { messages[$0]["role"] as? String == "tool" }
    let supplement = messages.firstIndex { $0["role"] as? String == "user" && AgentRuntimeContentText($0) == "Extra information: keep the blue project." }
    try AgentRuntimeRequire(results.count == 2 && supplement.map { $0 > results[1] } == true, "queued information split a tool-call/result batch in the real model context")
    try AgentRuntimeRequire(controller.conversation.visibleEntries.filter { $0.role == .user && $0.text == "Extra information: keep the blue project." }.count == 1, "queued information was dropped or duplicated in the authoritative transcript")
}

@MainActor
private func AgentRuntimeCheckQueuedInputReceipts(_ directory: URL) async throws {
    let configuration = AgentRuntimeConfiguration()
    let credentials = AgentRuntimeCredentials(endpoint: configuration.endpointURL)
    let gate = AgentRuntimeGate()
    let probe = AgentRuntimeEchoProbe()
    let transport = AgentRuntimeRecordingTransport { request, _ in
        try AgentRuntimeResponse(request, body: AgentRuntimeChunks(AgentRuntimeToolCalls([
            ("receipt-current-tool", "held-first"), ("receipt-unstarted-tool", "must-not-start")
        ])))
    }
    let store = ConversationStore(directory: directory)
    let controller = AgentConversationController(store: store, credentialProvider: credentials, transport: transport)
    defer { controller.stop() }
    let initial = "RECEIPT-INITIAL: hold the first tool until stopped."
    let repeated = "RECEIPT-DUPLICATE: both identical accepted inputs must survive."
    try AgentRuntimeRequire(controller.submit(initial, configuration: configuration, additionalTools: [AgentRuntimeEchoTool(probe, gate: gate)]), "the receipt fixture's initial input was rejected")
    try await AgentRuntimeWait("the receipt fixture did not park in its first real Swift tool") { await probe.values == ["held-first"] }
    let conversationID = controller.conversation.id
    try AgentRuntimeRequire(controller.submit(repeated, configuration: configuration), "the first repeated supplemental input was rejected")
    try AgentRuntimeRequire(controller.submit(repeated, configuration: configuration), "the second identical supplemental input was rejected")
    try AgentRuntimeRequire(controller.pendingInformationCount == 2, "identical inputs were deduplicated in Pi's pending queue")

    // Instantiate a new store on each poll: reading the active store's cache
    // would miss the crash-recovery regression this check is meant to catch.
    try await AgentRuntimeWait("two accepted identical inputs never reached the on-disk Pi checkpoint while the tool was suspended") {
        guard let saved = await ConversationStore(directory: directory).load(id: conversationID),
              let texts = try? AgentRuntimeJournalUserTexts(saved) else { return false }
        return texts.filter { $0 == repeated }.count == 2 && texts.filter { $0 == initial }.count == 1
    }
    let cold = AgentConversationController(store: ConversationStore(directory: directory), credentialProvider: credentials, transport: transport)
    await cold.restoreLatest()
    try AgentRuntimeRequire(cold.conversation.id == conversationID, "a cold reader could not restore the active receipt checkpoint")
    let coldUsers = try AgentRuntimeJournalUserTexts(cold.conversation)
    try AgentRuntimeRequire(coldUsers.filter { $0 == repeated }.count == 2, "cold restoration lost or deduplicated accepted supplemental inputs")
    let heldValues = await probe.values
    let heldRequests = await transport.requests.count
    try AgentRuntimeRequire(controller.isRunning && heldValues == ["held-first"] && heldRequests == 1, "checkpointing queued receipts released a suspended tool, started the next tool, or opened another HTTP request")

    controller.stop()
    try await AgentRuntimeWaitForIdle(controller)
    try AgentRuntimeRequire(controller.conversation.status == .stopped, "stopping the suspended receipt fixture did not finish stopped")
    guard let saved = await store.load(id: conversationID),
          let disk = await ConversationStore(directory: directory).load(id: conversationID) else {
        throw AgentRuntimeCheckFailure(description: "stopping the suspended tool lost its saved conversation")
    }
    for conversation in [controller.conversation, saved, disk] {
        let users = try AgentRuntimeJournalUserTexts(conversation)
        try AgentRuntimeRequire(users.filter { $0 == repeated }.count == 2 && users.filter { $0 == initial }.count == 1 && users.count == 3, "stop dropped an accepted receipt or appended Pi's unconsumed queue a second time")
        try AgentRuntimeRequire(conversation.visibleEntries.filter { $0.role == .user && $0.text == repeated }.count == 2, "the stopped transcript no longer presents both accepted identical inputs")
    }
    try AgentRuntimeRequire(await probe.values == ["held-first"], "stopping the queued receipts executed the next tool")
    try AgentRuntimeRequire(await transport.requests.count == 1, "stopping the queued receipts resumed the old HTTP loop")
}

@MainActor
private func AgentRuntimeCheckPrePromptCompactionReceipt(_ directory: URL) async throws {
    let configuration = AgentRuntimeConfiguration()
    let credentials = AgentRuntimeCredentials(endpoint: configuration.endpointURL)
    let limits = AgentLimits(contextWindow: 8_192, outputReserve: 1_024)
    // Native Pi history, with zero usage so its real token estimator sees
    // roughly 9,000 tokens. The next prompt must compact before appending its
    // user entry. Each old turn is small enough for a real summary request.
    let manager = SessionManager.inMemory()
    for round in 1...3 {
        _ = manager.appendMessage(.user(UserMessage(content: .text("RECEIPT-OLD-TURN-\(round)"))))
        _ = manager.appendMessage(.assistant(AssistantMessage(
            content: [.text(TextContent(text: "History \(round): " + String(repeating: "history-payload ", count: 750)))],
            api: .openAICompletions, provider: "xue", model: configuration.modelIdentifier,
            usage: Usage(input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0), stopReason: .stop,
            timestamp: Int64(round)
        )))
    }
    var history = AgentConversation()
    try PiConversationArchive.capture(manager, into: &history)
    let originalIDs = Set(try AgentRuntimeJournalEntries(history).map(\.id))
    let store = ConversationStore(directory: directory)
    try await store.save(history)
    let summary = AgentRuntimeControlledBody()
    defer { summary.finish() }
    let transport = AgentRuntimeRecordingTransport { request, _ in
        try AgentRuntimeRequire(try AgentRuntimeIsSummaryRequest(request), "oversized seeded history reached a main request before pre-prompt compaction")
        return try AgentRuntimeResponse(request, body: summary.open())
    }
    let controller = AgentConversationController(store: store, credentialProvider: credentials, transport: transport, limits: limits)
    defer { controller.stop() }
    await controller.restoreLatest()
    let accepted = "RECEIPT-PRECOMPACTION: keep the new input while the summarizer is suspended."
    try AgentRuntimeRequire(controller.submit(accepted, configuration: configuration), "the pre-compaction input was rejected")
    try await AgentRuntimeWait("the seeded Pi history did not start pre-prompt summarization") { summary.isOpen }
    try await AgentRuntimeWait("pre-prompt compaction overwrote the accepted user receipt on disk") {
        guard let saved = await ConversationStore(directory: directory).load(id: history.id),
              let users = try? AgentRuntimeJournalUserTexts(saved) else { return false }
        return users.filter { $0 == accepted }.count == 1
    }
    let heldRequests = await transport.requests
    try AgentRuntimeRequire(controller.isRunning && heldRequests.count == 1, "a suspended pre-prompt summary advanced another model request")
    try AgentRuntimeRequire(!(try AgentRuntimeMessages(heldRequests[0])).contains { AgentRuntimeContentText($0).contains(accepted) }, "the fixture did not suspend before Pi appended the new prompt")
    controller.stop()
    try await AgentRuntimeWaitForIdle(controller)
    try AgentRuntimeRequire(controller.conversation.status == .stopped, "stopping pre-prompt compaction did not leave a stopped conversation")
    guard let saved = await store.load(id: history.id),
          let disk = await ConversationStore(directory: directory).load(id: history.id) else {
        throw AgentRuntimeCheckFailure(description: "stopping pre-prompt compaction lost the receipt checkpoint")
    }
    for conversation in [controller.conversation, saved, disk] {
        let users = try AgentRuntimeJournalUserTexts(conversation)
        try AgentRuntimeRequire(users.filter { $0 == accepted }.count == 1 && users.count == 4, "pre-prompt compaction stop lost or duplicated the accepted initial input")
        try AgentRuntimeRequire(originalIDs.isSubset(of: Set(try AgentRuntimeJournalEntries(conversation).map(\.id))), "stopping pre-prompt compaction discarded original history entries")
    }
    try AgentRuntimeRequire(await transport.requests.count == 1, "stopping pre-prompt compaction allowed a later HTTP request")
}

private actor AgentRuntimeCredentials: ModelCredentialProvider {
    let endpoint: URL
    let key: String?
    private(set) var endpoints: [URL] = []

    init(endpoint: URL, key: String? = AgentRuntimeKey) {
        self.endpoint = endpoint
        self.key = key
    }

    func currentCredential(for endpointURL: URL) async -> String? {
        endpoints.append(endpointURL)
        return endpointURL.absoluteString == endpoint.absoluteString ? key : nil
    }
}

private actor AgentRuntimeRecordingTransport: ModelHTTPTransport {
    typealias Handler = @Sendable (URLRequest, Int) async throws -> (AsyncThrowingStream<Data, Error>, HTTPURLResponse)
    private let handler: Handler
    private(set) var requests: [URLRequest] = []
    private(set) var bufferedCalls = 0

    init(handler: @escaping Handler) { self.handler = handler }

    func bytes(for request: URLRequest) async throws -> (AsyncThrowingStream<Data, Error>, HTTPURLResponse) {
        requests.append(request)
        return try await handler(request, requests.count)
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        bufferedCalls += 1
        let (stream, response) = try await bytes(for: request)
        var data = Data()
        for try await chunk in stream { data.append(chunk) }
        return (data, response)
    }
}

private final class AgentRuntimeControlledBody: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncThrowingStream<Data, Error>.Continuation?
    private var cancelled = false

    var isOpen: Bool { lock.withLock { continuation != nil } }
    var wasCancelled: Bool { lock.withLock { cancelled } }

    func open() -> AsyncThrowingStream<Data, Error> {
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        lock.withLock { self.continuation = continuation }
        continuation.onTermination = { [weak self] termination in
            if case .cancelled = termination { self?.markCancelled() }
        }
        return stream
    }

    func send(_ data: Data) {
        let continuation = lock.withLock { continuation }
        continuation?.yield(data)
    }

    func finish() {
        let continuation = lock.withLock { continuation }
        continuation?.finish()
    }

    private func markCancelled() { lock.withLock { cancelled = true } }
}

private struct AgentRuntimeAllowPolicy: ActionAuthorizer {
    func decision(for action: Action, using observation: DeviceObservation) -> AuthorizationDecision { .allow }
}

private actor AgentRuntimeRepeatedNotSentDriver: DeviceDriver {
    nonisolated let capabilities: Set<DeviceCapability> = [.accessibilityRead, .openApp]
    private(set) var observationCount = 0
    private(set) var executionCount = 0
    func observe() async -> ObservationResult {
        observationCount += 1
        return .available(DeviceObservation(deviceID: "phone", foregroundAppID: "reader", revision: UInt64(observationCount), source: .accessibilityTree, elements: [ObservedElement(identifier: "reader-app", label: "Reader")]))
    }
    func currentContext() async throws -> DeviceContext {
        DeviceContext(deviceID: "phone", foregroundAppID: "reader", observationRevision: UInt64(observationCount))
    }
    func perform(_ action: Action, using observation: DeviceObservation) async throws -> ActionReceipt {
        executionCount += 1
        return ActionReceipt(delivery: .notSent)
    }
}

@MainActor
private func AgentRuntimeCheckDeviceTerminalThenFollowUpTurn(_ directory: URL) async throws {
    let configuration = AgentRuntimeConfiguration()
    let credentials = AgentRuntimeCredentials(endpoint: configuration.endpointURL)
    let driver = AgentRuntimeRepeatedNotSentDriver()
    let policy = AgentRuntimeAllowPolicy()
    let tools = DeviceAgentTools(coordinator: ExecutionCoordinator(driver: driver, authorizer: policy), authorizer: policy, modelIdentifier: configuration.modelIdentifier)
    @Sendable func observeFrame(_ id: String) throws -> Data {
        let arguments = String(decoding: try JSONSerialization.data(withJSONObject: [String: Any]()), as: UTF8.self)
        return try AgentRuntimeFrame(delta: ["role": "assistant", "tool_calls": [["index": 0, "id": id, "type": "function", "function": ["name": "device_observe", "arguments": arguments]]]]) + AgentRuntimeEnd("tool_calls")
    }
    @Sendable func actFrame(_ id: String, revision: String) throws -> Data {
        let arguments: [String: Any] = ["observationRevision": revision, "action": ["kind": "openApp", "bundleID": "app.reader"]]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: arguments), as: UTF8.self)
        return try AgentRuntimeFrame(delta: ["role": "assistant", "tool_calls": [["index": 0, "id": id, "type": "function", "function": ["name": "device_act", "arguments": json]]]]) + AgentRuntimeEnd("tool_calls")
    }
    let transport = AgentRuntimeRecordingTransport { request, index in
        switch index {
        case 1: return try AgentRuntimeResponse(request, body: AgentRuntimeChunks(try observeFrame("mt-observe-1")))
        case 2: return try AgentRuntimeResponse(request, body: AgentRuntimeChunks(try actFrame("mt-act-1", revision: "1")))
        case 3: return try AgentRuntimeResponse(request, body: AgentRuntimeChunks(try actFrame("mt-act-2", revision: "2")))
        case 4: return try AgentRuntimeResponse(request, body: AgentRuntimeChunks(try actFrame("mt-act-3", revision: "3")))
        case 5: return try AgentRuntimeResponse(request, body: AgentRuntimeChunks(AgentRuntimeText("上一个任务被安全闸停止，没有输入被重复投递。")))
        case 6: return try AgentRuntimeResponse(request, body: AgentRuntimeChunks(try observeFrame("mt-observe-2")))
        default: return try AgentRuntimeResponse(request, body: AgentRuntimeChunks(AgentRuntimeText("重新观察完成，可以继续。")))
        }
    }
    let controller = AgentConversationController(store: ConversationStore(directory: directory), credentialProvider: credentials, transport: transport)
    controller.submit("打开阅读 App", configuration: configuration, deviceTools: tools)
    try await AgentRuntimeWaitForIdle(controller)
    // The second consecutive notSent pays one automatic self-check (a fresh
    // observation back to the model); the third stops the loop at the tool
    // boundary: observe → act → act → act.
    try AgentRuntimeRequire(await transport.requests.count == 4, "the notSent self-check + gate did not stop the Pi loop at the tool boundary")
    // The gate stop is an unconfirmed terminal, not a user stop: the run ends
    // with the fixed unconfirmed copy and the conversation stays submittable.
    try AgentRuntimeRequire(controller.conversation.status == .ready, "a repeatedNotSent gate stop did not leave the conversation submittable")
    try AgentRuntimeRequire(controller.statusMessage?.contains("设备任务已停止") == true, "a repeatedNotSent stop lost its fixed unconfirmed status copy")
    try AgentRuntimeRequire(await driver.executionCount == 3, "the notSent gate did not stop the driver dispatches")

    controller.submit("刚才发生了什么？", configuration: configuration, deviceTools: tools)
    try await AgentRuntimeWaitForIdle(controller)
    try AgentRuntimeRequire(controller.conversation.status == .ready, "a chat turn after a device terminal did not finish ready")
    let followUpBody = String(decoding: (await transport.requests)[4].httpBody ?? Data(), as: UTF8.self)
    try AgentRuntimeRequire(followUpBody.contains("打开阅读 App") && followUpBody.contains("刚才发生了什么？"), "a follow-up chat turn lost the prior conversation")

    controller.submit("再试一次打开阅读 App", configuration: configuration, deviceTools: tools)
    try await AgentRuntimeWaitForIdle(controller)
    try AgentRuntimeRequire(controller.conversation.status == .ready, "a follow-up device run did not finish ready")
    try AgentRuntimeRequire(await driver.observationCount == 4, "the follow-up device run did not start from a fresh observation")
    let allRequests = await transport.requests
    try AgentRuntimeRequire(allRequests.count == 7, "the follow-up device run made unexpected model calls")
    try AgentRuntimeRequire(String(decoding: allRequests[6].httpBody ?? Data(), as: UTF8.self).contains("再试一次打开阅读 App"), "the final device run lost the latest instruction")
}

@MainActor
private func AgentRuntimeCheckTransientNetworkErrorRecovers(_ directory: URL) async throws {
    let configuration = AgentRuntimeConfiguration()
    let credentials = AgentRuntimeCredentials(endpoint: configuration.endpointURL)
    // Pi owns one window of two retries (three total attempts), including
    // transient network errors. No additional transport retry budget exists.
    let recovering = AgentRuntimeRecordingTransport { request, index in
        if index <= AgentRuntimePiMaxRetries { throw URLError(.notConnectedToInternet) }
        return try AgentRuntimeResponse(request, body: AgentRuntimeChunks(AgentRuntimeText("网络恢复，继续执行。")))
    }
    let recoveryController = AgentConversationController(store: ConversationStore(directory: directory.appendingPathComponent("recover")), credentialProvider: credentials, transport: recovering)
    recoveryController.submit("在网络恢复后继续。", configuration: configuration)
    try await AgentRuntimeWait("a recovering transient network failure did not finish its run", within: 25) { !recoveryController.isRunning }
    await recoveryController.waitForIdle()
    try AgentRuntimeRequire(recoveryController.conversation.status == .ready, "a recovered transient network failure did not finish ready")
    try AgentRuntimeRequire(await recovering.requests.count == AgentRuntimePiMaxRetries + 1, "Pi did not recover within its configured two-retry window")
    try AgentRuntimeRequire(recoveryController.conversation.visibleEntries.contains { $0.text.contains("网络恢复") }, "the recovered reply was lost")

    // Exhausted connection attempts must surface the graded category copy —
    // not "没有返回有效回复" — and stay submittable.
    let dead = AgentRuntimeRecordingTransport { _, _ in
        throw URLError(.notConnectedToInternet)
    }
    let deadController = AgentConversationController(store: ConversationStore(directory: directory.appendingPathComponent("dead")), credentialProvider: credentials, transport: dead)
    deadController.submit("在断网时给出明确提示。", configuration: configuration)
    try await AgentRuntimeWait("an exhausted connection failure did not finish its run", within: 30) { !deadController.isRunning }
    await deadController.waitForIdle()
    try AgentRuntimeRequire(deadController.conversation.status == .failed, "an exhausted connection failure did not fail the run")
    try AgentRuntimeRequire(deadController.statusMessage == AgentServiceError.network(.noInternet).errorDescription, "an exhausted connection failure lost its graded copy: \(deadController.statusMessage ?? "nil")")
    try AgentRuntimeRequire(await dead.requests.count == AgentRuntimePiMaxRetries + 1, "an exhausted connection failure bypassed Pi's shared retry limit")
}

private actor AgentRuntimeApprovalDriver: DeviceDriver {
    nonisolated let capabilities: Set<DeviceCapability> = [.accessibilityRead, .tap]
    private(set) var observationCount = 0
    func observe() async -> ObservationResult {
        observationCount += 1
        return .available(DeviceObservation(deviceID: "phone", foregroundAppID: "reader", revision: UInt64(observationCount), source: .accessibilityTree, elements: [ObservedElement(identifier: "target", label: "Continue")]))
    }
    func currentContext() async throws -> DeviceContext {
        DeviceContext(deviceID: "phone", foregroundAppID: "reader", observationRevision: UInt64(observationCount))
    }
    func perform(_ action: Action, using observation: DeviceObservation) async throws -> ActionReceipt {
        ActionReceipt(delivery: .sent)
    }
}

/// Approves after a delay longer than the check's stall timeout.
private actor AgentRuntimeDelayedApproval: TextTaskInteractionHandler {
    func decide(_ prompt: ApprovalPrompt) async -> Bool {
        // Longer than the check's stall timeout: without the watchdog
        // exemption the run would be aborted as stalled mid-wait.
        try? await Task.sleep(for: .seconds(5))
        return true
    }
    func confirmSensitiveUpload(_ prompt: SensitiveUploadPrompt) async -> Bool { false }
    func resumeAfterApproval(in targetAppID: String) async -> Bool { true }
}

@MainActor
private func AgentRuntimeCheckApprovalWaitOutlivesStallWatchdog(_ directory: URL) async throws {
    let configuration = AgentRuntimeConfiguration()
    let credentials = AgentRuntimeCredentials(endpoint: configuration.endpointURL)
    let driver = AgentRuntimeApprovalDriver()
    let policy = TaskNavigationAuthorizer()
    let interaction = AgentRuntimeDelayedApproval()
    let tools = DeviceAgentTools(
        coordinator: ExecutionCoordinator(driver: driver, authorizer: policy),
        authorizer: policy, interaction: interaction,
        modelIdentifier: configuration.modelIdentifier
    )
    @Sendable func actFrame(_ id: String, revision: String) throws -> Data {
        let arguments: [String: Any] = ["observationRevision": revision, "action": ["kind": "tapCoordinate", "x": 900, "y": 900]]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: arguments), as: UTF8.self)
        return try AgentRuntimeFrame(delta: ["role": "assistant", "tool_calls": [["index": 0, "id": id, "type": "function", "function": ["name": "device_act", "arguments": json]]]]) + AgentRuntimeEnd("tool_calls")
    }
    let transport = AgentRuntimeRecordingTransport { request, index in
        switch index {
        case 1: return try AgentRuntimeResponse(request, body: AgentRuntimeChunks(try AgentRuntimeFrame(delta: ["role": "assistant", "tool_calls": [["index": 0, "id": "ap-observe", "type": "function", "function": ["name": "device_observe", "arguments": "{}"]]]]) + AgentRuntimeEnd("tool_calls")))
        case 2: return try AgentRuntimeResponse(request, body: AgentRuntimeChunks(try actFrame("ap-act-1", revision: "1")))
        default: return try AgentRuntimeResponse(request, body: AgentRuntimeChunks(AgentRuntimeText("审批等待结束后任务完成。")))
        }
    }
    let controller = AgentConversationController(store: ConversationStore(directory: directory), credentialProvider: credentials, transport: transport, limits: AgentLimits(stallTimeout: 3))
    controller.submit("点击屏幕上的目标", configuration: configuration, deviceTools: tools)
    try await AgentRuntimeWait("an approval wait longer than the stall timeout did not finish its run", within: 20) { !controller.isRunning }
    await controller.waitForIdle()
    try AgentRuntimeRequire(controller.conversation.status == .ready, "an approval wait was killed as stalled instead of waiting for the human")
    try AgentRuntimeRequire(controller.conversation.visibleEntries.contains { $0.text.contains("审批等待结束后任务完成") }, "the post-approval reply was lost")
    try AgentRuntimeRequire(await driver.observationCount == 3, "the approval did not re-observe before acting")
}

@MainActor
private func AgentRuntimeCheckFollowUpAfterMidRunFailure(_ directory: URL) async throws {
    let configuration = AgentRuntimeConfiguration()
    let credentials = AgentRuntimeCredentials(endpoint: configuration.endpointURL)
    let probe = AgentRuntimeEchoProbe()
    // A 500 on the post-tool request is transient: every retry attempt must
    // see the same status, so the run fails only after the retry limit.
    let transport = AgentRuntimeRecordingTransport { request, _ in
        let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
        if body.contains("第一步调用回显工具。"), !body.contains("echo-result:first") {
            return try AgentRuntimeResponse(request, body: AgentRuntimeChunks(AgentRuntimeToolCalls([("mrun-echo", "first")])))
        }
        // The recovery turn also carries the echo result in its history; route
        // on the follow-up user text first.
        if body.contains("失败之后继续问一句。") {
            return try AgentRuntimeResponse(request, body: AgentRuntimeChunks(AgentRuntimeText("恢复后继续对话。")))
        }
        if body.contains("echo-result:first") {
            let raw = Data(#"{"error":{"message":"upstream broke mid-run"}}"#.utf8)
            return try AgentRuntimeResponse(request, body: AgentRuntimeChunks(raw), status: 500)
        }
        return try AgentRuntimeResponse(request, body: AgentRuntimeChunks(AgentRuntimeText("恢复后继续对话。")))
    }
    let controller = AgentConversationController(store: ConversationStore(directory: directory), credentialProvider: credentials, transport: transport)
    controller.submit("第一步调用回显工具。", configuration: configuration, additionalTools: [AgentRuntimeEchoTool(probe)])
    try await AgentRuntimeWaitForIdle(controller, within: AgentRuntimePiRetryWait)
    try AgentRuntimeRequire(controller.conversation.status == .failed, "a mid-run upstream failure was not surfaced")
    try AgentRuntimeRequire(controller.statusMessage?.contains("已自动重试仍未成功") == true, "an exhausted transient failure did not report the retry-exhausted copy")
    try AgentRuntimeRequire(await probe.values == ["first"], "the tool executed before the failure was lost")

    controller.submit("失败之后继续问一句。", configuration: configuration)
    try await AgentRuntimeWaitForIdle(controller)
    try AgentRuntimeRequire(controller.conversation.status == .ready, "a follow-up turn after a mid-run failure did not finish ready")
    let requests = await transport.requests
    // One tool-call request, the failed post-tool request plus its two retry
    // attempts, then the recovery turn.
    try AgentRuntimeRequire(requests.count == 5, "the recovery turn made unexpected model calls (\(requests.count))")
    let recoveryBody = String(decoding: requests[4].httpBody ?? Data(), as: UTF8.self)
    try AgentRuntimeRequire(recoveryBody.contains("第一步调用回显工具。") && recoveryBody.contains("失败之后继续问一句。"), "the recovery turn lost the pre-failure conversation")
    let transcript = AgentRuntimeTranscript(controller.conversation)
    try AgentRuntimeRequire(transcript.contains("mrun-echo"), "the paired tool call disappeared from the authoritative transcript")
    try AgentRuntimeRequire(!recoveryBody.contains("upstream broke mid-run"), "a raw provider error body re-entered the model context")
}

@MainActor
private func AgentRuntimeCheckTransportRetryClassification(_ directory: URL) async throws {
    let configuration = AgentRuntimeConfiguration()
    // Each case starts a real controller/session. Fixed error classes, not a
    // fabricated generic Error string, determine Pi's retry classification.
    let cases: [(String, Int)] = [
        ("no-internet", 2), ("timeout", 2), ("http-503", 2), ("dns", 2),
        ("secure", 1), ("data-not-allowed", 1), ("http-401", 1), ("invalid-response", 1),
        ("mixed-recovered", AgentRuntimePiMaxRetries + 1),
        ("mixed-exhausted", AgentRuntimePiMaxRetries + 1)
    ]
    for (scenario, expectedAttempts) in cases {
        let transport = AgentRuntimeRecordingTransport { request, index in
            switch scenario {
            case "no-internet" where index == 1: throw URLError(.notConnectedToInternet)
            case "timeout" where index == 1: throw ModelHTTPTransportError.timeout
            case "http-503" where index == 1:
                return try AgentRuntimeResponse(request, body: AgentRuntimeChunks(Data("private upstream body".utf8)), status: 503)
            case "dns" where index == 1: throw URLError(.cannotFindHost)
            case "secure": throw ModelHTTPTransportError.network(.secure)
            case "data-not-allowed": throw ModelHTTPTransportError.network(.dataNotAllowed)
            case "http-401":
                return try AgentRuntimeResponse(request, body: AgentRuntimeChunks(Data("private credential error".utf8)), status: 401)
            case "invalid-response": throw ModelHTTPTransportError.invalidResponse
            case "mixed-recovered", "mixed-exhausted":
                if index == 1 { throw URLError(.notConnectedToInternet) }
                if index == 2 || scenario == "mixed-exhausted" {
                    return try AgentRuntimeResponse(request, body: AgentRuntimeChunks(Data("private upstream body".utf8)), status: 503)
                }
            default: break
            }
            return try AgentRuntimeResponse(request, body: AgentRuntimeChunks(AgentRuntimeText("Recovered \(scenario).")))
        }
        let controller = AgentConversationController(
            store: ConversationStore(directory: directory.appendingPathComponent(scenario)),
            credentialProvider: AgentRuntimeCredentials(endpoint: configuration.endpointURL), transport: transport
        )
        controller.submit("Exercise Pi retry classification: \(scenario).", configuration: configuration)
        try await AgentRuntimeWaitForIdle(controller, within: AgentRuntimePiRetryWait)
        let requests = await transport.requests
        try AgentRuntimeRequire(requests.count == expectedAttempts, "\(scenario) made \(requests.count) attempts; Pi's shared retry policy expected \(expectedAttempts)")
        switch scenario {
        case "secure", "data-not-allowed":
            let condition: ModelHTTPTransportError.NetworkCondition = scenario == "secure" ? .secure : .dataNotAllowed
            try AgentRuntimeRequire(controller.conversation.status == .failed && controller.statusMessage == AgentServiceError.network(condition).errorDescription, "a permanent network policy/security failure lost its safe category or was retried")
        case "http-401":
            try AgentRuntimeRequire(controller.conversation.status == .failed && controller.statusMessage?.contains("HTTP 401") == true && controller.statusMessage?.contains("没有自动重试") == true, "a permanent credential failure lost its status or claimed a retry")
        case "invalid-response":
            try AgentRuntimeRequire(controller.conversation.status == .failed && controller.statusMessage == AgentServiceError.invalidResponse.errorDescription, "invalidResponse lost its fixed safe error")
        case "mixed-exhausted":
            try AgentRuntimeRequire(controller.conversation.status == .failed && controller.statusMessage == AgentServiceError.http(503).errorDescription, "mixed failures received separate retry windows or lost the final safe error")
        default:
            try AgentRuntimeRequire(controller.conversation.status == .ready && controller.statusMessage == nil, "\(scenario) did not recover cleanly through Pi session retry")
            try AgentRuntimeRequire(controller.conversation.visibleEntries.last?.text == "Recovered \(scenario).", "\(scenario) lost its recovered assistant reply")
        }
        for request in requests { try AgentRuntimeRequireToolPairs(request) }
        let journal = controller.conversation.piSessionJSONL ?? ""
        try AgentRuntimeRequire(!journal.contains("private upstream body") && !journal.contains("private credential error") && !journal.contains(AgentRuntimeKey), "Pi retry persisted a raw provider error or credential")
    }
}

/// A body stream that never yields and never finishes on its own: the server
/// accepted the request and then went silent.
private func AgentRuntimeHangingBody() -> AsyncThrowingStream<Data, Error> {
    AsyncThrowingStream { continuation in
        let sleeper = Task {
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(50)) }
        }
        continuation.onTermination = { _ in sleeper.cancel() }
    }
}

@MainActor
private func AgentRuntimeCheckStallWatchdogAbortsSilentRun(_ directory: URL) async throws {
    let configuration = AgentRuntimeConfiguration()
    let credentials = AgentRuntimeCredentials(endpoint: configuration.endpointURL)
    let transport = AgentRuntimeRecordingTransport { request, _ in
        let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
        if body.contains("看门狗之后继续一句。") {
            return try AgentRuntimeResponse(request, body: AgentRuntimeChunks(AgentRuntimeText("看门狗后继续。")))
        }
        return try AgentRuntimeResponse(request, body: AgentRuntimeHangingBody())
    }
    // The stalled conversation stays submittable: a fresh turn runs normally
    // (the transport only hangs the wedged turn's request).
    let controller = AgentConversationController(
        store: ConversationStore(directory: directory), credentialProvider: credentials, transport: transport,
        limits: AgentLimits(stallTimeout: 2)
    )
    controller.submit("这轮会楔死。", configuration: configuration)
    try await AgentRuntimeWaitForIdle(controller)
    try AgentRuntimeRequire(controller.conversation.status == .failed, "a silent wedged run did not fail")
    try AgentRuntimeRequire(controller.statusMessage?.contains("已自动停止") == true, "the stall watchdog lost its fixed copy")
    try AgentRuntimeRequire(await transport.requests.count == 1, "the watchdog allowed extra model calls")

    controller.submit("看门狗之后继续一句。", configuration: configuration)
    try await AgentRuntimeWaitForIdle(controller)
    try AgentRuntimeRequire(controller.conversation.status == .ready, "a turn after a watchdog stop did not finish ready")
    try AgentRuntimeRequire(await transport.requests.count == 2, "the post-watchdog turn made unexpected model calls")
    let transcript = AgentRuntimeTranscript(controller.conversation)
    try AgentRuntimeRequire(transcript.contains("看门狗之后继续一句。"), "the post-watchdog turn lost the stalled conversation history")
}

@MainActor
private func AgentRuntimeCheckSummaryCompactionAcrossTurns(_ directory: URL) async throws {
    try await AgentRuntimeRunCompactionScenario(directory, rounds: 2)
}

/// Exercise only real HTTP -> Pi AgentSession -> compaction -> journal paths.
/// A 22,400-character result costs about 5,600 Pi tokens: one live result fits
/// the 8,192-token model, while successive rounds force actual compaction.
/// Pi owns cut points, split-turn prefixes and the number of summary calls.
@MainActor
private func AgentRuntimeRunCompactionScenario(_ directory: URL, rounds: Int) async throws {
    let configuration = AgentRuntimeConfiguration()
    let credentials = AgentRuntimeCredentials(endpoint: configuration.endpointURL)
    let probe = AgentRuntimeEchoProbe()
    let limits = AgentLimits(contextWindow: 8_192, outputReserve: 1_024)
    let bigValue = String(repeating: "history-payload ", count: 1_400)
    let transport = AgentRuntimeRecordingTransport { request, _ in
        if try AgentRuntimeIsSummaryRequest(request) {
            return try AgentRuntimeResponse(request, body: AgentRuntimeChunks(AgentRuntimeText(AgentRuntimeSummaryAnchor)))
        }
        try AgentRuntimeRequireToolPairs(request)
        let messages = try AgentRuntimeMessages(request)
        guard let userIndex = messages.lastIndex(where: { $0["role"] as? String == "user" }) else {
            throw AgentRuntimeCheckFailure(description: "a compacted main request lost its current user input")
        }
        let input = AgentRuntimeContentText(messages[userIndex])
        try AgentRuntimeRequire(!input.isEmpty, "the compaction fixture could not decode the current user content")
        if input.hasPrefix("COMPACTION-ROUND-") {
            let value = input
            let hasResult = messages.dropFirst(userIndex + 1).contains {
                $0["role"] as? String == "tool" && AgentRuntimeContentText($0).contains("echo-result:\(value)")
            }
            let data = try hasResult ? AgentRuntimeText("Completed \(value).") : AgentRuntimeToolCalls([("echo-\(value)", value)])
            return try AgentRuntimeResponse(request, body: AgentRuntimeChunks(data))
        }
        return try AgentRuntimeResponse(request, body: AgentRuntimeChunks(AgentRuntimeText("Continued from the Pi checkpoint.")))
    }
    let store = ConversationStore(directory: directory)
    let controller = AgentConversationController(store: store, credentialProvider: credentials, transport: transport, limits: limits)
    let echo = AgentTool(
        label: "Runtime echo", name: "runtime_echo", description: "Return the supplied value without side effects.",
        parameters: [
            "type": AnyCodable("object"), "properties": AnyCodable(["value": ["type": "string"]]),
            "required": AnyCodable(["value"]), "additionalProperties": AnyCodable(false)
        ],
        execute: { _, arguments, _, _ in
            guard let value = arguments["value"]?.value as? String else {
                throw AgentRuntimeCheckFailure(description: "Pi did not decode the compaction tool arguments")
            }
            await probe.record(value)
            return AgentToolResult(content: [.text(TextContent(text: "echo-result:\(value) BIGPAYLOAD-\(value) \(bigValue)"))])
        }
    )
    var checkpointAfterSecondRound: Set<String> = []
    for round in 1...rounds {
        controller.submit("COMPACTION-ROUND-\(round)", configuration: configuration, additionalTools: [echo])
        try await AgentRuntimeWaitForIdle(controller, within: 10)
        try AgentRuntimeRequire(controller.conversation.status == .ready, "compaction round \(round) did not finish ready (\(controller.statusMessage ?? "nil"))")
        if round == 2 {
            checkpointAfterSecondRound = Set(try AgentRuntimeCompactions(controller.conversation).map(\.id))
            try AgentRuntimeRequire(!checkpointAfterSecondRound.isEmpty, "successive real tool payloads did not create a Pi compaction checkpoint")
        }
    }
    let expectedValues = (1...rounds).map { "COMPACTION-ROUND-\($0)" }
    try AgentRuntimeRequire(await probe.values == expectedValues, "auto-compaction replayed or skipped a completed Swift tool")
    try AgentRuntimeRequire(controller.conversation.hasCompactedContext, "the UI lost Pi's committed compaction state")
    let checkpoints = try AgentRuntimeCompactions(controller.conversation)
    try AgentRuntimeRequire(checkpoints.allSatisfy { $0.summary.contains(AgentRuntimeSummaryAnchor) && $0.tokensBefore > 0 }, "Pi compaction did not persist the model-produced summary and token checkpoint")
    if rounds > 2 {
        try AgentRuntimeRequire(checkpoints.contains { !checkpointAfterSecondRound.contains($0.id) }, "later oversized rounds did not advance the Pi compaction checkpoint")
    }
    let originalEntries = try AgentRuntimeJournalEntries(controller.conversation)
    let originalIDs = Set(originalEntries.map(\.id))
    for checkpoint in checkpoints {
        try AgentRuntimeRequire(originalIDs.contains(checkpoint.firstKeptEntryId), "a Pi checkpoint references a missing retained entry")
    }
    let rawJournal = controller.conversation.piSessionJSONL ?? ""
    for value in expectedValues {
        try AgentRuntimeRequire(rawJournal.contains("BIGPAYLOAD-\(value)"), "compaction deleted an original tool result from the journal")
    }
    try AgentRuntimeRequire(await store.persistenceError == nil, "a compacted session failed to persist")
    let beforeRestoreRequests = await transport.requests
    let summaryRequests = try beforeRestoreRequests.filter { try AgentRuntimeIsSummaryRequest($0) }
    try AgentRuntimeRequire(!summaryRequests.isEmpty, "Pi never sent a real summarization request")
    try AgentRuntimeRequire(!rawJournal.contains(AgentRuntimeKey), "Pi compaction persisted the bound credential")
    let visibleBeforeRestore = controller.conversation.visibleEntries.map(\.text)

    let restored = AgentConversationController(store: ConversationStore(directory: directory), credentialProvider: credentials, transport: transport, limits: limits)
    await restored.restoreLatest()
    try AgentRuntimeRequire(restored.conversation.id == controller.conversation.id && restored.conversation.visibleEntries.map(\.text) == visibleBeforeRestore, "cold restore lost original conversation entries after compaction")
    let restoredIDs = Set(try AgentRuntimeJournalEntries(restored.conversation).map(\.id))
    try AgentRuntimeRequire(restoredIDs == originalIDs, "cold restore rebuilt or discarded Pi journal entries")
    let restoredCheckpointIDs = Set(try AgentRuntimeCompactions(restored.conversation).map(\.id))
    try AgentRuntimeRequire(restoredCheckpointIDs == Set(checkpoints.map(\.id)), "cold restore lost Pi compaction checkpoints")
    try AgentRuntimeRequire(restored.conversation.hasCompactedContext, "cold restore lost the native compaction UI state")

    restored.submit("COLD-CONTINUE from the latest checkpoint.", configuration: configuration, additionalTools: [echo])
    try await AgentRuntimeWaitForIdle(restored, within: 10)
    try AgentRuntimeRequire(restored.conversation.status == .ready, "cold continuation after compaction failed (\(restored.statusMessage ?? "nil"))")
    let afterColdContinue = await transport.requests
    let continuationRequests = try afterColdContinue.dropFirst(beforeRestoreRequests.count).filter { try !AgentRuntimeIsSummaryRequest($0) }
    try AgentRuntimeRequire(continuationRequests.count == 1, "cold continuation replayed an old model/tool loop")
    let continuationBody = String(decoding: continuationRequests[0].httpBody ?? Data(), as: UTF8.self)
    try AgentRuntimeRequire(continuationBody.contains(AgentRuntimeSummaryAnchor) && continuationBody.contains("COLD-CONTINUE"), "cold continuation ignored the restored Pi summary or current instruction")
    // A compacted request view must actually omit some old payload while all
    // original entries stay in the authoritative tree; no cut index is fixed.
    try AgentRuntimeRequire(expectedValues.contains { !continuationBody.contains("BIGPAYLOAD-\($0)") }, "cold continuation sent every original oversized payload despite compaction")
    try AgentRuntimeRequire(await probe.values == expectedValues, "cold restore replayed an original completed tool")
    let continuedIDs = Set(try AgentRuntimeJournalEntries(restored.conversation).map(\.id))
    try AgentRuntimeRequire(originalIDs.isSubset(of: continuedIDs), "continuing from a checkpoint discarded original journal entries")
    for request in continuationRequests { try AgentRuntimeRequireToolPairs(request) }
    try AgentRuntimeRequire(AgentRuntimeDisk(directory).contains("BIGPAYLOAD-"), "cold continuation dropped the original transcript from persistence")
}

@MainActor
private func AgentRuntimeCheckHallucinatedToolCall(_ directory: URL) async throws {
    let configuration = AgentRuntimeConfiguration()
    let credentials = AgentRuntimeCredentials(endpoint: configuration.endpointURL)
    // Pi's journal retains provider IDs, including a repeated ID in a later
    // assistant batch. Its model-history projection must keep every batch
    // paired; persistence must not impose the old host '~2' renaming scheme.
    let transport = AgentRuntimeRecordingTransport { request, _ in
        try AgentRuntimeRequireToolPairs(request)
        let messages = try AgentRuntimeMessages(request)
        let latest = messages.last { $0["role"] as? String == "user" }.map(AgentRuntimeContentText) ?? ""
        if latest.contains("继续聊") || latest.contains("冷恢复") {
            return try AgentRuntimeResponse(request, body: AgentRuntimeChunks(AgentRuntimeText("对话继续。")))
        }
        let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
        let errors = messages.filter { $0["role"] as? String == "tool" && AgentRuntimeContentText($0).contains("not found") }.count
        if errors >= 2 {
            return try AgentRuntimeResponse(request, body: AgentRuntimeChunks(AgentRuntimeText("好的，我直接回答：这个工具当前不可用。")))
        }
        if body.contains("试一下不存在的工具") {
            let arguments = String(decoding: try JSONSerialization.data(withJSONObject: ["value": "hallucinated"]), as: UTF8.self)
            let frame = try AgentRuntimeFrame(delta: ["role": "assistant", "tool_calls": [["index": 0, "id": "hallucination-call", "type": "function", "function": ["name": "runtime_echo", "arguments": arguments]]]]) + AgentRuntimeEnd("tool_calls")
            return try AgentRuntimeResponse(request, body: AgentRuntimeChunks(frame))
        }
        return try AgentRuntimeResponse(request, body: AgentRuntimeChunks(AgentRuntimeText("对话继续。")))
    }
    let store = ConversationStore(directory: directory)
    let controller = AgentConversationController(store: store, credentialProvider: credentials, transport: transport)
    controller.submit("试一下不存在的工具。", configuration: configuration)
    try await AgentRuntimeWaitForIdle(controller)
    try AgentRuntimeRequire(controller.conversation.status == .ready, "a hallucinated tool call did not finish ready (message=\(controller.statusMessage ?? "nil"))")
    try AgentRuntimeRequire(await store.persistenceError == nil, "duplicate tool call ids bricked conversation persistence")
    let disk = try AgentRuntimeDisk(directory)
    try AgentRuntimeRequire(disk.contains("hallucination-call"), "the retried tool call was dropped from storage")

    let originalEntries = try AgentRuntimeJournalEntries(controller.conversation)
    let originalCalls = originalEntries.flatMap { entry -> [ToolCall] in
        guard case .message(let message) = entry, case .assistant(let assistant) = message.message else { return [] }
        return assistant.content.compactMap { if case .toolCall(let call) = $0 { return call }; return nil }
    }
    try AgentRuntimeRequire(originalCalls.filter { $0.id == "hallucination-call" }.count == 2, "Pi's authoritative journal rewrote or dropped a repeated provider call ID")
    let originalResults = originalEntries.compactMap { entry -> ToolResultMessage? in
        guard case .message(let message) = entry, case .toolResult(let result) = message.message else { return nil }
        return result
    }
    try AgentRuntimeRequire(originalResults.count == 2 && originalResults.allSatisfy { $0.isError && $0.toolName == "runtime_echo" }, "an unknown tool did not produce a paired error result for each real attempt")

    // A later turn still works, and a cold restore preserves the Pi history.
    controller.submit("那继续聊一句。", configuration: configuration)
    try await AgentRuntimeWaitForIdle(controller)
    try AgentRuntimeRequire(controller.conversation.status == .ready, "a turn after the hallucination retry did not finish ready")
    let restored = AgentConversationController(store: ConversationStore(directory: directory), credentialProvider: credentials, transport: transport)
    await restored.restoreLatest()
    try AgentRuntimeRequire(restored.conversation.id == controller.conversation.id, "the Pi conversation with repeated call IDs did not restore from disk")
    let restoredEntries = try AgentRuntimeJournalEntries(restored.conversation)
    try AgentRuntimeRequire(Set(originalEntries.map(\.id)).isSubset(of: Set(restoredEntries.map(\.id))), "cold restore dropped original entries containing repeated provider IDs")
    restored.submit("冷恢复之后继续聊一句。", configuration: configuration)
    try await AgentRuntimeWaitForIdle(restored)
    try AgentRuntimeRequire(restored.conversation.status == .ready && restored.conversation.visibleEntries.last?.text == "对话继续。", "a cold-restored Pi history with repeated call IDs was unusable")
    let requests = await transport.requests
    try AgentRuntimeRequire(requests.count == 5, "repeated call IDs caused an extra model loop on follow-up or restore")
    for request in requests { try AgentRuntimeRequireToolPairs(request) }
    let projectedResults = try AgentRuntimeMessages(requests.last!).filter { $0["role"] as? String == "tool" }
    try AgentRuntimeRequire(projectedResults.count == 2, "Pi's restored model projection dropped an unknown-tool result")
}

@MainActor
private func AgentRuntimeCheckCompactionKeepsUpAcrossRounds(_ directory: URL) async throws {
    try await AgentRuntimeRunCompactionScenario(directory, rounds: 4)
}
