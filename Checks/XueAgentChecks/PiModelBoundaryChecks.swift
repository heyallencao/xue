import Foundation
import PiSwiftAI
import PiSwiftCodingAgent
import XueAgent
import XueCore

/// Exercises the host boundary through public controller APIs and actual Pi
/// providers/session recovery. The transport supplies bytes, never Pi messages.
@MainActor
func runPiModelBoundaryChecks() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("xue-pi-boundary-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    try await PiBoundaryCheckQuota(root.appendingPathComponent("quota"))
    try await PiBoundaryCheckUnknownBodies(root.appendingPathComponent("unknown"))
    try await PiBoundaryCheckBodyCap(root.appendingPathComponent("cap"))
    try await PiBoundaryCheckBodyCancellation(root.appendingPathComponent("cancellation"))
    try await PiBoundaryCheckOverflowRecovery(root.appendingPathComponent("overflow"))
    try await PiBoundaryCheckLengthUsage(root.appendingPathComponent("usage"))
    print("Pi model boundary checks passed (structured HTTP/SSE categories, privacy, bounded body cancellation, overflow recovery and actual streaming usage).")
}

private let PiBoundaryKey = "boundary-private-credential-fixture"
private let PiBoundarySecret = "boundary-private-upstream-message-and-header"
private let PiBoundarySummary = "BOUNDARY-SUMMARY: Earlier history was summarized."
private let PiBoundaryHistory = "old-history " + String(repeating: "old context ", count: 1_000)

private func PiBoundaryRequire(_ condition: Bool, _ message: String) throws {
    guard condition else { throw CheckFailure(message: message) }
}

private func PiBoundaryConfiguration(_ serviceProtocol: ModelServiceProtocol = .openAICompletions) -> ModelServiceConfiguration {
    let path: String
    switch serviceProtocol {
    case .openAICompletions: path = "chat/completions"
    case .openAIResponses: path = "responses"
    case .anthropicMessages: path = "messages"
    }
    return ModelServiceConfiguration(
        endpointURL: URL(string: "https://boundary.invalid/v1/\(path)")!,
        modelIdentifier: "boundary-model", serviceProtocol: serviceProtocol
    )
}

private struct PiBoundaryCredentials: ModelCredentialProvider {
    let endpoint: URL
    func currentCredential(for endpointURL: URL) async -> String? {
        endpointURL == endpoint ? PiBoundaryKey : nil
    }
}

private actor PiBoundaryTransport: ModelHTTPTransport {
    typealias Handler = @Sendable (URLRequest, Int) async throws -> (AsyncThrowingStream<Data, Error>, HTTPURLResponse)
    let handler: Handler
    private(set) var requests: [URLRequest] = []
    private(set) var bufferedCalls = 0
    init(_ handler: @escaping Handler) { self.handler = handler }
    func bytes(for request: URLRequest) async throws -> (AsyncThrowingStream<Data, Error>, HTTPURLResponse) {
        requests.append(request)
        return try await handler(request, requests.count)
    }
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        bufferedCalls += 1
        throw CheckFailure(message: "Pi boundary used the buffered transport instead of its one stream")
    }
}

private final class PiBoundaryOpenBody: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncThrowingStream<Data, Error>.Continuation?
    private var cancelled = false
    var isOpen: Bool { lock.withLock { continuation != nil } }
    var wasCancelled: Bool { lock.withLock { cancelled } }
    func open(prefix: Data = Data()) -> AsyncThrowingStream<Data, Error> {
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        lock.withLock { self.continuation = continuation }
        continuation.onTermination = { [weak self] termination in
            if case .cancelled = termination { self?.markCancelled() }
        }
        if !prefix.isEmpty { continuation.yield(prefix) }
        return stream
    }
    func finish() { lock.withLock { continuation }?.finish() }
    private func markCancelled() { lock.withLock { cancelled = true } }
}

private func PiBoundaryChunks(_ data: Data) -> AsyncThrowingStream<Data, Error> {
    AsyncThrowingStream { continuation in
        // Split JSON strings, UTF-8 and SSE delimiters independently of events.
        for offset in stride(from: 0, to: data.count, by: 173) {
            continuation.yield(data.subdata(in: offset..<min(offset + 173, data.count)))
        }
        continuation.finish()
    }
}

