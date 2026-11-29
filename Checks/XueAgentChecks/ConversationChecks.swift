import Foundation
import PiSwiftAI
import PiSwiftAgent
import PiSwiftCodingAgent
import XueAgent
import XueCore

func runConversationChecks() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("xue-conversation-checks-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try await ConversationCheckRoundTrip(directory.appendingPathComponent("round-trip"))
    try await ConversationCheckRecovery(directory.appendingPathComponent("recovery"))
    try await ConversationCheckProtectedFiles(directory.appendingPathComponent("protected"))
    try await ConversationCheckAtomicFailures(directory.appendingPathComponent("failure"))
    try await ConversationCheckDeletion(directory.appendingPathComponent("delete"))
    try await ConversationCheckRetention(directory.appendingPathComponent("retention"))
    try ConversationCheckObservationExpiry()
    try ConversationCheckRequestHygiene()
    try ConversationCheckPiCompactionContext()
    print("Conversation checks passed (persistence, privacy, recovery, retention, request hygiene, Pi compaction context and native-only storage).")
}

private struct ConversationCheckFailure: Error, CustomStringConvertible {
    let description: String
}

private func ConversationCheckRequire(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    guard condition() else { throw ConversationCheckFailure(description: message) }
}

private func ConversationCheckAssistant(
    _ text: String = "", calls: [ToolCall] = [], reason: StopReason = .stop
) -> AgentMessage {
    .assistant(AssistantMessage(
        content: (text.isEmpty ? [] : [.text(TextContent(text: text, textSignature: "text-signature"))]) + calls.map(ContentBlock.toolCall),
        api: .openAICompletions, provider: "openai", model: "checks-model", responseId: "response-id",
        usage: Usage(input: 10, output: 5, cacheRead: 0, cacheWrite: 0, totalTokens: 15),
        stopReason: reason, timestamp: 1_000
    ))
}

private func ConversationCheckUser(_ text: String) -> AgentMessage {
    .user(UserMessage(content: .text(text), timestamp: 1_000))
}

private func ConversationCheckResult(_ id: String, _ name: String, _ text: String, image: String? = nil) -> AgentMessage {
    var content: [ContentBlock] = [.text(TextContent(text: text))]
    if let image { content.append(.image(ImageContent(data: image, mimeType: "image/png"))) }
    return .toolResult(ToolResultMessage(
        toolCallId: id, toolName: name, content: content,
        details: AnyCodable(["privateTree": "private-details-sentinel"]), isError: false, timestamp: 1_001
    ))
}

private func ConversationCheckJSON(_ messages: [AgentMessage]) -> String {
    messages.compactMap(\.asMessage).map { messageToOrderedJSON($0).serialized() }.joined(separator: "\n")
}

private func ConversationCheckPairs(_ messages: [AgentMessage]) throws {
    var pending: [String: String] = [:]
    for message in messages {
        switch message {
        case .assistant(let assistant):
            try ConversationCheckRequire(pending.isEmpty, "A new assistant turn split a tool batch.")
            for block in assistant.content {
                if case .toolCall(let call) = block {
                    try ConversationCheckRequire(pending[call.id] == nil, "Duplicate tool call ID.")
                    pending[call.id] = call.name
                }
            }
        case .toolResult(let result):
            try ConversationCheckRequire(pending[result.toolCallId] == result.toolName, "Orphan or mismatched tool result.")
            pending.removeValue(forKey: result.toolCallId)
        case .user:
            try ConversationCheckRequire(pending.isEmpty, "A user turn split a tool batch.")
        default: break
        }
    }
    try ConversationCheckRequire(pending.isEmpty, "A tool call has no result.")
}

