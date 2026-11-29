import Foundation
import PiSwiftAI
import XueCore

public enum AgentServiceError: Error, Equatable, Sendable, LocalizedError {
    case invalidConfiguration
    case credentialMissing
    case timeout
    case redirectBlocked
    case http(Int)
    /// Connection-level failure with the transport's fixed category; only
    /// enumerations and numeric codes cross the boundary.
    case network(ModelHTTPTransportError.NetworkCondition)
    case invalidResponse
    case response(ResponseFailure)
    case outputTruncated
    case contextBudget

    public enum ResponseFailure: String, Equatable, Sendable {
        case incompleteStream
        case malformedStream
        case upstream
        case rateLimited
        case quotaExceeded
        case contextLimit
        case contentFiltered
        case emptyReply
    }
    /// The run made no observable progress (no model events, tool activity,
    /// or stream bytes) for longer than the stall watchdog allows.
    case stalled
    /// Which budget was hit (model calls, tool calls, or run duration).
    case budgetExhausted(String)
    case persistence
    case busy

    /// Fixed HTTP categories used by the UI and the Pi error adapter. Pi's
    /// AgentSession owns all retries, including recovery from interrupted streams.
    public static let retryableHTTPStatuses: Set<Int> = [429, 500, 502, 503, 504]

    private static func networkCopy(_ condition: ModelHTTPTransportError.NetworkCondition) -> String {
        let exhausted = "（已自动重试仍未成功）"
        switch condition {
        case .noInternet:
            return "设备当前没有可用互联网连接\(exhausted)；请检查系统是否允许 xue 使用无线局域网或蜂窝数据。"
        case .dataNotAllowed:
            return "系统限制了 xue 的蜂窝数据使用；请检查系统中的无线数据权限。"
        case .dns:
            return "无法解析模型服务地址\(exhausted)；请检查网络或服务地址。"
        case .refused:
            return "无法连接到模型服务主机\(exhausted)。"
        case .secure:
            return "与模型服务的安全连接建立失败；请检查服务地址与证书。"
        case .other(let code):
            return "模型服务网络请求失败，错误码 \(code)\(exhausted)；请检查网络后重试。"
        }
    }

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration: "模型服务配置无效；请检查服务地址与模型标识。"
        case .credentialMissing: "凭据未与当前服务地址匹配；请在模型服务设置中重新保存凭据。"
        case .timeout: "连接超时；已自动重试仍未成功，请检查网络后重试。"
        case .redirectBlocked: "服务要求重定向到未绑定的地址，已阻止发送；请检查模型服务地址。"
        case .http(let status):
            if status == 401 || status == 403 {
                // 凭据失效/无权限：保留状态事实，并定向引导到设置页（B6）。
                "模型服务返回 HTTP \(status)；本次没有自动重试。凭据可能已失效或无权限——请到「模型服务设置」重新保存与当前服务地址匹配的凭据后重试。"
            } else if AgentServiceError.retryableHTTPStatuses.contains(status) {
                "模型服务返回 HTTP \(status)；已自动重试仍未成功，请稍后重试。"
            } else {
                "模型服务返回 HTTP \(status)；本次没有自动重试。"
            }
        case .network(let condition):
            Self.networkCopy(condition)
        case .invalidResponse: "模型服务没有返回有效回复。"
        case .response(let reason):
            switch reason {
            case .incompleteStream: "模型响应流意外结束；已保留会话，可重试。"
            case .malformedStream: "模型响应格式无法解析；请检查服务协议与模型是否匹配。"
            case .upstream: "模型服务在响应过程中报告错误；已保留会话，可稍后重试。"
            case .rateLimited: "模型服务在响应过程中触发限流；请稍后重试。"
            case .quotaExceeded: "模型服务额度或账单限制阻止了请求；请检查服务账户后重试。"
            case .contextLimit: "模型服务报告上下文超限；请缩短输入或使用更大上下文的模型。"
            case .contentFiltered: "模型服务因内容过滤结束本次响应；已保留会话。"
            case .emptyReply: "模型响应已结束，但没有返回文字或可执行工具调用。"
            }
        case .outputTruncated: "模型回复达到输出长度上限，内容尚未完整；已保留会话，可继续。"
        case .contextBudget: "上下文整理未完成或超过预算；原会话已保留，请重试或开始新会话。"
        case .stalled: "本轮长时间没有任何进展，已自动停止；原会话已保留，可重试。"
        case .budgetExhausted(let detail): "本轮任务预算已耗尽（\(detail)），已停止。"
        case .persistence: "会话保存失败；请检查本机存储后重试，当前内容仍保留在内存。"
        case .busy: "上一轮任务仍在结束，请稍后重试。"
        }
    }

    /// Machine-facing messages are a fixed vocabulary. Pi's pinned retry and
    /// overflow classifiers match these patterns; UI copy remains localized
    /// above. Never forward upstream prose, URLs, headers, or credentials here.
    var piErrorMessage: String {
        switch self {
        case .timeout: "Timeout"
        case .network(let condition):
            switch condition {
            case .dataNotAllowed: "xue_network_permission"
            case .secure: "xue_secure_connection"
            default: "Network error"
            }
        case .http(413): "request_too_large"
        case .http(let status):
            Self.retryableHTTPStatuses.contains(status) ? "HTTP \(status)" : "xue_http_failure"
        case .response(let reason):
            switch reason {
            case .incompleteStream: "stream ended before a terminal response event"
            case .malformedStream: "xue_malformed_stream"
            case .upstream: "upstream request failed"
            case .rateLimited: "rate limit"
            case .quotaExceeded: "insufficient_quota"
            case .contextLimit: "context_length_exceeded"
            case .contentFiltered: "content_filter"
            case .emptyReply: "xue_empty_reply"
            }
        case .invalidConfiguration: "xue_invalid_configuration"
        case .credentialMissing: "xue_credential_missing"
        case .redirectBlocked: "xue_redirect_blocked"
        case .invalidResponse: "xue_invalid_response"
        case .outputTruncated: "xue_output_truncated"
        case .contextBudget: "xue_context_budget"
        case .stalled: "xue_stalled"
        case .budgetExhausted: "xue_run_budget_exhausted"
        case .persistence: "xue_persistence_failure"
        case .busy: "xue_busy"
        }
    }

    static func responseFailure(for message: AssistantMessage) -> AgentServiceError {
        let description = (message.errorMessage ?? "").lowercased()
        if description.contains("content_filter") || description.contains("stopped with: sensitive") {
            return .response(.contentFiltered)
        }
        if isContextOverflow(message) { return .response(.contextLimit) }
        if isQuotaFailure(description) { return .response(.quotaExceeded) }
        if description.contains("rate_limit") || description.contains("rate limit") || description.contains("overloaded") {
            return .response(.rateLimited)
        }
        if description.contains("finish_reason") || description.contains("stream ended") || description.contains("ended without") {
            return .response(.incompleteStream)
        }
        if description.contains("decod") || description.contains("json") {
            return .response(.malformedStream)
        }
        return .response(.upstream)
    }

    private static func isQuotaFailure(_ code: String) -> Bool {
        ["insufficient_quota", "quota exceeded", "out of budget", "billing", "usage_limit_exceeded",
         "gousagelimiterror", "freeusagelimiterror", "monthly usage limit reached", "available balance"]
            .contains { code.contains($0) }
    }

    static func providerFailure(in event: AnyCodable) -> AgentServiceError? {
        guard let object = event.value as? [String: Any],
              let fields = providerErrorFields(in: object) else { return nil }
        return knownProviderFailure(fields) ?? .response(.upstream)
    }

    /// HTTP failures retain their status unless a recognized machine code is
    /// present. Never classify upstream prose or forward any response fields.
    static func providerFailure(in body: Data) -> AgentServiceError? {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let fields = providerErrorFields(in: object) else { return nil }
        return knownProviderFailure(fields)
    }

    private static func providerErrorFields(in object: [String: Any]) -> [String]? {
        let type = object["type"] as? String
        let response = object["response"] as? [String: Any]
        let error = object["error"] as? [String: Any] ?? response?["error"] as? [String: Any]
        guard error != nil || type == "error" || type == "response.failed" else { return nil }
        // OpenAI/Anthropic put codes in error; Responses also emits top-level
        // {type: error, code: ...}. Only exact allowlisted code/type values count.
        return [error?["code"], error?["type"], object["code"], object["type"]]
            .compactMap { ($0 as? String)?.lowercased() }
    }

    private static func knownProviderFailure(_ fields: [String]) -> AgentServiceError? {
        let codes = Set(fields)
        if !codes.isDisjoint(with: [
            "insufficient_quota", "quota_exceeded", "usage_limit_exceeded", "billing_error",
            "billing_hard_limit_reached", "billing_not_active", "out_of_budget",
            "gousagelimiterror", "freeusagelimiterror"
        ]) { return .response(.quotaExceeded) }
        if !codes.isDisjoint(with: ["rate_limit", "rate_limit_error", "rate_limit_exceeded", "overloaded", "overloaded_error"]) {
            return .response(.rateLimited)
        }
        if !codes.isDisjoint(with: [
            "context_length_exceeded", "context_window_exceeded", "model_context_window_exceeded",
            "request_too_large", "request_too_large_error", "prompt_too_long", "input_too_long"
        ]) { return .response(.contextLimit) }
        if !codes.isDisjoint(with: ["content_filter", "content_filter_error", "content_policy_violation"]) {
            return .response(.contentFiltered)
        }
        return nil
    }
}

