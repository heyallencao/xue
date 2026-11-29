import Foundation
import XueCore

/// UI-test fixture transport. Active ONLY with the explicit launch argument
/// `-xueUITestAgentFixture`; it never opens a network connection and never
/// reads credentials. A prompt carrying a `fixture:` marker selects a scripted
/// streaming reply. Everything around the transport — PiSwift loop, Keychain
/// credential binding, persistence, approvals — is the real production path,
/// so Release UI tests exercise the same code the app ships.
struct AgentUITestTransport: ModelHTTPTransport {
    static var isEnabled: Bool {
        ProcessInfo.processInfo.arguments.contains("-xueUITestAgentFixture")
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (chunks, response) = try await bytes(for: request)
        var data = Data()
        for try await chunk in chunks { data.append(chunk) }
        return (data, response)
    }

    func bytes(for request: URLRequest) async throws -> (AsyncThrowingStream<Data, Error>, HTTPURLResponse) {
        let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
        let script = Self.script(for: body)
        // The scripted failure keeps the retry classification honest: the
        // transport-level HTTP 500 is retryable, so the run must exercise the
        // real pre-first-byte retry path and surface the graded "已自动重试"
        // copy — not a fabricated error message.
        let status = Self.lastUserText(of: body).contains("fixture:http500") ? 500 : 200
        guard let url = request.url,
              let response = HTTPURLResponse(
                  url: url, statusCode: status, httpVersion: "HTTP/1.1",
                  headerFields: ["Content-Type": "text/event-stream"]
              ) else {
            throw ModelHTTPTransportError.invalidResponse
        }
        return (Self.stream(chunks: status == 500 ? [] : script.chunks, park: status == 200 && script.park), response)
    }

    // MARK: - Scripted scenarios

    /// Scenario selection reads the LAST user message only: earlier prompts
    /// stay in the transcript and would otherwise keep matching their old
    /// marker forever (a stopped stall run could never send a follow-up).
    private static func lastUserText(of body: String) -> String {
        guard let data = body.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let messages = object["messages"] as? [[String: Any]] else { return "" }
        for message in messages.reversed() where message["role"] as? String == "user" {
            if let content = message["content"] as? String { return content }
            if let parts = message["content"] as? [[String: Any]] {
                return parts.compactMap { $0["text"] as? String }.joined()
            }
        }
        return ""
    }

    /// The serialized request body stays available for scenarios that must
    /// verify what the model actually received (history restoration checks the
    /// upstream context for both prior-turn markers).
    private static func script(for body: String) -> (chunks: [Data], park: Bool) {
        do {
            let marker = lastUserText(of: body)
            if marker.contains("fixture:stream") {
                return ([
                    try frame(delta: ["role": "assistant", "content": "你好"]),
                    try frame(delta: ["content": "，这是夹具回复。"]),
                    try end()
                ], false)
            }
            if marker.contains("fixture:history:second") {
                let restored = body.contains("fixture:history:first")
                    && body.contains("第一条记忆：蓝色项目。")
                return ([try text(restored ? "已看到之前的对话。" : "没有看到历史。")], false)
            }
            if marker.contains("fixture:history:first") {
                return ([try text("第一条记忆：蓝色项目。")], false)
            }
            if marker.contains("fixture:stall") {
                // One visible delta, then the stream parks forever. Only an
                // explicit stop (which cancels the byte stream) ends the run.
                return ([try frame(delta: ["role": "assistant", "content": "夹具部分回复"])], true)
            }
            if marker.contains("fixture:after-stop") {
                return ([try text("停止后的新回复。")], false)
            }
            if marker.contains("fixture:device") {
                let call: [String: Any] = [
                    "index": 0, "id": "call-fixture-device", "type": "function",
                    "function": ["name": "device_observe", "arguments": "{}"]
                ]
                return ([
                    try frame(delta: ["role": "assistant", "tool_calls": [call]]),
                    try end("tool_calls")
                ], false)
            }
            return ([try text("夹具默认回复。")], false)
        } catch {
            // A fixture encoding problem must fail the request loudly instead
            // of hanging the run.
            return ([], false)
        }
    }

    // MARK: - SSE assembly

    private static func frame(delta: [String: Any], reason: String? = nil) throws -> Data {
        let object: [String: Any] = [
            "id": "fixture-response", "object": "chat.completion.chunk", "created": 1, "model": "fixture-chat",
            "choices": [["index": 0, "delta": delta, "finish_reason": reason as Any? ?? NSNull()]]
        ]
        let json = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return Data("data: ".utf8) + json + Data("\n\n".utf8)
    }

    private static func text(_ content: String) throws -> Data {
        try frame(delta: ["role": "assistant", "content": content])
            + frame(delta: [:], reason: "stop")
            + Data("data: [DONE]\n\n".utf8)
    }

    private static func end(_ reason: String = "stop") throws -> Data {
        try frame(delta: [:], reason: reason) + Data("data: [DONE]\n\n".utf8)
    }

    /// Splits at arbitrary byte offsets and emits with a small delay so the UI
    /// can observe true incremental streaming. A parked stream only ends when
    /// its consumer cancels — the reliable-stop regression input.
    private static func stream(chunks: [Data], park: Bool) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            let pump = Task {
                for chunk in chunks {
                    if Task.isCancelled { break }
                    continuation.yield(chunk)
                    try? await Task.sleep(for: .milliseconds(150))
                }
                while park && !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(100))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in pump.cancel() }
        }
    }
}