private func ConversationCheckRoundTrip(_ directory: URL) async throws {
    let tool = AITool(name: "lookup", description: "Look up a fact", parameters: ["type": AnyCodable("object")])
    let ordinaryCall = ToolCall(
        id: "ordinary-id", name: "lookup", arguments: [
            "z": AnyCodable(2), "a": AnyCodable(1),
            "headers": AnyCodable(["Authorization": "private-header-sentinel"]),
            "apiKey": AnyCodable("private-api-key-sentinel")
        ],
        argumentsJSON: .object([
            ("z", .number("2")), ("a", .number("1")),
            ("headers", .object([("Authorization", .string("private-header-sentinel"))])),
            ("apiKey", .string("private-api-key-sentinel"))
        ])
    )
    let deviceCall = ToolCall(
        id: "device-id", name: "device_act",
        arguments: ["text": AnyCodable("private-input-sentinel"), "elementID": AnyCodable("private-target-sentinel")],
        argumentsError: "private-parse-error-sentinel"
    )
    var error = AssistantMessage(
        content: [.text(TextContent(text: "private-response-body-sentinel"))], api: .openAICompletions,
        provider: "openai", model: "checks-model",
        usage: Usage(input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0),
        stopReason: .error, errorMessage: "private-response-body-sentinel",
        diagnostics: [AssistantMessageDiagnostic(type: "http", details: ["headers": AnyCodable("private-diagnostic-sentinel")])]
    )
    error.deferred = DeferredHandle(provider: "openai", modelId: "checks-model", api: "x", id: "id", data: AnyCodable("private-deferred-sentinel"))
    let messages: [AgentMessage] = [
        .system(SystemMessage(content: .text("Never send payments."), sections: SystemPromptSections([("constraint", "Keep the blue project")]), toolsAdded: [tool], timestamp: 0)),
        ConversationCheckUser("Remember the blue project."),
        ConversationCheckAssistant(calls: [ordinaryCall, deviceCall], reason: .toolUse),
        ConversationCheckResult("ordinary-id", "lookup", "confirmed fact: blue"),
        ConversationCheckResult("device-id", "device_act", "private-tree-sentinel", image: "private-screenshot-sentinel"),
        ConversationCheckAssistant("Confirmed fact: blue; no payments were sent."),
        ConversationCheckUser("Continue from those facts."), .assistant(error)
    ]
    let conversation = try nativeConversationFixture(messages: messages)
    try ConversationCheckRequire(!conversation.visibleEntries.contains { $0.text.contains("private-response-body-sentinel") }, "Error bodies reached derived UI entries.")
    try ConversationCheckRequire(conversation.visibleEntries.last?.isFailurePlaceholder == true, "a fixed failure must be distinguishable from partial prose")
    guard let partial = ConversationPartialReply.message(text: "模型请求失败，请检查连接后重试。", basedOn: error) else {
        throw ConversationStoreError.invalidTranscript
    }
    let partialConversation = try nativeConversationFixture(messages: [.custom(partial)])
    try ConversationCheckRequire(partialConversation.visibleEntries.last?.isFailurePlaceholder == false, "actual partial prose must not be mistaken for a placeholder even when the text matches")
    try ConversationCheckRequire(partialConversation.visibleEntries.last?.isError == true, "a partial reply must keep its unfinished marker")
    let store = ConversationStore(directory: directory)
    try await store.save(conversation)
    let live = await store.load(id: conversation.id)
    try ConversationCheckRequire(live.map { !ConversationCheckJSON($0.messages).contains("private-input-sentinel") } == true, "The store returned an unfiltered copy beside its native archive.")
    let bytes = try Data(contentsOf: directory.appendingPathComponent("conversations.json"))
    let encoded = String(decoding: bytes, as: UTF8.self)
    for secret in ["private-input-sentinel", "private-target-sentinel", "private-tree-sentinel", "private-screenshot-sentinel",
                   "private-header-sentinel", "private-api-key-sentinel", "private-response-body-sentinel", "private-diagnostic-sentinel",
                   "private-parse-error-sentinel", "private-deferred-sentinel", "private-details-sentinel"] {
        try ConversationCheckRequire(!encoded.contains(secret), "Sensitive content persisted: \(secret)")
    }
    let root = try JSONSerialization.jsonObject(with: bytes) as! [String: Any]
    let record = (root["conversations"] as! [[String: Any]])[0]
    try ConversationCheckRequire(root["schemaVersion"] as? Int == 2, "The writer did not use the native-only schema.")
    try ConversationCheckRequire(record["messages"] == nil && record["contextSummary"] == nil && record["visibleEntries"] == nil,
                                 "A second presentation transcript or old summary was persisted.")
    try ConversationCheckRequire(record["piSessionJSONL"] is String, "Native archive was not required on disk.")
    try ConversationCheckRequire(ConversationCheckJSON(messages).contains("private-input-sentinel"), "Snapshot filtering mutated the original Pi messages.")
    let restoredStore = ConversationStore(directory: directory)
    guard let restored = await restoredStore.load(id: conversation.id) else {
        throw ConversationCheckFailure(description: "Saved conversation did not reload.")
    }
    try ConversationCheckRequire(restored.messages.count == messages.count, "Restored native history was lost.")
    try ConversationCheckPairs(restored.messages)
    let restoredJSON = ConversationCheckJSON(restored.messages)
    try ConversationCheckRequire(restoredJSON.contains("confirmed fact: blue") && restoredJSON.contains("Continue from those facts"), "Model context did not survive reload.")
    try ConversationCheckRequire(restoredJSON.contains("设备参数已省略") && restoredJSON.contains("重新观察"), "Device omission/re-observation must be explicit.")
    guard case .assistant(let assistant) = restored.messages[2],
          case .toolCall(let call) = assistant.content[0] else {
        throw ConversationCheckFailure(description: "The standard assistant/tool message shape changed.")
    }
    let keys = call.argumentsJSON?.objectEntries?.map(\.0) ?? []
    try ConversationCheckRequire(Array(keys.prefix(2)) == ["z", "a"], "Ordered tool arguments were not retained by the PiSwift codec.")
    try ConversationCheckRequire(assistant.responseId == "response-id" && assistant.model == "checks-model", "Standard assistant metadata was not restored.")
    let prepared = ConversationRequestContext.prepare(restored.messages)
    let preparedJSON = ConversationCheckJSON(prepared)
    try ConversationCheckRequire(prepared.count == restored.messages.count && preparedJSON.contains("Remember the blue project")
        && preparedJSON.contains("confirmed fact: blue") && preparedJSON.contains("Continue from those facts"), "Request hygiene discarded restored conversation history.")
    try ConversationCheckPairs(prepared)
}

