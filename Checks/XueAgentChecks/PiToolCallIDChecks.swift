import Foundation
import PiSwiftAI
import PiSwiftAgent
import PiSwiftCodingAgent
import XueAgent

/// Exercise the pinned providers' real HTTP encoders with a local recording
/// stub. A 400 response ends the turn after serialization; no service is called.
func runPiToolCallIDChecks() async throws {
    for provider in ["xue", "openai"] {
        let model = ToolIDModel(api: .openAIResponses, provider: provider)
        let otherModel = ToolIDModel(api: .openAIResponses, provider: provider, id: "earlier-model")
        let otherAPI = ToolIDModel(api: .openAICompletions, provider: provider)
        let otherProvider = ToolIDModel(api: .anthropicMessages, provider: "anthropic")
        let longCall = "call_" + String(repeating: "a", count: 59)
        let longItem = "fc_" + String(repeating: "b", count: 61)
        let reservedLong = String(longCall.prefix(59)) + "_xue1|" + String(longItem.prefix(59)) + "_xue1"
        let rounds = [
            ToolIDRound("call_a|fc_a", model),
            ToolIDRound("call_a|fc_a", model),
            ToolIDRound("call_a_xue1|fc_a_xue1", model),
            ToolIDRound("call_a|fc_a", otherModel),
            ToolIDRound("call_a_fc_a", otherAPI),
            ToolIDRound("call_a_fc_a_xue1", model),
            ToolIDRound("\(longCall)|\(longItem)", model),
            ToolIDRound("\(longCall)|\(longItem)", model),
            ToolIDRound(reservedLong, model),
            ToolIDRound("call_c|fc_a", model),
            ToolIDRound("call_a|fc_other", model),
            ToolIDRound("call_a|fc_a", otherProvider),
            ToolIDRound("call_a_fc_a", otherProvider)
        ]
        let wire = try await ToolIDWire(model: model, rounds: rounds)
        try ToolIDRequireUnique(wire, count: rounds.count)
        try require(wire.calls[0] == "call_a" && wire.items[0] == "fc_a", "native Responses composite ID was not preserved")
        try require(wire.calls[2] == "call_a_xue1" && wire.items[1] == "fc_a_xue2", "Responses alias collided with a later original suffix")
        try require(wire.calls[1] == "call_a_xue2", "Responses duplicate did not skip the reserved suffix")
        try require(wire.calls.allSatisfy { $0.count <= 64 } && wire.items.allSatisfy { $0.count <= 64 },
                    "Responses alias exceeded the per-part 64-character limit")
        try require(wire.items.contains(longItem), "native 64-character Responses item ID was lost")
        if provider == "xue" {
            try require(wire.calls[3] == "call_a_fc_a" && wire.calls[4] == "call_a_fc_a_xue2",
                        "xue cross-model/API normalization merged composite and flattened IDs")
        }
    }

    for api in [Api.openAICompletions, .anthropicMessages] {
        let model = ToolIDModel(api: api, provider: "xue")
        let foreign = ToolIDModel(api: .openAIResponses, provider: "xue", id: "earlier-model")
        let rounds = [
            ToolIDRound("call_a_fc_a", model), ToolIDRound("call_a|fc_a", foreign),
            ToolIDRound("call_a_fc_a_xue1", model), ToolIDRound("call_a|fc_a", foreign),
            ToolIDRound(String(repeating: "a", count: 70) + "|fc_a", foreign),
            ToolIDRound(String(repeating: "a", count: 70) + "|fc_a", foreign)
        ]
        let wire = try await ToolIDWire(model: model, rounds: rounds)
        try ToolIDRequireUnique(wire, count: rounds.count)
        try require(wire.calls[0] == "call_a_fc_a" && wire.calls[2] == "call_a_fc_a_xue1",
                    "\(api) projection renamed a valid native ID")
    }
    try ToolIDCheckLinearSuffixAllocation()
    print("Pi tool ID checks passed (Responses/Completions/Anthropic wire IDs, cross-model/API collisions, native items, linear suffix allocation, immutable history).")
}

private func ToolIDModel(api: Api, provider: String, id: String = "wire-id-check") -> Model {
    Model(
        id: id, name: "Wire ID Check", api: api,
        provider: provider, baseUrl: "https://wire.invalid/v1", reasoning: false,
        input: [.text], cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
        contextWindow: 100_000, maxTokens: 100
    )
}

private struct ToolIDRound {
    let id: String
    let source: Model
    init(_ id: String, _ source: Model) { self.id = id; self.source = source }
}

private func ToolIDHistory(_ rounds: [ToolIDRound]) -> [AgentMessage] {
    var history: [AgentMessage] = [.user(UserMessage(content: .text("Earlier tool rounds.")))]
    for (index, round) in rounds.enumerated() {
        history.append(.assistant(AssistantMessage(
            content: [.toolCall(ToolCall(id: round.id, name: "echo", arguments: ["value": AnyCodable(index)]))],
            api: round.source.api, provider: round.source.provider, model: round.source.id,
            usage: Usage(input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0),
            stopReason: .toolUse, timestamp: Int64(index * 2 + 1)
        )))
        history.append(.toolResult(ToolResultMessage(
            toolCallId: round.id, toolName: "echo", content: [.text(TextContent(text: "Result \(index)"))],
            isError: false, timestamp: Int64(index * 2 + 2)
        )))
    }
    return history
}

private struct ToolIDPayload {
    let calls: [String]
    let items: [String]
    let outputs: [String]
}