/// Pi accepts a base URL; xue settings contain the complete, credential-bound
/// endpoint. Only the expected Pi route is mapped to that exact endpoint.
public struct PiModelService: Sendable {
    public let configuration: ModelServiceConfiguration
    public let model: Model
    private let providerURL: URL
    private let credentials: any ModelCredentialProvider
    private let transport: any ModelHTTPTransport

    public init(
        configuration: ModelServiceConfiguration,
        credentialProvider: any ModelCredentialProvider,
        transport: any ModelHTTPTransport = URLSessionModelHTTPTransport(),
        limits: AgentLimits = .standard
    ) throws {
        guard ModelServiceEndpointValidator.validatedEndpointString(from: configuration.endpointURL.absoluteString)
                == configuration.endpointURL.absoluteString,
              ModelIdentifierValidator.validatedModelIdentifier(from: configuration.modelIdentifier)
                == configuration.modelIdentifier,
              var components = URLComponents(url: configuration.endpointURL, resolvingAgainstBaseURL: false) else {
            throw AgentServiceError.invalidConfiguration
        }
        components.query = nil
        guard let route = components.url?.absoluteString else {
            throw AgentServiceError.invalidConfiguration
        }
        let base = route.hasSuffix("/") ? String(route.dropLast()) : route
        // Mirror each protocol's Pi-side URL construction exactly so the
        // bound client can match the outgoing request before replacing it
        // with the exact endpoint. A mismatch fails safe (invalidConfiguration)
        // but would break the run, so every Pi quirk is replicated here.
        let providerBase = base
        let providerURLString: String
        switch configuration.serviceProtocol {
        case .openAICompletions:
            // Pi (chatCompletionsUrl) keeps an existing "/chat/completions"
            // suffix and otherwise appends it unconditionally.
            providerURLString = providerBase.hasSuffix("/chat/completions")
                ? providerBase
                : providerBase + "/chat/completions"
        case .openAIResponses:
            // Pi (openAIResponsesURL) keeps an existing "/responses" suffix,
            // appends "/responses" when the base has a path, and inserts
            // "/v1/responses" for a bare host.
            if providerBase.hasSuffix("/responses") {
                providerURLString = providerBase
            } else if URL(string: providerBase)?.path.isEmpty == false {
                providerURLString = providerBase + "/responses"
            } else {
                providerURLString = providerBase + "/v1/responses"
            }
        case .anthropicMessages:
            // Pi appends "/v1/messages" unconditionally (anthropicMessagesURL).
            providerURLString = providerBase + "/v1/messages"
        }
        guard let providerURL = URL(string: providerURLString) else {
            throw AgentServiceError.invalidConfiguration
        }
        let modelAPI: Api
        switch configuration.serviceProtocol {
        case .openAICompletions: modelAPI = .openAICompletions
        case .openAIResponses: modelAPI = .openAIResponses
        case .anthropicMessages: modelAPI = .anthropicMessages
        }
        self.configuration = configuration
        self.providerURL = providerURL
        self.credentials = credentialProvider
        self.transport = transport
        self.model = Model(
            id: configuration.modelIdentifier,
            name: configuration.modelIdentifier,
            api: modelAPI,
            provider: "xue",
            baseUrl: base,
            reasoning: false,
            input: [.text, .image],
            cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
            contextWindow: limits.contextWindow,
            maxTokens: limits.outputReserve,
            compat: OpenAICompat(
                supportsStore: false,
                supportsDeveloperRole: false,
                supportsReasoningEffort: false,
                // Pi uses actual output usage to distinguish an exhausted
                // output budget from a recoverable premature length stop.
                supportsUsageInStreaming: true,
                supportsStrictTools: false
            )
        )
    }