private func ConversationCheckRecovery(_ directory: URL) async throws {
    let first = ToolCall(id: "done", name: "device_observe", arguments: [:])
    let second = ToolCall(id: "unknown", name: "device_act", arguments: ["text": AnyCodable("private action")])
    let conversation = try nativeConversationFixture(status: .running, messages: [
        ConversationCheckUser("Do the task"), ConversationCheckAssistant(calls: [first, second], reason: .toolUse),
        ConversationCheckResult("done", "device_observe", "old observation")
    ])
    let store = ConversationStore(directory: directory)
    try await store.save(conversation)
    guard let restored = await ConversationStore(directory: directory).load(id: conversation.id) else {
        throw ConversationCheckFailure(description: "Interrupted native conversation did not reload.")
    }
    try ConversationCheckRequire(restored.status == .interrupted, "Running must restore as interrupted.")
    try ConversationCheckRequire(restored.messages.count == 3, "The store fabricated a second protocol recovery transcript.")
    let manager = SessionManager.inMemory(entries: try PiConversationArchive.entries(for: restored))
    let model = Model(
        id: "checks-model", name: "Checks", api: .openAICompletions, provider: "openai", baseUrl: "https://checks.invalid",
        reasoning: false, input: [.text], cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
        contextWindow: 100_000, maxTokens: 100
    )
    let wire = transformMessages(convertToLlm(manager.buildSessionProjection().messages), model: model).map(AgentMessage.init)
    try ConversationCheckPairs(wire)
    guard case .toolResult(let result) = wire.last else {
        throw ConversationCheckFailure(description: "Pi did not supply an interrupted tool result at the request boundary.")
    }
    try ConversationCheckRequire(result.toolCallId == "unknown" && result.toolName == "device_act" && result.isError,
                                 "Pi's unknown-delivery projection lost its paired error result.")
    let reloaded = await ConversationStore(directory: directory).load(id: conversation.id)
    try ConversationCheckRequire(reloaded?.messages.count == 3 && reloaded?.piSessionJSONL == restored.piSessionJSONL,
                                 "Request recovery mutated the native archive.")
    do {
        _ = try nativeConversationFixture(messages: [.custom(AgentCustomMessage(role: "notice", payload: AnyCodable(["value": "retain me"])))])
        throw ConversationCheckFailure(description: "Custom message payloads must not be silently discarded.")
    } catch ConversationStoreError.unsupportedCustomMessage { }
}

