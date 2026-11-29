import Foundation
import PiSwiftAI
import PiSwiftAgent
import PiSwiftCodingAgent
import XueAgent
import XueCore

/// Local, deterministic storage checks; no model/network requests are needed.
func runPiConversationArchiveChecks() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("xue-pi-archive-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try await PiArchiveCheckNativeContract(root.appendingPathComponent("contract"))
    try await PiArchiveCheckEmptySession(root.appendingPathComponent("empty"))
    try await PiArchiveCheckUnsupportedSchema(root.appendingPathComponent("unsupported"))
    try await PiArchiveCheckRoundTrip(root.appendingPathComponent("roundtrip"))
    try await PiArchiveCheckRestoredPartialCompaction(root.appendingPathComponent("partial-compaction"))
    try await PiArchiveCheckCompactionRestart(root.appendingPathComponent("compaction"))
    try await PiArchiveCheckFullCompactionRestart(root.appendingPathComponent("full-compaction"))
    try PiArchiveCheckTreeAndEdits()
    try PiArchiveCheckPrivacy()
    try await PiArchiveCheckCorruption(root.appendingPathComponent("corruption"))
    try await PiArchiveCheckAtomicCommit(root.appendingPathComponent("atomic"))
    try await PiArchiveCheckConcurrentSnapshots()
    print("Pi conversation archive checks passed (native-only schema, empty sessions, unsupported-schema protection, tree/IDs, partials, compaction restart, context edits, strict corruption protection, privacy, atomic commits and concurrent snapshots).")
}

private struct PiArchiveFailure: Error, CustomStringConvertible { let description: String }
private func PiArchiveRequire(_ condition: Bool, _ message: String) throws {
    guard condition else { throw PiArchiveFailure(description: message) }
}
private func PiArchiveUser(_ text: String) -> AgentMessage {
    .user(UserMessage(content: .text(text), timestamp: 1_000))
}
private func PiArchiveAssistant(_ text: String, calls: [ToolCall] = [], reason: StopReason = .stop) -> AgentMessage {
    .assistant(AssistantMessage(
        content: [.text(TextContent(text: text))] + calls.map(ContentBlock.toolCall),
        api: .openAICompletions, provider: "openai", model: "archive-check",
        usage: Usage(input: 2, output: 1, cacheRead: 0, cacheWrite: 0, totalTokens: 3),
        stopReason: reason, timestamp: 2_000
    ))
}
private func PiArchiveResult(_ id: String, name: String = "lookup") -> AgentMessage {
    .toolResult(ToolResultMessage(toolCallId: id, toolName: name,
        content: [.text(TextContent(text: "confirmed fact"))], isError: false, timestamp: 3_000))
}
private func PiArchiveIDs(_ entries: [FileEntry]) -> [String] {
    entries.compactMap { if case .entry(let item) = $0 { return item.id }; return nil }
}
private func PiArchiveContent(_ messages: [AgentMessage]) -> String {
    messages.map { encodeAgentMessageJSON($0).serialized() }.joined(separator: "\n")
}
private func PiArchiveMutating(_ jsonl: String, _ transform: (inout [[String: Any]]) -> Void) throws -> String {
    var objects = try jsonl.split(separator: "\n").map {
        try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any]
    }
    transform(&objects)
    return try objects.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }.joined(separator: "\n") + "\n"
}

private func PiArchiveCheckNativeContract(_ directory: URL) async throws {
    let manager = SessionManager.inMemory()
    manager.appendMessage(PiArchiveUser("native owns the original goal"))
    manager.appendMessage(PiArchiveAssistant("native owns the reply"))
    var conversation = AgentConversation(status: .running)
    try PiConversationArchive.capture(manager, into: &conversation)
    // Neither a stale UI view nor its compaction cache is a persistence source.
    conversation.messages = [PiArchiveUser("UI-ONLY-SHADOW")]
    conversation.hasCompactedContext = true
    let encoded = try JSONEncoder().encode(conversation)
    let record = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
    try PiArchiveRequire(Set(record.keys) == ["id", "createdAt", "updatedAt", "status", "piSessionJSONL"],
                         "Conversation persistence contains fields beyond metadata and its native journal.")
    try PiArchiveRequire(!String(decoding: encoded, as: UTF8.self).contains("UI-ONLY-SHADOW"), "UI projection was serialized beside the journal.")
    let decoded = try JSONDecoder().decode(AgentConversation.self, from: encoded)
    try PiArchiveRequire(decoded.messages.count == 2 && !decoded.hasCompactedContext
        && decoded.visibleEntries.first?.text == "native owns the original goal", "Decode did not derive UI solely from native records.")
    for replacement in [nil, NSNull(), 42] as [Any?] {
        var invalid = record
        invalid["piSessionJSONL"] = replacement
        do {
            _ = try JSONDecoder().decode(AgentConversation.self, from: JSONSerialization.data(withJSONObject: invalid))
            throw PiArchiveFailure(description: "Missing, null or non-string native journal was accepted.")
        } catch is DecodingError { }
    }
    let store = ConversationStore(directory: directory)
    try await store.save(conversation)
    let file = directory.appendingPathComponent("conversations.json")
    let root = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
    try PiArchiveRequire(root["schemaVersion"] as? Int == 2, "Native-only index was not written as schema 2.")
    let persisted = (root["conversations"] as! [[String: Any]])[0]
    try PiArchiveRequire(Set(persisted.keys) == Set(record.keys), "Index serialized a second copy of the UI transcript.")
    guard let saved = await store.load(id: conversation.id),
          let restored = await ConversationStore(directory: directory).load(id: conversation.id) else {
        throw PiArchiveFailure(description: "Native-only metadata/journal did not reload.")
    }
    try PiArchiveRequire(saved.messages.count == 2 && !saved.hasCompactedContext, "Save retained an unrelated UI projection in memory.")
    try PiArchiveRequire(restored.status == .interrupted && restored.createdAt == conversation.createdAt
        && restored.updatedAt == conversation.updatedAt, "Cold recovery lost metadata or running-status interruption.")
    try PiArchiveRequire(PiArchiveIDs(try PiConversationArchive.entries(for: restored)) == manager.getEntries().map(\.id),
                         "Cold recovery regenerated native entry IDs.")
}