    func stream(
        model: Model,
        context: TranscriptContext,
        options: SimpleStreamOptions,
        requestState: AgentRequestState,
        maxTokens: Int
    ) throws -> AssistantMessageEventStream {
        var options = options
        // Pi requires a nonempty key. The real key is read only by the final
        // transport, after routing and endpoint binding have been checked.
        options.apiKey = "xue-keychain-managed"
        options.env = [:]
        options.httpClient = BoundPiHTTPClient(
            endpoint: configuration.endpointURL,
            providerURL: providerURL,
            serviceProtocol: configuration.serviceProtocol,
            credentials: credentials,
            transport: transport,
            signal: options.signal,
            state: requestState
        )
        options.maxTokens = maxTokens
        options.maxRetries = 0
        options.maxRetryDelayMs = 0
        options.timeoutMs = 60_000
        options.transport = .sse
        options.telemetry = nil
        options.onPayload = nil
        options.metadata = nil
        options.onProviderStreamEvent = { event, _ in
            if let failure = AgentServiceError.providerFailure(in: event) {
                await requestState.recordRequestFailure(failure)
                throw failure
            }
        }
        let upstream = try streamSimple(model: model, context: context, options: options)
        let output = AssistantMessageEventStream()
        let signal = options.signal
        Task {
            for await event in upstream {
                switch event {
                case .error(let reason, let message):
                    var safe = Self.sanitizedMetadata(message)
                    if reason == .aborted || signal?.isCancelled == true || Task.isCancelled {
                        safe.stopReason = .aborted
                        safe.errorMessage = "xue_cancelled"
                        output.push(.error(reason: .aborted, error: safe))
                    } else {
                        await requestState.recordRequestFailure(AgentServiceError.responseFailure(for: message))
                        // A transport or terminal failure is more precise than
                        // Pi's flattened provider error. Terminal failures use
                        // non-retryable patterns, so Pi cannot restart them.
                        let failure = await requestState.failure ?? .response(.upstream)
                        safe.stopReason = .error
                        safe.errorMessage = failure.piErrorMessage
                        output.push(.error(reason: .error, error: safe))
                    }
                case .done(let reason, let message):
                    if reason == .length {
                        await requestState.recordRequestFailure(.outputTruncated)
                    } else if !message.content.contains(where: { block in
                        switch block {
                        case .text(let text): !text.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        case .toolCall: true
                        default: false
                        }
                    }) {
                        await requestState.recordRequestFailure(.response(.emptyReply))
                        // Pi's summaryText rejects errors and length stops but
                        // accepts an empty successful message. Mark an empty
                        // reply as an error before either session path sees it.
                        var safe = Self.sanitizedMetadata(message)
                        safe.stopReason = .error
                        safe.errorMessage = (await requestState.failure ?? .response(.emptyReply)).piErrorMessage
                        output.push(.error(reason: .error, error: safe))
                        continue
                    }
                    output.push(.done(reason: reason, message: Self.sanitizedMetadata(message)))
                default:
                    output.push(event)
                }
            }
            output.end()
        }
        return output
    }