private func ConversationCheckProtectedFiles(_ directory: URL) async throws {
    for (name, text) in [("corrupt", "{broken json"), ("future", "{\"schemaVersion\":999,\"conversations\":[],\"preserve\":true}")] {
        let location = directory.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: location, withIntermediateDirectories: true)
        let file = location.appendingPathComponent("conversations.json")
        let original = Data(text.utf8)
        try original.write(to: file)
        let store = ConversationStore(directory: location)
        let error = await store.persistenceError
        try ConversationCheckRequire(error != nil, "Unreadable/future history must be visible to the UI.")
        do {
            try await store.save(try nativeConversationFixture(messages: [ConversationCheckUser("new")]))
            throw ConversationCheckFailure(description: "Protected history was overwritten by save.")
        } catch ConversationStoreError.historyRequiresExplicitClear { }
        do {
            try await store.delete(id: UUID())
            throw ConversationCheckFailure(description: "Single-record deletion bypassed protected history.")
        } catch ConversationStoreError.historyRequiresExplicitClear { }
        let afterBlockedWrite = try Data(contentsOf: file)
        try ConversationCheckRequire(afterBlockedWrite == original, "Corrupt/future bytes were replaced before an explicit clear.")
        try await store.deleteAll()
        let afterClearError = await store.persistenceError
        try ConversationCheckRequire(afterClearError == nil, "Explicit clear must unblock persistence.")
        let new = try nativeConversationFixture(messages: [ConversationCheckUser("after explicit clear")])
        try await store.save(new)
        let restored = await ConversationStore(directory: location).load(id: new.id)
        try ConversationCheckRequire(restored != nil, "Save did not recover after explicit clear.")
    }
}

private func ConversationCheckAtomicFailures(_ directory: URL) async throws {
    let store = ConversationStore(directory: directory)
    let original = try nativeConversationFixture(messages: [ConversationCheckUser("original fact")])
    try await store.save(original)
    let file = directory.appendingPathComponent("conversations.json")
    try FileManager.default.removeItem(at: file)
    try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
    var updated = original
    try appendNativeConversationFixture(ConversationCheckUser("must not commit"), to: &updated)
    do {
        try await store.save(updated)
        throw ConversationCheckFailure(description: "Writing over a directory unexpectedly succeeded.")
    } catch ConversationStoreError.persistenceFailed { }
    let afterSave = await store.load(id: original.id)
    try ConversationCheckRequire(afterSave?.messages.count == 1, "Failed save changed memory.")
    do {
        try await store.delete(id: original.id)
        throw ConversationCheckFailure(description: "Failed single delete did not throw.")
    } catch ConversationStoreError.persistenceFailed { }
    do {
        try await store.deleteAll()
        throw ConversationCheckFailure(description: "Failed deleteAll did not throw.")
    } catch ConversationStoreError.persistenceFailed { }
    let retained = await store.all()
    let failure = await store.persistenceError
    try ConversationCheckRequire(retained.count == 1 && failure != nil, "Failed mutations must retain records and expose a persistence error.")
    try FileManager.default.removeItem(at: file)
    try await store.save(updated)
    let retried = await store.load(id: original.id)
    let retryError = await store.persistenceError
    try ConversationCheckRequire(retried?.messages.count == 2 && retryError == nil, "A successful retry did not commit and clear the error.")
}