private func PiArchiveCheckEmptySession(_ directory: URL) async throws {
    let fresh = AgentConversation()
    try PiArchiveRequire(fresh.piSessionJSONL == nil && fresh.messages.isEmpty && !fresh.hasCompactedContext,
                         "A fresh empty conversation has unexpected history.")
    let entries = try PiConversationArchive.entries(for: fresh)
    try PiArchiveRequire(entries.count == 1, "Empty session did not use a native header-only journal.")
    let store = ConversationStore(directory: directory)
    try await store.save(fresh)
    guard let saved = await store.load(id: fresh.id), let journal = saved.piSessionJSONL,
          let restored = await ConversationStore(directory: directory).load(id: fresh.id) else {
        throw PiArchiveFailure(description: "An empty native session did not survive its first save and cold restart.")
    }
    try PiArchiveRequire(restored.piSessionJSONL == journal && restored.messages.isEmpty && !restored.hasCompactedContext,
                         "Empty native journal or UI state changed on cold restart.")
    let direct = try JSONDecoder().decode(AgentConversation.self, from: JSONEncoder().encode(fresh))
    try PiArchiveRequire(direct.piSessionJSONL != nil && direct.messages.isEmpty, "Encoding a new empty conversation omitted its required journal.")
    var presentationOnly = AgentConversation()
    presentationOnly.messages = [PiArchiveUser("must never reconstruct a native tree")]
    do { _ = try PiConversationArchive.entries(for: presentationOnly); throw PiArchiveFailure(description: "Archive imported UI-only messages.") }
    catch ConversationStoreError.invalidTranscript { }
    do { _ = try JSONEncoder().encode(presentationOnly); throw PiArchiveFailure(description: "Encoder persisted UI-only messages without a journal.") }
    catch ConversationStoreError.invalidTranscript { }
    do { try await store.save(presentationOnly); throw PiArchiveFailure(description: "Store imported UI-only messages.") }
    catch ConversationStoreError.invalidTranscript { }
    try PiArchiveRequire(await store.all().count == 1, "Rejected UI-only save changed committed memory.")
}

private func PiArchiveCheckUnsupportedSchema(_ directory: URL) async throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let file = directory.appendingPathComponent("conversations.json")
    // Version rejection must happen before attempting to interpret records.
    let original = Data("{\"schemaVersion\":1,\"conversations\":[\"unsupported-source-record\"]}".utf8)
    try original.write(to: file)
    let store = ConversationStore(directory: directory)
    try PiArchiveRequire(await store.requiresExplicitClear, "Schema 1 was accepted by the native-only store.")
    try PiArchiveRequire(await store.persistenceError == ConversationStoreError.unsupportedSchemaVersion(1).localizedDescription,
                         "Schema 1 was interpreted as a native record instead of rejected by version.")
    try PiArchiveRequire(await store.all().isEmpty, "Unsupported history leaked into the native store.")
    do { try await store.save(AgentConversation()); throw PiArchiveFailure(description: "Save replaced unsupported history.") }
    catch ConversationStoreError.historyRequiresExplicitClear { }
    do { try await store.delete(id: UUID()); throw PiArchiveFailure(description: "Delete bypassed unsupported history protection.") }
    catch ConversationStoreError.historyRequiresExplicitClear { }
    try PiArchiveRequire(try Data(contentsOf: file) == original, "Schema 1 source bytes were changed or implicitly migrated.")
    try await store.deleteAll()
    let cleared = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
    let protected = await store.requiresExplicitClear
    try PiArchiveRequire(cleared["schemaVersion"] as? Int == 2 && (cleared["conversations"] as? [Any])?.isEmpty == true
        && !protected, "Explicit clear did not create an empty writable native-only index.")
}