    private static func sanitizedMetadata(_ message: AssistantMessage) -> AssistantMessage {
        var safe = message
        safe.errorMessage = nil
        safe.rawStopReason = nil
        safe.diagnostics = nil
        safe.responseId = nil
        safe.responseModel = nil
        safe.providerThinkingLevel = nil
        return safe
    }
}

actor AgentRequestState {
    let limits: AgentLimits
    let startedAt = Date()
    private(set) var modelCalls = 0
    private(set) var toolCalls = 0
    private var terminalFailure: AgentServiceError?
    private var requestFailure: AgentServiceError?
    private(set) var lastTransportActivity: Date?
    var failure: AgentServiceError? { terminalFailure ?? requestFailure }

    init(limits: AgentLimits) { self.limits = limits }

    func record(_ error: AgentServiceError) {
        if terminalFailure == nil { terminalFailure = error }
    }

    func recordRequestFailure(_ error: AgentServiceError) {
        if requestFailure == nil { requestFailure = error }
    }

    func transportActivity() { lastTransportActivity = Date() }

    func consumeModelCall() throws {
        try check()
        guard modelCalls < limits.maxModelCalls else {
            let error = AgentServiceError.budgetExhausted("模型调用 \(modelCalls)/\(limits.maxModelCalls) 次")
            record(error)
            throw error
        }
        modelCalls += 1
        // A new attempt may recover an earlier request failure. Run budgets,
        // cancellation, and persistence failures remain terminal.
        requestFailure = nil
    }

    func consumeToolCall() throws {
        try check()
        if let requestFailure { throw requestFailure }
        guard toolCalls < limits.maxToolCalls else {
            let error = AgentServiceError.budgetExhausted("工具调用 \(toolCalls)/\(limits.maxToolCalls) 次")
            record(error)
            throw error
        }
        toolCalls += 1
    }

    func check() throws {
        if let terminalFailure { throw terminalFailure }
        guard Date().timeIntervalSince(startedAt) < limits.maxDuration else {
            let error = AgentServiceError.budgetExhausted("运行超过 \(Int(limits.maxDuration / 60)) 分钟")
            record(error)
            throw error
        }
        try Task.checkCancellation()
    }

    /// Read-only usage snapshot for the user-visible budget display (B7).
    func usageSnapshot() -> AgentRunBudgetUsage {
        AgentRunBudgetUsage(
            modelCalls: modelCalls,
            maxModelCalls: limits.maxModelCalls,
            toolCalls: toolCalls,
            maxToolCalls: limits.maxToolCalls
        )
    }
}