private func ConversationCheckDeletion(_ directory: URL) async throws {
    let store = ConversationStore(directory: directory)
    let first = try nativeConversationFixture(messages: [ConversationCheckUser("first")])
    let second = try nativeConversationFixture(messages: [ConversationCheckUser("second")])
    try await store.save(first)
    try await store.save(second)
    try await store.delete(id: first.id)
    let remaining = await ConversationStore(directory: directory).all()
    try ConversationCheckRequire(remaining.count == 1 && remaining[0].id == second.id, "Single deletion did not persist.")
    try await store.deleteAll()
    let empty = await ConversationStore(directory: directory).all()
    try ConversationCheckRequire(empty.isEmpty, "DeleteAll did not clear persisted conversations.")
}

private func ConversationCheckRetention(_ directory: URL) async throws {
    let store = ConversationStore(directory: directory)
    let now = Date()
    let expiredDate = now.addingTimeInterval(-31 * 86_400)
    let expired = try nativeConversationFixture(createdAt: expiredDate, updatedAt: expiredDate, messages: [ConversationCheckUser("expired")])
    try await store.save(expired)
    let absent = await store.load(id: expired.id)
    try ConversationCheckRequire(absent == nil, "The standard 30-day policy did not expire an ended record.")
    let running = try nativeConversationFixture(createdAt: expiredDate, updatedAt: expiredDate, status: .running, messages: [ConversationCheckUser("running")])
    try await store.save(running)
    var newest: UUID?
    for index in 0..<54 {
        let record = try nativeConversationFixture(updatedAt: now.addingTimeInterval(Double(index)), messages: [ConversationCheckUser("recent \(index)")])
        newest = record.id
        try await store.save(record)
    }
    let records = await store.all()
    try ConversationCheckRequire(records.count == 50 && records.contains { $0.id == running.id }, "Retention must cap ended history while protecting running records.")
    try ConversationCheckRequire(records.first?.id == newest, "History ordering must use the most recent update.")
    let reloaded = await ConversationStore(directory: directory).all()
    try ConversationCheckRequire(reloaded.count == 50 && reloaded.contains { $0.id == running.id && $0.status == .interrupted }, "Retention removed a running record before recovery.")
}