private func PiArchiveCheckRoundTrip(_ directory: URL) async throws {
    let manager = SessionManager.inMemory()
    manager.appendMessage(PiArchiveUser("remember the blue project"))
    manager.appendMessage(PiArchiveAssistant("finished first turn"))
    manager.appendMessage(PiArchiveUser("continue"))
    manager.appendMessage(PiArchiveAssistant("unsafe provider failure body", reason: .error))
    let transform: (AgentMessage) -> AgentMessage = { message in
        guard case .assistant(let assistant) = message, assistant.stopReason == .error,
              let partial = ConversationPartialReply.message(text: "safe actual streamed prose", basedOn: assistant) else { return message }
        return .custom(partial)
    }
    var conversation = AgentConversation(status: .failed)
    try PiConversationArchive.capture(manager, into: &conversation, transform: transform)
    try PiArchiveRequire(conversation.piSessionJSONL?.contains("unsafe provider failure body") == false, "A raw error body reached the journal.")
    try PiArchiveRequire(conversation.visibleEntries.last?.text == "safe actual streamed prose", "Capture dropped the streamed partial.")
    let store = ConversationStore(directory: directory)
    try await store.save(conversation)
    guard let restored = await ConversationStore(directory: directory).load(id: conversation.id) else {
        throw PiArchiveFailure(description: "Native conversation did not reload.")
    }
    try PiArchiveRequire(restored.visibleEntries.last?.text == "safe actual streamed prose" && restored.visibleEntries.last?.isError == true,
                         "Partial prose/unfinished presentation was lost on restart.")
    let entries = try PiConversationArchive.entries(for: restored)
    try PiArchiveRequire(PiArchiveIDs(entries) == manager.getEntries().map(\.id), "Native entry IDs were regenerated on restore.")
    try PiArchiveRequire(entries.contains { if case .entry(.customMessage(let item)) = $0 { return item.customType == ConversationPartialReply.role }; return false },
                         "Partial prose was not represented by a whitelisted native custom_message record.")
    let json = PiArchiveContent(SessionManager.inMemory(entries: entries).buildSessionProjection().messages)
    try PiArchiveRequire(json.contains("safe actual streamed prose") && json.contains("blue project"), "The restored Pi model projection lost ordinary or partial history.")
}

private actor PiArchiveSummaryRecorder {
    private(set) var requests: [String] = []
    func reply(_ model: Model, _ context: TranscriptContext) -> AssistantMessageEventStream {
        requests.append(String(describing: context.messages))
        let stream = AssistantMessageEventStream()
        stream.push(.done(reason: .stop, message: AssistantMessage(
            content: [.text(TextContent(text: "summary retains the unfinished partial"))],
            api: model.api, provider: model.provider, model: model.id,
            usage: Usage(input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0), stopReason: .stop
        )))
        return stream
    }
}