/// What a finished (or stopped) run consumed against its budgets; the user
/// sees this read-only summary, never model or tool payloads.
public struct AgentRunBudgetUsage: Equatable, Sendable {
    public let modelCalls: Int
    public let maxModelCalls: Int
    public let toolCalls: Int
    public let maxToolCalls: Int
}

private struct BoundPiHTTPClient: ProviderHTTPClient {
    let endpoint: URL
    let providerURL: URL
    let serviceProtocol: ModelServiceProtocol
    let credentials: any ModelCredentialProvider
    let transport: any ModelHTTPTransport
    let signal: CancellationToken?
    let state: AgentRequestState

    func send(_ original: URLRequest) async throws -> ProviderHTTPResponse {
        // Error-body inspection shares this request's existing time budget;
        // receiving headers must not start another 60-second wait.
        let deadline = ContinuousClock.now.advanced(by: .seconds(60))
        try await state.check()
        guard signal?.isCancelled != true else { throw CancellationError() }
        guard original.url == providerURL, original.httpMethod == "POST",
              ModelServiceEndpointValidator.validatedEndpointString(from: endpoint.absoluteString) == endpoint.absoluteString else {
            await state.recordRequestFailure(.invalidConfiguration)
            throw AgentServiceError.invalidConfiguration
        }
        guard let credential = await credentials.currentCredential(for: endpoint), !credential.isEmpty else {
            await state.recordRequestFailure(.credentialMissing)
            throw AgentServiceError.credentialMissing
        }
        guard signal?.isCancelled != true else { throw CancellationError() }
        var request = original
        request.url = endpoint
        // Protocol-specific credential transport: OpenAI protocols use a
        // bearer header; Anthropic Messages uses x-api-key (anthropic-version
        // is set by Pi itself). Replace whatever placeholder header Pi built.
        switch serviceProtocol {
        case .openAICompletions, .openAIResponses:
            request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
            request.setValue(nil, forHTTPHeaderField: "x-api-key")
        case .anthropicMessages:
            request.setValue(credential, forHTTPHeaderField: "x-api-key")
            request.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        request.setValue("xue", forHTTPHeaderField: "User-Agent")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 60

        // Exactly one transport attempt. AgentSession owns retries and omits
        // abandoned assistant attempts from model context before continuing.
        let (bytes, response) = try await openStream(request: request, deadline: deadline)
        let body = AsyncThrowingStream<Data, Error> { continuation in
            let pump = Task {
                do {
                    for try await chunk in bytes {
                        try Task.checkCancellation()
                        guard signal?.isCancelled != true else { throw CancellationError() }
                        await state.transportActivity()
                        continuation.yield(chunk)
                    }
                    continuation.finish()
                } catch {
                    if error is CancellationError || Task.isCancelled || signal?.isCancelled == true {
                        continuation.finish(throwing: CancellationError())
                    } else {
                        let mapped = Self.error(from: error)
                        await state.recordRequestFailure(mapped)
                        continuation.finish(throwing: mapped)
                    }
                }
            }
            let remove = signal?.onCancel {
                pump.cancel()
                continuation.finish(throwing: CancellationError())
            }
            continuation.onTermination = { _ in
                remove?()
                pump.cancel()
            }
        }
        var headers: [String: String] = [:]
        if let contentType = response.value(forHTTPHeaderField: "Content-Type") {
            headers["content-type"] = contentType
        }
        return ProviderHTTPResponse(statusCode: response.statusCode, headers: headers, body: body)
    }

    /// Open one stream, wiring cancellation through the host transport. Error
    /// bodies never reach Pi; only the fixed host category crosses the boundary.
    private func openStream(
        request: URLRequest, deadline: ContinuousClock.Instant
    ) async throws -> (AsyncThrowingStream<Data, Error>, HTTPURLResponse) {
        try await state.check()
        guard signal?.isCancelled != true else { throw CancellationError() }
        let operation = Task { try await transport.bytes(for: request) }
        let removeHeaderCancellation = signal?.onCancel { operation.cancel() }
        defer { removeHeaderCancellation?() }
        do {
            let (bytes, response) = try await withTaskCancellationHandler {
                try await operation.value
            } onCancel: {
                operation.cancel()
            }
            guard (200..<300).contains(response.statusCode) else {
                let body = await boundedErrorBody(
                    bytes, deadline: (300..<400).contains(response.statusCode) ? .now : deadline
                )
                try Task.checkCancellation()
                guard signal?.isCancelled != true else { throw CancellationError() }
                if (300..<400).contains(response.statusCode) { throw AgentServiceError.redirectBlocked }
                throw body.flatMap { AgentServiceError.providerFailure(in: $0) }
                    ?? AgentServiceError.http(response.statusCode)
            }
            await state.transportActivity()
            return (bytes, response)
        } catch {
            if error is CancellationError || Task.isCancelled || signal?.isCancelled == true {
                throw CancellationError()
            }
            let mapped = Self.error(from: error)
            await state.recordRequestFailure(mapped)
            throw mapped
        }
    }

    /// Consume at most 16 KiB once. Reaching the cap, a truncated/failed body,
    /// or the request deadline keeps the original HTTP category. Cancelling a
    /// waiting AsyncThrowingStream iterator also cancels the host network task.
    private func boundedErrorBody(
        _ bytes: AsyncThrowingStream<Data, Error>, deadline: ContinuousClock.Instant
    ) async -> Data? {
        let reader = Task<Data?, Never> {
            var iterator = bytes.makeAsyncIterator()
            var body = Data()
            do {
                while let chunk = try await iterator.next() {
                    guard !Task.isCancelled else { return nil }
                    await state.transportActivity()
                    let remaining = 16_384 - body.count
                    body.append(contentsOf: chunk.prefix(remaining))
                    if body.count == 16_384 {
                        // A normal early return does not cancel a stream whose
                        // producer still holds its continuation. Cancel this
                        // sole consumer and enter next() to terminate it even
                        // when the server leaves the remainder open forever.
                        withUnsafeCurrentTask { $0?.cancel() }
                        _ = try? await iterator.next()
                        return nil
                    }
                }
                return Task.isCancelled ? nil : body
            } catch {
                return nil
            }
        }
        let remove = signal?.onCancel { reader.cancel() }
        defer { remove?(); reader.cancel() }
        return await withTaskCancellationHandler {
            await withTaskGroup(of: Data?.self) { group in
                group.addTask { await reader.value }
                group.addTask {
                    try? await Task.sleep(until: deadline, clock: .continuous)
                    reader.cancel()
                    return nil
                }
                let result = await group.next() ?? nil
                group.cancelAll()
                reader.cancel()
                return result
            }
        } onCancel: {
            reader.cancel()
        }
    }

    private static func error(from error: Error) -> AgentServiceError {
        if let error = error as? AgentServiceError { return error }
        if let error = error as? ModelHTTPTransportError {
            switch error {
            case .timeout: return .timeout
            case .redirectBlocked: return .redirectBlocked
            case .invalidEndpoint: return .invalidConfiguration
            case .invalidResponse: return .invalidResponse
            case .network(let condition): return .network(condition)
            default: return .network(.other(-1))
            }
        }
        if let error = error as? URLError, error.code != .cancelled {
            return .network(ModelHTTPTransportError.condition(for: error.code))
        }
        return .network(.other(-1))
    }
}