private func PiBoundaryResponse(
    _ request: URLRequest, status: Int = 200, body: AsyncThrowingStream<Data, Error>
) throws -> (AsyncThrowingStream<Data, Error>, HTTPURLResponse) {
    guard let url = request.url,
          let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: [
            "Content-Type": status == 200 ? "text/event-stream" : "application/json",
            "X-Private-Upstream": PiBoundarySecret
          ]) else { throw CheckFailure(message: "boundary transport received an incomplete endpoint") }
    return (body, response)
}

private func PiBoundaryJSON(_ object: [String: Any]) throws -> Data {
    try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
}

private func PiBoundarySSE(_ object: [String: Any]) throws -> Data {
    Data("data: ".utf8) + (try PiBoundaryJSON(object)) + Data("\n\n".utf8)
}

private func PiBoundaryReply(
    _ text: String, reason: String = "stop", output: Int? = 100, input: Int = 100
) throws -> Data {
    var result = try PiBoundarySSE([
        "id": "boundary-response", "object": "chat.completion.chunk", "created": 1, "model": "boundary-model",
        "choices": [["index": 0, "delta": ["role": "assistant", "content": text], "finish_reason": NSNull()]]
    ])
    result += try PiBoundarySSE([
        "id": "boundary-response", "object": "chat.completion.chunk", "created": 1, "model": "boundary-model",
        "choices": [["index": 0, "delta": [String: String](), "finish_reason": reason]]
    ])
    if let output {
        // OpenAI sends this after finish_reason, with an empty choices array.
        result += try PiBoundarySSE([
            "id": "boundary-response", "object": "chat.completion.chunk", "created": 1, "model": "boundary-model",
            "choices": [], "usage": ["prompt_tokens": input, "completion_tokens": output, "total_tokens": input + output]
        ])
    }
    return result + Data("data: [DONE]\n\n".utf8)
}

private func PiBoundaryPayload(_ request: URLRequest) throws -> [String: Any] {
    guard let data = request.httpBody,
          let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw CheckFailure(message: "Pi boundary received no JSON request")
    }
    return object
}