private func PiArchiveCheckRestoredPartialCompaction(_ directory: URL) async throws {
    let manager = SessionManager.inMemory()
    manager.appendMessage(PiArchiveUser("continue the unfinished task"))
    manager.appendMessage(PiArchiveAssistant("private provider failure", reason: .error))
    var conversation = AgentConversation(status: .failed)
    try PiConversationArchive.capture(manager, into: &conversation, transform: { message in
        guard case .assistant(let assistant) = message,
              let partial = ConversationPartialReply.message(text: "COLD-RESTORED-PARTIAL-PROSE", basedOn: assistant) else { return message }
        return .custom(partial)
    })
    try await ConversationStore(directory: directory).save(conversation)
    guard let restored = await ConversationStore(directory: directory).load(id: conversation.id) else {
        throw PiArchiveFailure(description: "Partial compaction fixture did not cold-reload.")
    }
    let restarted = SessionManager.inMemory(entries: try PiConversationArchive.entries(for: restored))
    let messages = restarted.buildSessionProjection().messages
    try PiArchiveRequire(messages.contains { if case .custom(let custom) = $0 { return custom.role == "hookMessage" }; return false },
                         "Compaction fixture bypassed Pi's native hookMessage projection.")
    // Use the real cold-restored native projection through the same hygiene
    // and Pi converter as a normal request, rather than a hand-built carrier.
    let original = PiArchiveContent(messages)
    let wire = convertToLlm(ConversationRequestContext.prepare(messages))
    guard wire.count == 2, case .custom(let nativePartial) = messages[1],
          case .user = wire[0], case .assistant(let partial) = wire[1] else {
        throw PiArchiveFailure(description: "Cold-restored native partial became user content or disappeared at the request converter.")
    }
    try PiArchiveRequire(partial.stopReason == .length && partial.timestamp == nativePartial.timestamp
        && partial.content.count == 1 && partial.content.contains {
            if case .text(let text) = $0 { return text.text == "COLD-RESTORED-PARTIAL-PROSE" }; return false
        }, "Native partial lost its unfinished assistant semantics, timestamp or exact prose.")
    try PiArchiveRequire(PiArchiveContent(messages) == original, "Request conversion mutated the native projection.")
    let model = Model(id: "archive-summary", name: "Archive Summary", api: .openAICompletions,
        provider: "archive-test", baseUrl: "https://archive.invalid", reasoning: false, input: [.text],
        cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0), contextWindow: 100_000, maxTokens: 64)
    let recorder = PiArchiveSummaryRecorder()
    let bridge = PrivacyCompactionBridge()
    bridge.update(provider: {
        SessionPrivacyResolution(model: model, apiKey: PiSessionFactory.placeholderAPIKey,
            streamFn: { model, context, _ in await recorder.reply(model, context) })
    })
    let settings = SettingsManager.inMemory()
    let auth = AuthStorage(":memory:")
    let hook = PiSessionPrivacyHook.loadedHook(bridge: bridge, settingsManager: settings)
    let runner = HookRunner([hook], directory.path, restarted,
        ModelRegistry(auth, modelsStore: InMemoryCodingAgentModelsStore(), networkEnabled: false), settingsManager: settings)
    let preparation = CompactionPreparation(firstKeptEntryId: restarted.getBranch()[0].id,
        messagesToSummarize: messages, turnPrefixMessages: [], isSplitTurn: false, tokensBefore: 800,
        fileOps: FileOperations(), settings: CompactionSettings(enabled: true, reserveTokens: 40, keepRecentTokens: 60))
    let result = await runner.emit(SessionBeforeCompactEvent(preparation: preparation,
        branchEntries: restarted.getBranch(), customInstructions: nil, signal: nil)) as? SessionBeforeCompactResult
    try PiArchiveRequire(result?.cancel == false && result?.compaction != nil,
                         "Cold-restored native partial cancelled privacy compaction.")
    let requests = await recorder.requests
    try PiArchiveRequire(!requests.isEmpty && requests.contains { $0.contains("COLD-RESTORED-PARTIAL-PROSE") },
                         "Cold-restored partial prose never reached the summary transport.")
    try PiArchiveRequire(requests.allSatisfy { !$0.contains("[User]: COLD-RESTORED-PARTIAL-PROSE") }
        && requests.contains { $0.contains("[Assistant]: COLD-RESTORED-PARTIAL-PROSE") },
        "Cold-restored partial was summarized as user prose instead of assistant prose.")
    var rejected: [AgentMessage] = [
        makeHookAgentMessage(HookMessage(customType: "unknown-hook", content: .text("PRIVATE-UNKNOWN-HOOK"), display: true)),
        makeHookAgentMessage(HookMessage(customType: ConversationPartialReply.role,
            content: .blocks([.image(ImageContent(data: "PRIVATE-FORGED-PARTIAL-IMAGE", mimeType: "image/png"))]), display: true)),
        makeHookAgentMessage(HookMessage(customType: ConversationPartialReply.role, content: .text("PRIVATE-PARTIAL-METADATA"),
            display: true, details: AnyCodable(["headers": ["Authorization": "PRIVATE-PARTIAL-HEADER"]]))),
        .custom(AgentCustomMessage(role: "unknown-custom", payload: AnyCodable(["text": "PRIVATE-CUSTOM"])))
    ]
    let invalidPayloads: [[String: Any]] = [
        ["customType": ConversationPartialReply.role, "display": false, "content": "PRIVATE-HIDDEN"],
        ["customType": ConversationPartialReply.role, "display": 1, "content": "PRIVATE-NUMERIC-DISPLAY"],
        ["customType": ConversationPartialReply.role, "content": "PRIVATE-MISSING-DISPLAY"],
        ["customType": ConversationPartialReply.role, "display": true, "content": "   "],
        ["customType": ConversationPartialReply.role, "display": true, "content": "PRIVATE-EXTRA", "extra": "PRIVATE-METADATA"]
    ]
    rejected += invalidPayloads.map { .custom(AgentCustomMessage(role: "hookMessage", payload: AnyCodable($0))) }
    for message in rejected {
        if case .custom(let custom) = message {
            try PiArchiveRequire(ConversationPartialReply.modelMessage(custom) == nil,
                                 "An unsupported custom payload was promoted to assistant prose.")
        }
        try PiArchiveRequire(PiArchiveContent(ConversationRequestContext.prepare([message])) == PiArchiveContent([message]),
                             "Request hygiene rewrote an unsupported custom payload.")
        var unsafe = preparation
        unsafe.messagesToSummarize = [message]
        let result = await runner.emit(SessionBeforeCompactEvent(preparation: unsafe,
            branchEntries: [], customInstructions: nil, signal: nil)) as? SessionBeforeCompactResult
        try PiArchiveRequire(result?.cancel == true, "An unsupported hook/custom payload passed the summary whitelist.")
        try PiArchiveRequire(await recorder.requests.count == requests.count, "An unsupported custom payload reached the summary transport.")
    }
}