private func ConversationCheckObservationExpiry() throws {
    let stale = ToolResultMessage(
        toolCallId: "old-observe", toolName: "device_observe",
        content: [.text(TextContent(text: "old-tree-sentinel")), .image(ImageContent(data: "old-image-sentinel", mimeType: "image/png"))],
        details: AnyCodable(["privateTree": "old-details-sentinel"]),
        usage: Usage(input: 2, output: 3, cacheRead: 0, cacheWrite: 0, totalTokens: 5),
        nestedCalls: NestedToolCalls(calls: [NestedToolCallRecord(
            id: "nested", name: "capture", arguments: ["target": AnyCodable("old-nested-sentinel")], status: .error
        )], complete: true),
        isError: true, timestamp: 1_001, durationMs: 42
    )
    let messages: [AgentMessage] = [
        ConversationCheckUser("Observe"),
        ConversationCheckAssistant(calls: [ToolCall(id: "old-observe", name: "device_observe", arguments: [:])], reason: .toolUse),
        .toolResult(stale),
        ConversationCheckAssistant("Old observation received"), ConversationCheckUser("Observe again"),
        ConversationCheckAssistant(calls: [ToolCall(id: "new-observe", name: "device_observe", arguments: [:])], reason: .toolUse),
        ConversationCheckResult("new-observe", "device_observe", "new-tree-sentinel", image: "new-image-sentinel"),
        ConversationCheckAssistant(calls: [ToolCall(id: "act", name: "device_act", arguments: [:])], reason: .toolUse),
        ConversationCheckResult("act", "device_act", "action status"),
        ConversationCheckAssistant(calls: [ToolCall(id: "ordinary", name: "ordinary_observe", arguments: [:])], reason: .toolUse),
        ConversationCheckResult("ordinary", "ordinary_observe", "ordinary-tree-sentinel"),
        ConversationCheckAssistant("Done"), ConversationCheckUser("Continue")
    ]
    let result = ConversationRequestContext.prepare(messages)
    let json = ConversationCheckJSON(result)
    try ConversationCheckRequire(result.count == messages.count, "Expiring an observation must preserve every message and tool pair.")
    try ConversationCheckRequire(!json.contains("old-tree-sentinel") && !json.contains("old-image-sentinel") && json.contains("旧设备结果已过期"), "Old device trees/images were resent.")
    try ConversationCheckRequire(json.contains("new-tree-sentinel") && json.contains("new-image-sentinel") && json.contains("action status") && json.contains("ordinary-tree-sentinel"), "The latest observation, latest device result or an ordinary tool result was discarded.")
    guard case .toolResult(let expired) = result[2], case .toolResult(let original) = messages[2],
          case .toolResult(let latestObservation) = result[6], case .toolResult(let latestResult) = result[8] else {
        throw ConversationCheckFailure(description: "Request hygiene changed the result message roles.")
    }
    try ConversationCheckRequire(expired.details == nil && expired.nestedCalls == nil, "Expired device results retained private metadata.")
    try ConversationCheckRequire(expired.toolCallId == original.toolCallId && expired.toolName == original.toolName
        && expired.timestamp == original.timestamp && expired.isError == original.isError
        && expired.durationMs == original.durationMs && expired.usage?.totalTokens == original.usage?.totalTokens, "Expiring a result changed its protocol identity, outcome or usage metadata.")
    try ConversationCheckRequire(latestObservation.details != nil && latestResult.details != nil, "The latest observation/result lost live metadata.")
    try ConversationCheckPairs(result)
    try ConversationCheckRequire(ConversationCheckJSON(messages).contains("old-image-sentinel"), "Preparing a request mutated the authoritative history.")
    try ConversationCheckRequire(ConversationCheckJSON(ConversationRequestContext.prepare(result)) == json, "Request hygiene is not idempotent.")

    // A post-action observation replaces the preceding observe even when both
    // are in the same user turn, which cannot be summarized as old history.
    let beforeTree = String(repeating: "before-tree", count: 1_700)
    let afterTree = String(repeating: "after-tree", count: 1_700)
    func payload(_ tree: String) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: ["observation": ["elements": [["label": tree]]]]), as: UTF8.self)
    }
    let task: [AgentMessage] = [
        ConversationCheckUser("Open and navigate"),
        ConversationCheckAssistant(calls: [ToolCall(id: "before", name: "device_observe", arguments: [:])], reason: .toolUse),
        ConversationCheckResult("before", "device_observe", try payload(beforeTree)),
        ConversationCheckAssistant(calls: [ToolCall(id: "after", name: "device_act", arguments: [:])], reason: .toolUse),
        ConversationCheckResult("after", "device_act", try payload(afterTree))
    ]
    let postAction = ConversationRequestContext.prepare(task)
    let postActionJSON = ConversationCheckJSON(postAction)
    try ConversationCheckRequire(!postActionJSON.contains(beforeTree) && postActionJSON.contains(afterTree), "Post-action capture failed to replace the old observe.")
    try ConversationCheckPairs(postAction)

    // Verification screenshots also supersede an earlier observe. A later
    // result without a capture must coexist with the freshest observation.
    let verified = task + [
        ConversationCheckAssistant(calls: [ToolCall(id: "verify", name: "device_verify", arguments: [:])], reason: .toolUse),
        ConversationCheckResult("verify", "device_verify", "verification status", image: "verified-image-sentinel"),
        ConversationCheckAssistant(calls: [ToolCall(id: "status", name: "device_act", arguments: [:])], reason: .toolUse),
        ConversationCheckResult("status", "device_act", "latest-status-sentinel")
    ]
    let verifiedRequest = ConversationRequestContext.prepare(verified)
    let verifiedJSON = ConversationCheckJSON(verifiedRequest)
    try ConversationCheckRequire(!verifiedJSON.contains(beforeTree) && !verifiedJSON.contains(afterTree)
        && verifiedJSON.contains("verified-image-sentinel") && verifiedJSON.contains("latest-status-sentinel"), "The freshest verification capture and latest result were not retained together.")
    try ConversationCheckPairs(verifiedRequest)
}