private func ToolIDRequireUnique(_ wire: ToolIDPayload, count: Int) throws {
    try require(wire.calls.count == count && wire.outputs.count == count, "ID projection dropped tool calls or outputs")
    try require(Set(wire.calls).count == count, "provider serialized duplicate tool call IDs")
    try require(Set(wire.items).count == wire.items.count, "Responses serialized duplicate function-call item IDs")
    try require(wire.calls == wire.outputs, "renamed results no longer match their calls")
}

private func ToolIDWire(model: Model, rounds: [ToolIDRound]) async throws -> ToolIDPayload {
    let originalIDs = rounds.map(\.id)
    let client = ToolIDRecordingHTTPClient()
    let agent = PiSessionFactory.makeAgent(AgentOptions(
        initialState: AgentState(systemPrompt: "Wire check.", model: model, messages: ToolIDHistory(rounds)),
        streamFn: { model, context, options in
            var bound = options
            bound.apiKey = "test-placeholder"
            bound.httpClient = client
            bound.maxRetries = 0
            return try streamSimple(model: model, context: context, options: bound)
        },
        getApiKey: { _ in "test-placeholder" }, maxRetries: 0
    ))
    try await agent.prompt(.user(UserMessage(content: .text("Continue without replaying earlier tools."))))
    await agent.waitForIdle()
    let bodies = await client.bodies
    try require(bodies.count == 1, "\(model.api) wire check did not issue exactly one local stub request")
    guard let object = try JSONSerialization.jsonObject(with: bodies[0]) as? [String: Any] else {
        throw CheckFailure(message: "wire check received no serialized object")
    }
    let unchanged = agent.messages.compactMap { message -> String? in
        guard case .assistant(let assistant) = message else { return nil }
        return assistant.content.compactMap { if case .toolCall(let call) = $0 { call.id } else { nil } }.first
    }
    try require(unchanged == originalIDs, "wire ID compatibility mutated the authoritative transcript")
    switch model.api {
    case .openAIResponses:
        let input = object["input"] as? [[String: Any]] ?? []
        let calls = input.filter { $0["type"] as? String == "function_call" }
        return ToolIDPayload(
            calls: calls.compactMap { $0["call_id"] as? String },
            items: calls.compactMap { $0["id"] as? String },
            outputs: input.filter { $0["type"] as? String == "function_call_output" }.compactMap { $0["call_id"] as? String }
        )
    case .openAICompletions:
        let messages = object["messages"] as? [[String: Any]] ?? []
        return ToolIDPayload(
            calls: messages.flatMap { $0["tool_calls"] as? [[String: Any]] ?? [] }.compactMap { $0["id"] as? String },
            items: [], outputs: messages.compactMap { $0["tool_call_id"] as? String }
        )
    case .anthropicMessages:
        let blocks = (object["messages"] as? [[String: Any]] ?? []).flatMap { $0["content"] as? [[String: Any]] ?? [] }
        return ToolIDPayload(
            calls: blocks.filter { $0["type"] as? String == "tool_use" }.compactMap { $0["id"] as? String },
            items: [], outputs: blocks.filter { $0["type"] as? String == "tool_result" }.compactMap { $0["tool_use_id"] as? String }
        )
    default: throw CheckFailure(message: "unsupported wire fixture API")
    }
}

private func ToolIDCheckLinearSuffixAllocation() throws {
    let model = ToolIDModel(api: .openAIResponses, provider: "xue")
    let repeatedCount = 4_000
    let reservedCount = 2_000
    var rounds = (0..<repeatedCount).map { _ in ToolIDRound("call_repeat|fc_repeat", model) }
    rounds += (1...reservedCount).map { ToolIDRound("call_repeat_xue\($0)|fc_repeat_xue\($0)", model) }
    let messages = PiSwiftCodingAgent.convertToLlm(ToolIDHistory(rounds))
    var candidateCount = 0
    let projected = PiToolCallIDs.normalized(messages, model: model, suffixCandidateCount: &candidateCount)
    var secondCount = 0
    let repeated = PiToolCallIDs.normalized(messages, model: model, suffixCandidateCount: &secondCount)
    let IDs: ([Message]) -> [String] = { messages in
        messages.compactMap { message in
            guard case .assistant(let assistant) = message else { return nil }
            return assistant.content.compactMap { if case .toolCall(let call) = $0 { call.id } else { nil } }.first
        }
    }
    let projectedIDs = IDs(projected)
    try require(candidateCount == repeatedCount - 1 + reservedCount,
                "suffix allocator retried earlier candidates instead of advancing the request-local cursor")
    try require(secondCount == candidateCount && IDs(repeated) == projectedIDs, "ID allocation depends on earlier requests")
    try require(Set(projectedIDs).count == rounds.count, "large ID projection contains aliases that collide")
    try require(projectedIDs[1] == "call_repeat_xue2001|fc_repeat_xue2001", "large projection did not reserve future suffixes")
    try require(Array(projectedIDs.suffix(reservedCount)) == Array(rounds.suffix(reservedCount)).map(\.id),
                "large projection renamed reserved originals")
    let outputs = projected.compactMap { message -> String? in
        if case .toolResult(let result) = message { return result.toolCallId }
        return nil
    }
    try require(outputs == projectedIDs, "large projection broke call/result pairing")
}

private actor ToolIDRecordingHTTPClient: ProviderHTTPClient {
    private(set) var bodies: [Data] = []
    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        bodies.append(request.httpBody ?? Data())
        return ProviderHTTPResponse(statusCode: 400, headers: [:], body: AsyncThrowingStream { $0.finish() })
    }
}