private func PiArchiveCheckCompactionRestart(_ directory: URL) async throws {
    let manager = SessionManager.inMemory()
    manager.appendMessage(PiArchiveUser("OLD-ORIGINAL-GOAL"))
    manager.appendMessage(PiArchiveAssistant("old response"))
    let kept = manager.appendMessage(PiArchiveUser("recent request"))
    let compactID = manager.appendCompaction("NATIVE-COMPACTION-SUMMARY", kept, 20_000,
        details: AnyCodable(["readFiles": [String](), "modifiedFiles": [String]()]))
    manager.appendMessage(PiArchiveAssistant("recent answer"))
    var conversation = AgentConversation()
    try PiConversationArchive.capture(manager, into: &conversation)
    try PiArchiveRequire(conversation.hasCompactedContext, "Capture did not derive the compaction indicator from native entries.")
    let encoded = try JSONEncoder().encode(conversation)
    let decoded = try JSONDecoder().decode(AgentConversation.self, from: encoded)
    try PiArchiveRequire(decoded.hasCompactedContext, "Decode lost the compaction indicator derived from native entries.")
    let store = ConversationStore(directory: directory)
    try await store.save(conversation)
    guard var restored = await ConversationStore(directory: directory).load(id: conversation.id) else {
        throw PiArchiveFailure(description: "Compacted history did not reload.")
    }
    try PiArchiveRequire(restored.hasCompactedContext, "Cold restart lost the native compaction indicator.")
    let restarted = SessionManager.inMemory(entries: try PiConversationArchive.entries(for: restored))
    let context = PiArchiveContent(restarted.buildSessionProjection().messages)
    try PiArchiveRequire(context.contains("NATIVE-COMPACTION-SUMMARY") && context.contains("recent request") && !context.contains("OLD-ORIGINAL-GOAL"),
                         "Restart reconstructed a model transcript from UI instead of respecting native compaction.")
    try PiArchiveRequire(restored.visibleEntries.contains { $0.text == "OLD-ORIGINAL-GOAL" }, "UI lost pre-compaction history.")
    try PiArchiveRequire(restarted.getEntries().contains { $0.id == compactID && $0.type == "compaction" }, "Compaction identity did not survive restart.")
    restarted.appendMessage(PiArchiveUser("next turn after restart"))
    try PiConversationArchive.capture(restarted, into: &restored)
    try await store.save(restored)
    let secondRestart = await ConversationStore(directory: directory).load(id: conversation.id)!
    let continued = SessionManager.inMemory(entries: try PiConversationArchive.entries(for: secondRestart))
    try PiArchiveRequire(continued.getEntries().filter { $0.type == "compaction" }.count == 1
        && PiArchiveContent(continued.buildSessionProjection().messages).contains("next turn after restart"),
        "Continuing after restart dropped or duplicated compaction.")
}

private func PiArchiveCheckFullCompactionRestart(_ directory: URL) async throws {
    let manager = SessionManager.inMemory()
    manager.appendMessage(PiArchiveUser("FULL-COMPACTION-ORIGINAL-GOAL"))
    manager.appendMessage(PiArchiveAssistant("FULL-COMPACTION-ORIGINAL-REPLY"))
    let compactID = manager.appendCompaction("FULL-COMPACTION-NATIVE-SUMMARY", nil, 20_000)
    guard case .compaction(let compact) = manager.getEntry(compactID) else {
        throw PiArchiveFailure(description: "Pi did not create the full-compaction fixture.")
    }
    try PiArchiveRequire(compact.firstKeptEntryId == compactID, "Pi's native all-summarized compaction did not use its own ID sentinel.")
    let journal = try PiConversationArchive.snapshot(manager: manager)
    let conversation = AgentConversation(piSessionJSONL: journal)
    try await ConversationStore(directory: directory).save(conversation)
    guard let restored = await ConversationStore(directory: directory).load(id: conversation.id) else {
        throw PiArchiveFailure(description: "Full-compaction native journal did not survive cold restart.")
    }
    let restarted = SessionManager.inMemory(entries: try PiConversationArchive.entries(for: restored))
    guard case .compaction(let restoredCompact) = restarted.getEntry(compactID) else {
        throw PiArchiveFailure(description: "Cold restart lost the full-compaction entry identity.")
    }
    try PiArchiveRequire(restoredCompact.firstKeptEntryId == compactID, "Cold restart changed the native full-compaction sentinel.")
    let context = PiArchiveContent(restarted.buildSessionProjection().messages)
    try PiArchiveRequire(context.contains("FULL-COMPACTION-NATIVE-SUMMARY")
        && !context.contains("FULL-COMPACTION-ORIGINAL-GOAL") && !context.contains("FULL-COMPACTION-ORIGINAL-REPLY"),
        "Cold restart lost the full-compaction summary or revived summarized model context.")
    try PiArchiveRequire(restored.hasCompactedContext
        && restored.visibleEntries.contains { $0.text == "FULL-COMPACTION-ORIGINAL-GOAL" },
        "Full-compaction cold restart lost the UI compaction indicator or original history.")
    // Only the exact self-ID sentinel is allowed in addition to prior IDs.
    let dangling = try PiArchiveMutating(journal) { $0[$0.count - 1]["firstKeptEntryId"] = "missing-compaction-target" }
    do { _ = try PiConversationArchive.validatedEntries(dangling); throw PiArchiveFailure(description: "Full-compaction support admitted a dangling kept-entry reference.") }
    catch ConversationStoreError.corruptHistory { }
}