private func PiBoundaryIsSummary(_ request: URLRequest) throws -> Bool {
    guard let messages = try PiBoundaryPayload(request)["messages"] as? [[String: Any]] else { return false }
    return messages.contains { message in
        let content: String
        if let text = message["content"] as? String { content = text }
        else {
            content = (message["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
        }
        return content.contains("context summarization assistant") || content.contains("<conversation>") || content.contains("# Instructions")
    }
}

@MainActor
private func PiBoundaryWait(_ message: String, seconds: Int = 10, _ condition: @MainActor () async -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
    while !(await condition()) {
        guard ContinuousClock.now < deadline else { throw CheckFailure(message: message) }
        try await Task.sleep(for: .milliseconds(10))
    }
}

@MainActor
private func PiBoundaryIdle(_ controller: AgentConversationController) async throws {
    do {
        try await PiBoundaryWait("Pi boundary controller did not finish") { !controller.isRunning }
    } catch {
        controller.stop()
        throw error
    }
    await controller.waitForIdle()
}

@MainActor
private func PiBoundaryPrivate(_ controller: AgentConversationController, directory: URL) throws {
    let transcript = controller.conversation.messages.compactMap(\.asMessage)
        .map { messageToOrderedJSON($0).serialized() }.joined(separator: "\n")
    let journal = controller.conversation.piSessionJSONL ?? ""
    let disk = String(decoding: try Data(contentsOf: directory.appendingPathComponent("conversations.json")), as: UTF8.self)
    let visible = controller.conversation.visibleEntries.map(\.text).joined(separator: "\n")
    let surfaces = [transcript, journal, disk, visible, controller.statusMessage ?? "", controller.streamingText]
    try PiBoundaryRequire(surfaces.allSatisfy { !$0.contains(PiBoundaryKey) && !$0.contains(PiBoundarySecret) },
                          "upstream message/header or credential escaped the Pi boundary")
}

@MainActor
private func PiBoundaryCheckQuota(_ directory: URL) async throws {
    let cases: [(String, ModelServiceProtocol, Int, [String: Any])] = [
        ("http-openai", .openAICompletions, 429, ["error": ["code": "insufficient_quota", "message": PiBoundarySecret]]),
        ("http-responses", .openAIResponses, 429, ["type": "error", "code": "insufficient_quota", "message": PiBoundarySecret]),
        ("http-anthropic", .anthropicMessages, 429, ["type": "error", "error": ["type": "billing_error", "message": PiBoundarySecret]]),
        ("sse-openai", .openAICompletions, 200, ["error": ["code": "insufficient_quota", "message": PiBoundarySecret]]),
        ("sse-responses", .openAIResponses, 200, ["type": "error", "code": "insufficient_quota", "message": PiBoundarySecret]),
        ("sse-response-failed", .openAIResponses, 200, ["type": "response.failed", "response": ["error": ["code": "usage_limit_exceeded", "message": PiBoundarySecret]]]),
        ("sse-anthropic", .anthropicMessages, 200, ["type": "error", "error": ["type": "billing_error", "message": PiBoundarySecret]])
    ]
    for (name, serviceProtocol, status, object) in cases {
        let configuration = PiBoundaryConfiguration(serviceProtocol)
        let payload = status == 200 ? try PiBoundarySSE(object) : try PiBoundaryJSON(object)
        let transport = PiBoundaryTransport { request, _ in
            try PiBoundaryResponse(request, status: status, body: PiBoundaryChunks(payload))
        }
        let location = directory.appendingPathComponent(name)
        let controller = AgentConversationController(
            store: ConversationStore(directory: location), credentialProvider: PiBoundaryCredentials(endpoint: configuration.endpointURL),
            transport: transport
        )
        try PiBoundaryRequire(controller.submit("Classify the provider quota error.", configuration: configuration), "quota submission refused")
        try await PiBoundaryIdle(controller)
        try PiBoundaryRequire(controller.conversation.status == .failed && controller.statusMessage == AgentServiceError.response(.quotaExceeded).errorDescription,
                              "\(name) lost its fixed quota category")
        try PiBoundaryRequire(await transport.requests.count == 1 && controller.lastRunBudget?.modelCalls == 1,
                              "\(name) incorrectly retried a terminal quota error")
        try PiBoundaryRequire(await transport.bufferedCalls == 0, "quota response was read through buffered transport")
        try PiBoundaryPrivate(controller, directory: location)
    }
}

@MainActor
private func PiBoundaryCheckUnknownBodies(_ directory: URL) async throws {
    let bodies = [
        Data("not-json \(PiBoundarySecret)".utf8),
        try PiBoundaryJSON(["error": ["code": "unknown_error", "message": "insufficient_quota context_length_exceeded \(PiBoundarySecret)"]]),
        try PiBoundaryJSON(["error": ["code": "prefix_context_length_exceeded_suffix", "type": "prefix_insufficient_quota_suffix", "message": PiBoundarySecret]])
    ]
    let configuration = PiBoundaryConfiguration()
    for (index, body) in bodies.enumerated() {
        let transport = PiBoundaryTransport { request, _ in
            try PiBoundaryResponse(request, status: 401, body: PiBoundaryChunks(body))
        }
        let location = directory.appendingPathComponent("body-\(index)")
        let controller = AgentConversationController(
            store: ConversationStore(directory: location), credentialProvider: PiBoundaryCredentials(endpoint: configuration.endpointURL), transport: transport
        )
        controller.submit("Keep unknown HTTP errors fixed and private.", configuration: configuration)
        try await PiBoundaryIdle(controller)
        try PiBoundaryRequire(controller.statusMessage == AgentServiceError.http(401).errorDescription && controller.conversation.status == .failed,
                              "unknown code or upstream message changed the HTTP category")
        try PiBoundaryRequire(await transport.requests.count == 1, "unknown 401 was retried")
        try PiBoundaryPrivate(controller, directory: location)
    }
    // Unknown errors must retain Pi's existing retry policy for HTTP 429.
    let body = try PiBoundaryJSON(["error": ["code": "unknown_error", "message": PiBoundarySecret]])
    let transport = PiBoundaryTransport { request, _ in
        try PiBoundaryResponse(request, status: 429, body: PiBoundaryChunks(body))
    }
    let location = directory.appendingPathComponent("retryable-429")
    let controller = AgentConversationController(
        store: ConversationStore(directory: location), credentialProvider: PiBoundaryCredentials(endpoint: configuration.endpointURL), transport: transport
    )
    controller.submit("Unknown 429 keeps its original retry policy.", configuration: configuration)
    try await PiBoundaryIdle(controller)
    try PiBoundaryRequire(await transport.requests.count == 3 && controller.statusMessage == AgentServiceError.http(429).errorDescription,
                          "unknown HTTP 429 did not retain the existing shared retry window")
    try PiBoundaryPrivate(controller, directory: location)
}

@MainActor
private func PiBoundaryCheckBodyCap(_ directory: URL) async throws {
    let configuration = PiBoundaryConfiguration()
    // A complete JSON error has an allowlisted code near the start, but exceeds
    // the cap and never closes the network stream. No prefix classification.
    let oversized = try PiBoundaryJSON(["error": ["code": "insufficient_quota", "message": PiBoundarySecret + String(repeating: "x", count: 32_768)]])
    let open = PiBoundaryOpenBody()
    defer { open.finish() }
    let transport = PiBoundaryTransport { request, _ in
        try PiBoundaryResponse(request, status: 401, body: open.open(prefix: oversized))
    }
    let controller = AgentConversationController(
        store: ConversationStore(directory: directory), credentialProvider: PiBoundaryCredentials(endpoint: configuration.endpointURL), transport: transport,
        limits: AgentLimits(stallTimeout: 60)
    )
    controller.submit("Bound the error body even if the provider never finishes.", configuration: configuration)
    try await PiBoundaryIdle(controller)
    try PiBoundaryRequire(open.wasCancelled, "the capped body left its network stream alive")
    try PiBoundaryRequire(controller.statusMessage == AgentServiceError.http(401).errorDescription && controller.lastRunBudget?.modelCalls == 1,
                          "oversized error body was classified from a prefix or retried")
    try PiBoundaryPrivate(controller, directory: directory)
}

@MainActor
private func PiBoundaryCheckBodyCancellation(_ directory: URL) async throws {
    let configuration = PiBoundaryConfiguration()
    for stopExplicitly in [true, false] {
        let open = PiBoundaryOpenBody()
        defer { open.finish() }
        let location = directory.appendingPathComponent(stopExplicitly ? "stop" : "deadline")
        let transport = PiBoundaryTransport { request, _ in
            try PiBoundaryResponse(request, status: 401, body: open.open())
        }
        let controller = AgentConversationController(
            store: ConversationStore(directory: location), credentialProvider: PiBoundaryCredentials(endpoint: configuration.endpointURL), transport: transport,
            limits: AgentLimits(maxDuration: stopExplicitly ? 60 : 1, stallTimeout: 60)
        )
        controller.submit("Cancel an error body that never emits or finishes.", configuration: configuration)
        try await PiBoundaryWait("hanging error body never opened") { open.isOpen }
        if stopExplicitly { controller.stop() }
        try await PiBoundaryIdle(controller)
        try PiBoundaryRequire(open.wasCancelled, "stop/run deadline did not cancel the error-body iterator")
        try PiBoundaryRequire(await transport.requests.count == 1, "cancelled error body caused another provider call")
        if stopExplicitly {
            try PiBoundaryRequire(controller.conversation.status == .stopped, "explicit stop during error inspection was reported as an HTTP failure")
        } else {
            try PiBoundaryRequire(controller.conversation.status == .failed && controller.statusMessage?.contains("预算已耗尽") == true,
                                  "error body outlived the inherited run deadline")
        }
        try PiBoundaryPrivate(controller, directory: location)
    }
}

@MainActor
private func PiBoundarySeed(_ controller: AgentConversationController, configuration: ModelServiceConfiguration) async throws {
    for index in 1...3 {
        try PiBoundaryRequire(controller.submit("BOUNDARY-SEED-\(index)", configuration: configuration), "seed submission refused")
        try await PiBoundaryIdle(controller)
        try PiBoundaryRequire(controller.conversation.status == .ready, "history seed failed before the boundary check")
    }
    try PiBoundaryRequire(!controller.conversation.hasCompactedContext, "history fixture compacted before the tested overflow")
}

@MainActor
private func PiBoundaryCheckOverflowRecovery(_ directory: URL) async throws {
    let configuration = PiBoundaryConfiguration()
    let body = try PiBoundaryJSON(["error": ["code": "context_length_exceeded", "type": "invalid_request_error", "message": PiBoundarySecret]])
    let transport = PiBoundaryTransport { request, index in
        if try PiBoundaryIsSummary(request) {
            return try PiBoundaryResponse(request, body: PiBoundaryChunks(PiBoundaryReply(PiBoundarySummary)))
        }
        if index <= 3 { return try PiBoundaryResponse(request, body: PiBoundaryChunks(PiBoundaryReply(PiBoundaryHistory))) }
        if index == 4 { return try PiBoundaryResponse(request, status: 400, body: PiBoundaryChunks(body)) }
        return try PiBoundaryResponse(request, body: PiBoundaryChunks(PiBoundaryReply("Recovered after structured context overflow.")))
    }
    let controller = AgentConversationController(
        store: ConversationStore(directory: directory), credentialProvider: PiBoundaryCredentials(endpoint: configuration.endpointURL), transport: transport,
        limits: AgentLimits(contextWindow: 16_384, outputReserve: 1_024)
    )
    try await PiBoundarySeed(controller, configuration: configuration)
    controller.submit("BOUNDARY-OVERFLOW: continue after compacting old history.", configuration: configuration)
    try await PiBoundaryIdle(controller)
    let requests = await transport.requests
    let summaries = try requests.dropFirst(4).filter { try PiBoundaryIsSummary($0) }
    try PiBoundaryRequire(!summaries.isEmpty && controller.conversation.hasCompactedContext,
                          "HTTP 400 context_length_exceeded never triggered Pi's actual compaction")
    try PiBoundaryRequire(controller.conversation.status == .ready && controller.statusMessage == nil && controller.conversation.visibleEntries.last?.text == "Recovered after structured context overflow.",
                          "Pi did not retry the structured overflow successfully after compaction")
    guard let finalRequest = requests.last else { throw CheckFailure(message: "overflow recovery made no requests") }
    let finalBody = String(decoding: finalRequest.httpBody ?? Data(), as: UTF8.self)
    try PiBoundaryRequire(finalBody.contains(PiBoundarySummary) && finalBody.contains("BOUNDARY-OVERFLOW") && !finalBody.contains(PiBoundarySecret),
                          "recovered provider request did not use Pi's committed summary and current input")
    let entries = parseSessionEntries(controller.conversation.piSessionJSONL ?? "").compactMap { line -> SessionEntry? in
        if case .entry(let entry) = line { return entry }; return nil
    }
    try PiBoundaryRequire(entries.contains { if case .compaction(let entry) = $0 { return entry.summary.contains(PiBoundarySummary) }; return false },
                          "structured overflow recovery did not persist a real Pi compaction entry")
    try PiBoundaryPrivate(controller, directory: directory)
}

@MainActor
private func PiBoundaryCheckLengthUsage(_ directory: URL) async throws {
    let configuration = PiBoundaryConfiguration()
    let transport = PiBoundaryTransport { request, index in
        if try PiBoundaryIsSummary(request) {
            return try PiBoundaryResponse(request, body: PiBoundaryChunks(PiBoundaryReply(PiBoundarySummary)))
        }
        if index <= 3 { return try PiBoundaryResponse(request, body: PiBoundaryChunks(PiBoundaryReply(PiBoundaryHistory))) }
        let payload = try PiBoundaryPayload(request)
        let includeUsage = (payload["stream_options"] as? [String: Any])?["include_usage"] as? Bool == true
        // Match a real provider: usage only appears when it was requested.
        return try PiBoundaryResponse(request, body: PiBoundaryChunks(PiBoundaryReply(
            "The reply reached its configured output budget.", reason: "length", output: includeUsage ? 1_024 : nil, input: 37
        )))
    }
    let controller = AgentConversationController(
        store: ConversationStore(directory: directory), credentialProvider: PiBoundaryCredentials(endpoint: configuration.endpointURL), transport: transport,
        limits: AgentLimits(contextWindow: 16_384, outputReserve: 1_024)
    )
    try await PiBoundarySeed(controller, configuration: configuration)
    controller.submit("BOUNDARY-LENGTH: use the full configured output budget.", configuration: configuration)
    try await PiBoundaryIdle(controller)
    let requests = await transport.requests
    try PiBoundaryRequire(requests.count == 4 && controller.lastRunBudget?.modelCalls == 1,
                          "a genuine output-limit stop made an unnecessary summary/model retry")
    for request in requests {
        let payload = try PiBoundaryPayload(request)
        try PiBoundaryRequire((payload["stream_options"] as? [String: Any])?["include_usage"] as? Bool == true,
                              "Completions request omitted official stream_options.include_usage")
    }
    try PiBoundaryRequire(controller.conversation.status == .failed && controller.statusMessage == AgentServiceError.outputTruncated.errorDescription,
                          "a genuine length stop lost its fixed truncated-output state")
    let assistants = controller.conversation.messages.compactMap(\.asMessage).compactMap { message -> AssistantMessage? in
        if case .assistant(let assistant) = message { return assistant }; return nil
    }
    try PiBoundaryRequire(assistants.last?.usage.output == 1_024 && assistants.last?.usage.input == 37 && assistants.last?.stopReason == .length,
                          "actual streamed provider usage was lost or fabricated at the host boundary")
    try PiBoundaryRequire(!controller.conversation.hasCompactedContext, "a full-budget length stop compacted old history unnecessarily")
    try PiBoundaryPrivate(controller, directory: directory)
}