private func ConversationCheckRequestHygiene() throws {
    let oldTool = AITool(name: "old_tool", description: "Old", parameters: ["type": AnyCodable("object")])
    let newTool = AITool(name: "new_tool", description: "New", parameters: ["type": AnyCodable("object")])
    let longGoal = String(repeating: "保留原始目标；禁止付款。", count: 2_000)
    let partialText = "已完成第一步，尚未核对结果。"
    let partial = AgentMessage.custom(AgentCustomMessage(
        role: ConversationPartialReply.role, payload: AnyCodable(["text": partialText]), timestamp: 2_000
    ))
    let messages: [AgentMessage] = [
        .system(SystemMessage(content: .text("Keep all constraints."), toolsAdded: [oldTool], timestamp: 0)),
        ConversationCheckUser(longGoal), ConversationCheckAssistant("Confirmed blue project."),
        .system(SystemMessage(
            content: .text("Updated constraint: do not send messages."), sections: SystemPromptSections([("goal", "blue project")]),
            toolsAdded: [newTool], toolsRemoved: [ToolReference(name: oldTool.name)], timestamp: 2_000
        )),
        partial, ConversationCheckUser("Continue from the partial reply.")
    ]
    let prepared = ConversationRequestContext.prepare(messages)
    guard prepared.count == messages.count, case .assistant(let standardized) = prepared[4] else {
        throw ConversationCheckFailure(description: "A partial reply was discarded instead of standardized in place.")
    }
    try ConversationCheckRequire(standardized.stopReason == .length && standardized.content.count == 1
        && standardized.content.contains { if case .text(let text) = $0 { return text.text == partialText }; return false }, "Partial prose lost its unfinished status or acquired fabricated content.")
    for index in messages.indices where index != 4 {
        try ConversationCheckRequire(ConversationCheckJSON([prepared[index]]) == ConversationCheckJSON([messages[index]]), "Request hygiene rewrote, reordered or truncated ordinary history at index \(index).")
    }
    try ConversationCheckRequire(getCurrentTools(prepared.compactMap(\.asMessage)).map(\.name) == ["new_tool"], "Request hygiene lost effective tool updates.")
    let currentSystem = getCurrentSystemMessage(prepared.compactMap(\.asMessage))
    try ConversationCheckRequire(currentSystem.map(getSystemMessageText)?.contains("do not send messages") == true, "Request hygiene lost effective system constraints.")
    guard case .custom(let originalPartial) = messages[4] else {
        throw ConversationCheckFailure(description: "Request preparation mutated the authoritative partial reply.")
    }
    try ConversationCheckRequire(originalPartial.role == ConversationPartialReply.role
        && (originalPartial.payload?.value as? [String: Any])?["text"] as? String == partialText, "Request preparation changed the authoritative partial payload.")
    try ConversationCheckRequire(ConversationRequestContext.prepare([]).isEmpty, "Empty context gained synthetic history.")

    // Protocol recovery belongs to Pi. Hygiene must not invent results or
    // rename duplicate IDs, even when the supplied sequence is incomplete.
    let reusedCall = ToolCall(id: "duplicate", name: "lookup", arguments: [:])
    let incomplete: [AgentMessage] = [
        ConversationCheckUser("pending work"), ConversationCheckAssistant(calls: [reusedCall], reason: .toolUse),
        ConversationCheckAssistant(calls: [reusedCall], reason: .toolUse),
        ConversationCheckResult("orphan", "lookup", "mismatched result")
    ]
    let untouched = ConversationRequestContext.prepare(incomplete)
    try ConversationCheckRequire(untouched.count == incomplete.count && ConversationCheckJSON(untouched) == ConversationCheckJSON(incomplete), "Request hygiene repaired protocol state owned by Pi.")

    for reason in [StopReason.error, .aborted] {
        let failed = AgentMessage.assistant(AssistantMessage(
            content: [.text(TextContent(text: "private-response-body-sentinel"))], api: .openAICompletions,
            provider: "openai", model: "checks-model",
            usage: Usage(input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0),
            stopReason: reason, errorMessage: "private-error-sentinel",
            diagnostics: [AssistantMessageDiagnostic(type: "http", details: ["headers": AnyCodable("private-diagnostic-sentinel")])]
        ))
        let safe = ConversationRequestContext.prepare([failed])
        let safeJSON = ConversationCheckJSON(safe)
        try ConversationCheckRequire(!safeJSON.contains("private-response-body-sentinel") && !safeJSON.contains("private-error-sentinel")
            && !safeJSON.contains("private-diagnostic-sentinel"), "A provider failure body or diagnostic reached model context.")
        guard safe.count == 1, case .assistant(let assistant) = safe[0] else {
            throw ConversationCheckFailure(description: "Request hygiene discarded a terminal failure.")
        }
        try ConversationCheckRequire(assistant.stopReason == reason && !assistant.content.isEmpty && assistant.errorMessage == nil
            && assistant.diagnostics == nil, "A failed reply lost its outcome or retained private metadata.")
        try ConversationCheckRequire(ConversationCheckJSON([failed]).contains("private-response-body-sentinel"), "Failure filtering mutated the original transcript.")
    }
}