private func PiArchiveCheckTreeAndEdits() throws {
    let manager = SessionManager.inMemory()
    let root = manager.appendMessage(PiArchiveUser("root goal"))
    let discardedBranch = manager.appendMessage(PiArchiveAssistant("other branch"))
    try manager.branch(root)
    let current = manager.appendMessage(PiArchiveAssistant("failed attempt", reason: .error))
    try manager.appendContextEdit(current, nil)
    let currentLeaf = manager.getLeafId()
    let journal = try PiConversationArchive.snapshot(manager: manager)
    let restored = SessionManager.inMemory(entries: try PiConversationArchive.validatedEntries(journal))
    try PiArchiveRequire(!restored.getEntries().contains { $0.id == discardedBranch }, "Single-branch archive unexpectedly retained an inactive fork.")
    try PiArchiveRequire(restored.getLeafId() == currentLeaf && restored.getBranch().map(\.id) == manager.getBranch().map(\.id), "Active branch or parent identity changed.")
    try PiArchiveRequire(PiConversationArchive.presentationMessages(manager: restored).count == 1, "Context-edited failed attempt reappeared in UI.")
    // A preserved partial remains visible despite the failed attempt's model
    // context edit; the native edit itself still survives the journal.
    let transformed = try PiConversationArchive.snapshot(manager: manager, presentationTransform: { message in
        guard case .assistant(let assistant) = message, assistant.stopReason == .error,
              let partial = ConversationPartialReply.message(text: "actual failed-attempt partial", basedOn: assistant) else { return message }
        return .custom(partial)
    })
    let withPartial = SessionManager.inMemory(entries: try PiConversationArchive.validatedEntries(transformed))
    var presentation = AgentConversation()
    try PiConversationArchive.capture(withPartial, into: &presentation)
    try PiArchiveRequire(presentation.visibleEntries.last?.text == "actual failed-attempt partial",
                         "Context-edit suppression hid a preserved partial from UI.")
}

private func PiArchiveCheckPrivacy() throws {
    let manager = SessionManager.inMemory()
    manager.appendMessage(.user(UserMessage(content: .blocks([
        .text(TextContent(text: "keep this user prose")), .image(ImageContent(data: "SECRET-USER-IMAGE", mimeType: "image/png"))
    ]), timestamp: 1_000)))
    let arguments = ToolCall(id: "private-device", name: "device_act", arguments: ["text": AnyCodable("SECRET-RAW-DEVICE-ARGS")], argumentsError: "SECRET-ARGUMENTS-ERROR")
    manager.appendMessage(PiArchiveAssistant("call", calls: [arguments], reason: .toolUse))
    let resultID = manager.appendMessage(.toolResult(ToolResultMessage(
        toolCallId: arguments.id, toolName: arguments.name,
        content: [.text(TextContent(text: "SECRET-DEVICE-TREE")), .image(ImageContent(data: "SECRET-DEVICE-IMAGE", mimeType: "image/png"))],
        details: AnyCodable(["headers": ["Authorization": "SECRET-DETAIL-HEADERS"]]), isError: false, timestamp: 2_000
    )))
    try manager.appendContextEdit(resultID, .blocks([
        .text(TextContent(text: "SECRET-EDITED-DEVICE-TREE")), .image(ImageContent(data: "SECRET-EDITED-IMAGE", mimeType: "image/png"))
    ]))
    let ordinary = ToolCall(id: "ordinary", name: "lookup", arguments: [
        "z": AnyCodable(2), "a": AnyCodable(1), "headers": AnyCodable(["Authorization": "SECRET-ORDINARY-HEADERS"])
    ], argumentsJSON: .object([("z", .number("2")), ("a", .number("1")), ("headers", .object([("Authorization", .string("SECRET-ORDINARY-HEADERS"))]))]))
    let ordinaryID = manager.appendMessage(PiArchiveAssistant("lookup", calls: [ordinary], reason: .toolUse))
    manager.appendMessage(PiArchiveResult("ordinary"))
    let journal = try PiConversationArchive.snapshot(manager: manager)
    for secret in ["SECRET-USER-IMAGE", "SECRET-RAW-DEVICE-ARGS", "SECRET-ARGUMENTS-ERROR", "SECRET-DEVICE-TREE", "SECRET-DEVICE-IMAGE",
                   "SECRET-DETAIL-HEADERS", "SECRET-EDITED-DEVICE-TREE", "SECRET-EDITED-IMAGE", "SECRET-ORDINARY-HEADERS"] {
        try PiArchiveRequire(!journal.contains(secret), "Journal leaked \(secret).")
    }
    try PiArchiveRequire(journal.contains("keep this user prose") && journal.contains("设备结果已省略"), "Privacy filter lost safe prose or omission instructions.")
    let restored = SessionManager.inMemory(entries: try PiConversationArchive.validatedEntries(journal))
    guard case .message(let item) = restored.getEntry(ordinaryID), case .assistant(let assistant) = item.message,
          case .toolCall(let call) = assistant.content.last else { throw PiArchiveFailure(description: "Ordinary ordered tool call lost its shape.") }
    try PiArchiveRequire(Array((call.argumentsJSON?.objectEntries?.map(\.0) ?? []).prefix(2)) == ["z", "a"], "Native archive reordered tool arguments.")
    try PiArchiveRequire(PiArchiveContent(manager.buildSessionProjection().messages).contains("SECRET-RAW-DEVICE-ARGS"), "Snapshot mutated live native history.")
}

private func PiArchiveCheckCorruption(_ root: URL) async throws {
    let manager = SessionManager.inMemory()
    manager.appendMessage(PiArchiveUser("valid original"))
    manager.appendMessage(PiArchiveAssistant("valid reply"))
    let valid = try PiConversationArchive.snapshot(manager: manager)
    var variants: [(String, String)] = [("bad-line", valid + "{torn\n"), ("blank-line", valid + "\n")]
    variants.append(("unknown-record", try PiArchiveMutating(valid) { $0[1]["type"] = "future-entry" }))
    variants.append(("missing-message", try PiArchiveMutating(valid) { $0[1].removeValue(forKey: "message") }))
    variants.append(("bad-block", try PiArchiveMutating(valid) { $0[1]["message"] = ["role": "user", "timestamp": 1, "content": [["type": "text"]]] }))
    variants.append(("duplicate-id", try PiArchiveMutating(valid) { $0[2]["id"] = $0[1]["id"] }))
    variants.append(("missing-parent", try PiArchiveMutating(valid) { $0[2]["parentId"] = "not-in-tree" }))
    variants.append(("parent-cycle", try PiArchiveMutating(valid) { $0[1]["parentId"] = $0[2]["id"] }))
    variants.append(("boolean-version", try PiArchiveMutating(valid) { $0[0]["version"] = true }))
    variants.append(("future-version", try PiArchiveMutating(valid) { $0[0]["version"] = 999 }))
    variants.append(("header-metadata", try PiArchiveMutating(valid) { $0[0]["metadata"] = ["headers": ["Authorization": "do not drop silently"]] }))
    variants.append(("duplicate-header", valid + valid.split(separator: "\n")[0] + "\n"))
    variants.append(("custom-payload", try PiArchiveMutating(valid) {
        $0[1].removeValue(forKey: "message"); $0[1]["type"] = "custom_message"
        $0[1]["customType"] = "unknown-hook"; $0[1]["display"] = true; $0[1]["content"] = "unknown private payload"
    }))
    variants.append(("duplicate-key", valid.replacingOccurrences(of: "\"type\":\"session\"", with: "\"type\":\"session\",\"type\":\"session\"")))
    // The serialized header may use spaces only after future codec changes;
    // assert this fixture really includes a duplicate rather than passing vacuously.
    try PiArchiveRequire(variants.last!.1 != valid, "Duplicate-key corruption fixture was not applied.")
    for (name, invalid) in variants {
        do {
            _ = try PiConversationArchive.validatedEntries(invalid)
            throw PiArchiveFailure(description: "Strict parser accepted \(name).")
        } catch is ConversationStoreError { }
        let directory = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let record = AgentConversation(piSessionJSONL: valid)
        var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as! [String: Any]
        object["piSessionJSONL"] = invalid
        let original = try JSONSerialization.data(withJSONObject: ["schemaVersion": 2, "conversations": [object]])
        let file = directory.appendingPathComponent("conversations.json")
        try original.write(to: file)
        let store = ConversationStore(directory: directory)
        try PiArchiveRequire(await store.requiresExplicitClear, "Corrupt native history was not protected: \(name).")
        do { try await store.save(AgentConversation()); throw PiArchiveFailure(description: "Protected journal was overwritten: \(name).") }
        catch ConversationStoreError.historyRequiresExplicitClear { }
        do { try await store.delete(id: record.id); throw PiArchiveFailure(description: "Delete bypassed corrupt-journal protection: \(name).") }
        catch ConversationStoreError.historyRequiresExplicitClear { }
        try PiArchiveRequire(try Data(contentsOf: file) == original, "Protected native bytes changed: \(name).")
        try await store.deleteAll()
        try PiArchiveRequire(!(await store.requiresExplicitClear), "Explicit clear did not unblock native history: \(name).")
    }
    let badDetails = try PiArchiveMutating(valid) {
        $0[2].removeValue(forKey: "message"); $0[2]["type"] = "compaction"
        $0[2]["summary"] = "summary"; $0[2]["firstKeptEntryId"] = $0[1]["id"]; $0[2]["tokensBefore"] = 30
        $0[2]["details"] = ["rawToolArguments": "must be rejected"]
    }
    do { _ = try PiConversationArchive.filtered(badDetails); throw PiArchiveFailure(description: "Unexpected compaction metadata passed persistence.") }
    catch ConversationStoreError.corruptHistory { }
}