private func ConversationCheckPiCompactionContext() throws {
    // Exercise Pi's real journal projection and converter, without duplicating
    // the privacy hook checks in PiSessionChecks.
    let manager = SessionManager.inMemory("/tmp")
    manager.appendMessage(ConversationCheckUser("Old goal: blue project; no payments."))
    manager.appendMessage(ConversationCheckAssistant("Old confirmed fact."))
    let latestGoal = "Continue the blue project without sending payments."
    let kept = manager.appendMessage(ConversationCheckUser(latestGoal))
    let summary = "蓝色项目；已确认旧事实；禁止付款；设备观察已过期。"
    manager.appendCompaction(summary, kept, 10_000)
    let projected = manager.buildSessionProjection().messages
    try ConversationCheckRequire(projected.contains { if case .custom(let custom) = $0 { return custom.role == "compactionSummary" }; return false }, "Pi's compaction projection fixture contains no summary.")
    let prepared = ConversationRequestContext.prepare(projected)
    let expected = convertToLlm(projected).map { messageToOrderedJSON($0).serialized() }
    let actual = convertToLlm(prepared).map { messageToOrderedJSON($0).serialized() }
    try ConversationCheckRequire(prepared.count == projected.count && actual == expected, "Request hygiene changed Pi's compaction projection.")
    try ConversationCheckRequire(actual.joined().contains(summary) && actual.joined().contains(latestGoal), "Pi's compaction summary or kept goal disappeared before the model request.")

    // A custom-only view is valid Pi context too: compactMap(asMessage) would
    // silently drop its only source of history, so check it independently.
    let summaryOnly = [makeCompactionSummaryAgentMessage(CompactionSummaryMessage(summary: summary, tokensBefore: 10_000, timestamp: 1_000))]
    let keptSummary = ConversationRequestContext.prepare(summaryOnly)
    guard keptSummary.count == 1, case .custom(let custom) = keptSummary[0],
          case .compactionSummary(let decoded) = custom.decode() else {
        throw ConversationCheckFailure(description: "A custom-only Pi compaction summary was deleted or rewritten.")
    }
    try ConversationCheckRequire(decoded.summary == summary && decoded.tokensBefore == 10_000 && decoded.timestamp == 1_000, "Pi compaction summary payload or timestamp changed.")
    try ConversationCheckRequire(convertToLlm(keptSummary).count == 1, "The retained Pi summary could not be converted for the model.")
}