private func PiArchiveCheckConcurrentSnapshots() async throws {
    // Deterministically append during the snapshot transform. Capture must
    // project the same frozen branch even after the live manager has advanced.
    let live = SessionManager.inMemory()
    live.appendMessage(PiArchiveUser("frozen original"))
    var captured = AgentConversation()
    try PiConversationArchive.capture(live, into: &captured, transform: { message in
        live.appendMessage(PiArchiveUser("appended during capture"))
        return message
    })
    let restored = SessionManager.inMemory(entries: try PiConversationArchive.entries(for: captured))
    try PiArchiveRequire(captured.messages.count == 1 && live.getBranch().count > 1
        && PiArchiveContent(captured.messages) == PiArchiveContent(PiConversationArchive.presentationMessages(manager: restored)),
        "Capture mixed journal and presentation from different live versions.")

    // Keep each branch small so 1,000 actual append/snapshot races do not turn
    // into a quadratic stress check over an ever-growing transcript.
    for iteration in 0..<1_000 {
        let manager = SessionManager.inMemory()
        manager.appendMessage(PiArchiveUser("seed \(iteration)"))
        let writer = Task.detached {
            for index in 0..<8 {
                manager.appendMessage(PiArchiveUser("concurrent \(iteration)-\(index)"))
                await Task.yield()
            }
        }
        do {
            _ = try PiConversationArchive.validatedEntries(PiConversationArchive.snapshot(manager: manager))
            var conversation = AgentConversation()
            try PiConversationArchive.capture(manager, into: &conversation)
            let journalManager = SessionManager.inMemory(entries: try PiConversationArchive.entries(for: conversation))
            try PiArchiveRequire(PiArchiveContent(conversation.messages)
                == PiArchiveContent(PiConversationArchive.presentationMessages(manager: journalManager)),
                "Concurrent capture mismatched journal/UI at iteration \(iteration).")
        } catch {
            await writer.value
            throw error
        }
        await writer.value
        try PiArchiveRequire(manager.getBranch().count == 9, "Concurrent append fixture did not finish.")
    }
}

private func PiArchiveCheckAtomicCommit(_ directory: URL) async throws {
    let manager = SessionManager.inMemory()
    manager.appendMessage(PiArchiveUser("committed original"))
    var record = AgentConversation()
    try PiConversationArchive.capture(manager, into: &record)
    let store = ConversationStore(directory: directory)
    try await store.save(record)
    let original = record.piSessionJSONL
    let file = directory.appendingPathComponent("conversations.json")
    let backup = directory.appendingPathComponent("original.json")
    try FileManager.default.moveItem(at: file, to: backup)
    try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
    manager.appendMessage(PiArchiveUser("must commit together"))
    try PiConversationArchive.capture(manager, into: &record)
    record.status = .running
    do { try await store.save(record); throw PiArchiveFailure(description: "Atomic index obstruction did not fail save.") }
    catch ConversationStoreError.persistenceFailed { }
    let unchanged = await store.load(id: record.id)
    try PiArchiveRequire(unchanged?.piSessionJSONL == original && unchanged?.status == .ready && unchanged?.messages.count == 1,
                         "Failed journal commit changed memory, status or presentation.")
    let cold = await ConversationStore(directory: URL(fileURLWithPath: backup.deletingLastPathComponent().path)).requiresExplicitClear
    try PiArchiveRequire(cold, "Directory obstruction did not protect unreadable history.")
    try FileManager.default.removeItem(at: file)
    try FileManager.default.moveItem(at: backup, to: file)
    let restarted = await ConversationStore(directory: directory).load(id: record.id)
    try PiArchiveRequire(restarted?.piSessionJSONL == original && restarted?.messages.count == 1, "Failed save replaced the last committed native journal.")
    try await store.save(record)
    try PiArchiveRequire(await store.persistenceError == nil, "Successful atomic retry did not clear persistence error.")
}
