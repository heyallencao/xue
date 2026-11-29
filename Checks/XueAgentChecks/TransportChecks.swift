import Foundation
import XueAgent
import XueCore

func runTransportChecks() async throws {
    let checks: [(String, () async throws -> Void)] = [
        ("request and session policy", TransportRequestAndSessionPolicyChecks),
        ("endpoint validation", TransportInvalidEndpointChecks),
        ("redirect policy", TransportRedirectChecks),
        ("error mapping", TransportErrorChecks),
        ("cancellation", TransportCancellationChecks),
        ("incremental byte stream", TransportIncrementalStreamChecks),
        ("credential failure copy", TransportCredentialFailureCopyChecks)
    ]
    for (name, check) in checks {
        do { try await check() }
        catch let failure as TransportCheckFailure {
            throw TransportCheckFailure(description: "\(name): \(failure.description)")
        } catch let error as ModelHTTPTransportError {
            throw TransportCheckFailure(description: "\(name): \(error)")
        } catch {
            throw TransportCheckFailure(description: "\(name): unexpected error type \(type(of: error))")
        }
    }
}

private struct TransportCheckFailure: Error, CustomStringConvertible {
    let description: String
}

private func TransportRequire(_ condition: Bool, _ message: String) throws {
    if !condition { throw TransportCheckFailure(description: message) }
}

private func TransportExpectError(
    _ expected: ModelHTTPTransportError,
    operation: () async throws -> Void
) async throws {
    do {
        try await operation()
        throw TransportCheckFailure(description: "transport accepted an operation that should fail")
    } catch let error as ModelHTTPTransportError {
        try TransportRequire(error == expected, "transport returned the wrong structured error")
        let description = error.localizedDescription
        try TransportRequire(
            !description.contains("https://") && !description.contains("transport-fixture") && !description.contains("body-fixture"),
            "transport error disclosed request or underlying network details"
        )
    }
}

private func TransportWaitUntil(_ message: String, condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(3))
    while !condition() {
        guard ContinuousClock.now < deadline else { throw TransportCheckFailure(description: message) }
        try await Task.sleep(for: .milliseconds(5))
    }
}

private func TransportAwaitCancelledReader(_ reader: Task<Void, Error>) async throws {
    do { try await reader.value }
    catch ModelHTTPTransportError.cancelled {}
    catch is CancellationError {}
}

private func TransportRequestAndSessionPolicyChecks() async throws {
    let fixture = TransportFixture { connection, _ in
        connection.respond(Data("body-fixture".utf8), headers: [
            "Set-Cookie": "session=server-fixture; Path=/; Secure",
            "Cache-Control": "max-age=3600"
        ])
    }
    defer { fixture.close() }
    let configuration = fixture.configuration()
    let cookieStorage = configuration.httpCookieStorage!
    let cookie = HTTPCookie(properties: [
        .domain: "service.invalid", .path: "/", .name: "session", .value: "transport-fixture", .secure: "TRUE"
    ])!
    cookieStorage.setCookie(cookie)
    let cache = URLCache(memoryCapacity: 64 * 1024, diskCapacity: 0)
    configuration.urlCache = cache
    configuration.httpShouldSetCookies = true
    let client = URLSessionModelHTTPTransport(configuration: configuration)
    try TransportRequire(configuration.httpShouldSetCookies && configuration.urlCache === cache, "transport mutated its caller's configuration")

    let endpoints = [
        "https://service.invalid/v1/chat/completions",
        "https://service.invalid/v1/chat/completions/",
        "https://service.invalid/openai/deployments/chat/chat/completions?api-version=2025-01-01-preview"
    ]
    for endpoint in endpoints {
        let request = fixture.request(url: URL(string: endpoint)!)
        let (body, response) = try await client.data(for: request)
        try TransportRequire(response.url == request.url && response.statusCode == 200, "transport changed the final response endpoint or status")
        try TransportRequire(body == Data("body-fixture".utf8), "transport changed response data")
        let captured = fixture.requests.last!
        try TransportRequire(captured.url == request.url && captured.method == "POST", "transport changed the final request URL or method")
        try TransportRequire(captured.authorization == "Bearer transport-fixture", "transport changed the authorization header")
        try TransportRequire(captured.contentType == "application/json" && captured.accept == "text/event-stream", "transport changed provider headers")
        try TransportRequire(captured.body == request.httpBody, "transport changed or lost the POST body")
        try TransportRequire(captured.cookies == nil && !captured.handlesCookies, "transport allowed automatic cookies")
        try TransportRequire(captured.cachePolicy == .reloadIgnoringLocalCacheData, "transport allowed cached responses")
        try TransportRequire(cache.cachedResponse(for: request) == nil, "transport wrote a response to the injected cache")
    }
    try TransportRequire(fixture.requests.count == endpoints.count, "a request was served from cache or automatically repeated")
    try TransportRequire(cookieStorage.cookies?.first(where: { $0.name == "session" })?.value == "transport-fixture", "transport persisted a response cookie")
}

private func TransportInvalidEndpointChecks() async throws {
    let fixture = TransportFixture { connection, _ in connection.respond(Data()) }
    defer { fixture.close() }
    let client = URLSessionModelHTTPTransport(configuration: fixture.configuration())
    for endpoint in [
        "http://service.invalid/v1/chat/completions",
        "https://user:pass@service.invalid/v1/chat/completions",
        "https://service.invalid/v1/chat/completions?token=transport-fixture",
        "https://service.invalid/v1/chat/completions#fragment",
        "https://service.invalid/v1/%63hat/completions"
    ] {
        let request = fixture.request(url: URL(string: endpoint)!)
        try await TransportExpectError(.invalidEndpoint) { _ = try await client.data(for: request) }
        try await TransportExpectError(.invalidEndpoint) { _ = try await client.bytes(for: request) }
    }
    try TransportRequire(fixture.requests.isEmpty, "an invalid endpoint reached URLSession")
}

private func TransportRedirectChecks() async throws {
    for endpoint in [
        "https://service.invalid/v1/elsewhere?api-version=2025-01-01-preview",
        "https://other.invalid/v1/chat/completions?api-version=2025-01-01-preview",
        "https://service.invalid:444/v1/chat/completions?api-version=2025-01-01-preview",
        "https://service.invalid/v1/chat/completions/?api-version=2025-01-01-preview",
        "https://service.invalid/v1/chat/completions?api-version=2026-01-01-preview",
        "http://service.invalid/v1/chat/completions?api-version=2025-01-01-preview",
        "https://service.invalid/v1/chat/completions?token=transport-fixture"
    ] {
        let target = URL(string: endpoint)!
        let fixture = TransportFixture { connection, index in
            if index == 1 { connection.redirect(to: target) }
            else { connection.respond(Data("body-fixture".utf8)) }
        }
        defer { fixture.close() }
        let client = URLSessionModelHTTPTransport(configuration: fixture.configuration())
        try await TransportExpectError(.redirectBlocked) { _ = try await client.data(for: fixture.request()) }
        try TransportRequire(fixture.requests.count == 1, "a blocked redirect transmitted a request, credential, or body to its target")
    }

    // An identical full endpoint is the only redirect that retains the binding.
    let fixture = TransportFixture { connection, index in
        if index == 1 { connection.redirect(to: connection.request.url!) }
        else { connection.respond(Data("body-fixture".utf8)) }
    }
    defer { fixture.close() }
    let client = URLSessionModelHTTPTransport(configuration: fixture.configuration())
    _ = try await client.data(for: fixture.request())
    try TransportRequire(fixture.requests.count == 2, "an identical bound endpoint could not be followed")
    for request in fixture.requests {
        try TransportRequire(request.url == fixture.endpoint && request.method == "POST", "same-endpoint redirect changed the URL or POST method")
        try TransportRequire(request.authorization == "Bearer transport-fixture" && request.body == fixture.request().httpBody, "same-endpoint redirect lost the bound header or body")
    }

    // A service that keeps answering the same bound URL with a redirect must
    // terminate: the chain is bounded at three followed redirects, then the
    // transport fails with redirectBlocked instead of looping forever.
    let loopFixture = TransportFixture { connection, _ in
        connection.redirect(to: connection.request.url!)
    }
    defer { loopFixture.close() }
    let loopClient = URLSessionModelHTTPTransport(configuration: loopFixture.configuration())
    try await TransportExpectError(.redirectBlocked) { _ = try await loopClient.data(for: loopFixture.request()) }
    try TransportRequire(loopFixture.requests.count == 4, "the redirect loop did not stop at the three-redirect bound")
}

/// 401/403 的文案必须保留状态明细与「没有自动重试」事实，并定向引导到设置页（B6）。
private func TransportCredentialFailureCopyChecks() async throws {
    for status in [401, 403] {
        let copy = AgentServiceError.http(status).errorDescription ?? ""
        try TransportRequire(copy.contains("HTTP \(status)"), "credential failure copy lost the status detail")
        try TransportRequire(copy.contains("没有自动重试"), "credential failure copy must not claim a retry happened")
        try TransportRequire(copy.contains("模型服务设置"), "credential failure copy does not direct the user to settings")
    }
    let retried = AgentServiceError.http(500).errorDescription ?? ""
    try TransportRequire(!retried.contains("模型服务设置"), "a retriable HTTP status must not claim credential invalidation")
}

private func TransportErrorChecks() async throws {
    // URLError codes keep only a fixed category across the transport boundary.
    for (code, expected) in [
        (URLError.Code.timedOut, ModelHTTPTransportError.timeout),
        (URLError.Code.cannotConnectToHost, .network(.refused)),
        (URLError.Code.notConnectedToInternet, .network(.noInternet)),
        (URLError.Code.dataNotAllowed, .network(.dataNotAllowed)),
        (URLError.Code.cannotFindHost, .network(.dns)),
        (URLError.Code.secureConnectionFailed, .network(.secure))
    ] {
        let fixture = TransportFixture { connection, _ in
            connection.fail(URLError(code, userInfo: [
                NSURLErrorFailingURLErrorKey: URL(string: "https://service.invalid/body-fixture")!,
                NSLocalizedDescriptionKey: "transport-fixture body-fixture"
            ]))
        }
        defer { fixture.close() }
        let client = URLSessionModelHTTPTransport(configuration: fixture.configuration())
        var request = fixture.request()
        request.timeoutInterval = 0.125
        try await TransportExpectError(expected) { _ = try await client.data(for: request) }
        try TransportRequire(fixture.requests.first?.timeout == 0.125, "transport changed the request timeout")
    }

    // Let URLSession's own request deadline expire on an open protocol load.
    let delayed = TransportFixture { _, _ in }
    defer { delayed.close() }
    let delayedClient = URLSessionModelHTTPTransport(configuration: delayed.configuration())
    var delayedRequest = delayed.request()
    delayedRequest.timeoutInterval = 0.125
    try await TransportExpectError(.timeout) { _ = try await delayedClient.data(for: delayedRequest) }
    try await TransportWaitUntil("URLSession timeout did not stop the network protocol") { delayed.stopCount == 1 }
    try TransportRequire(delayed.requests.count == 1, "timed-out request was retried")

    let fixture = TransportFixture { connection, _ in
        connection.sendHeaders()
        connection.send(Data([0xF0, 0x9F]))
        connection.fail(URLError(.timedOut))
    }
    defer { fixture.close() }
    let client = URLSessionModelHTTPTransport(configuration: fixture.configuration())
    try await TransportExpectError(.timeout) {
        let (stream, _) = try await client.bytes(for: fixture.request())
        for try await _ in stream {}
    }
}

private func TransportCancellationChecks() async throws {
    let fixture = TransportFixture { _, _ in }
    defer { fixture.close() }
    let client = URLSessionModelHTTPTransport(configuration: fixture.configuration())
    let preCancelled = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try await client.data(for: fixture.request())
    }
    try await TransportExpectError(.cancelled) { _ = try await preCancelled.value }
    try TransportRequire(fixture.requests.isEmpty, "an already cancelled task started a network request")

    let pending = Task { try await client.data(for: fixture.request()) }
    try await TransportWaitUntil("network request never started") { fixture.requests.count == 1 }
    pending.cancel()
    try await TransportWaitUntil("header-wait cancellation did not stop URLProtocol") { fixture.stopCount == 1 }
    try await TransportExpectError(.cancelled) { _ = try await pending.value }

    let stalled = TransportFixture { connection, _ in connection.sendHeaders() }
    defer { stalled.close() }
    let streamingClient = URLSessionModelHTTPTransport(configuration: stalled.configuration())
    let (stream, _) = try await streamingClient.bytes(for: stalled.request())
    let reader = Task {
        for try await _ in stream {}
    }
    reader.cancel()
    try await TransportWaitUntil("stalled byte-stream cancellation did not stop URLProtocol") { stalled.stopCount == 1 }
    try await TransportAwaitCancelledReader(reader)

    let abandoned = TransportFixture { connection, _ in connection.sendHeaders() }
    defer { abandoned.close() }
    let abandonedClient = URLSessionModelHTTPTransport(configuration: abandoned.configuration())
    // Drop the response stream without ever making an iterator.
    _ = try await abandonedClient.bytes(for: abandoned.request())
    try await TransportWaitUntil("discarding a byte stream did not stop URLProtocol") { abandoned.stopCount == 1 }
}

private func TransportIncrementalStreamChecks() async throws {
    let first = Data([0xF0, 0x9F])
    let second = Data([0x98, 0x80, 0x00, 0xFF])
    let fixture = TransportFixture { connection, _ in
        connection.sendHeaders()
        connection.send(first)
    }
    defer { fixture.close() }
    let client = URLSessionModelHTTPTransport(configuration: fixture.configuration())
    let progress = TransportStreamProgress()
    let reader = Task {
        let (stream, response) = try await client.bytes(for: fixture.request())
        try TransportRequire(response.statusCode == 200, "stream lost its HTTP metadata")
        for try await chunk in stream { progress.append(chunk) }
    }
    try await TransportWaitUntil("raw bytes were buffered until a line or full response completed") { progress.data == first }
    try TransportRequire(fixture.stopCount == 0, "stream ended before the second chunk was supplied")
    let connection = fixture.connections[0]
    connection.send(second)
    connection.finish()
    try await reader.value
    try TransportRequire(progress.data == first + second, "stream altered raw bytes or split UTF-8 data")

    let cancelled = TransportFixture { connection, _ in
        connection.sendHeaders()
        connection.send(first)
    }
    defer { cancelled.close() }
    let cancelledClient = URLSessionModelHTTPTransport(configuration: cancelled.configuration())
    let cancelledProgress = TransportStreamProgress()
    let cancelledReader = Task {
        let (stream, _) = try await cancelledClient.bytes(for: cancelled.request())
        for try await chunk in stream { cancelledProgress.append(chunk) }
    }
    try await TransportWaitUntil("cancellable stream did not deliver its first chunk") { cancelledProgress.data == first }
    cancelledReader.cancel()
    try await TransportWaitUntil("mid-stream cancellation did not stop URLProtocol") { cancelled.stopCount == 1 }
    try await TransportAwaitCancelledReader(cancelledReader)
    try TransportRequire(cancelledProgress.data == first && cancelled.requests.count == 1, "cancelled stream changed data or retried the request")
}

private final class TransportStreamProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var received = Data()
    var data: Data { lock.withLock { received } }
    func append(_ data: Data) { lock.withLock { received.append(data) } }
}

private struct TransportCapturedRequest: Sendable {
    let url: URL?
    let method: String?
    let authorization: String?
    let contentType: String?
    let accept: String?
    let cookies: String?
    let body: Data?
    let cachePolicy: URLRequest.CachePolicy
    let handlesCookies: Bool
    let timeout: TimeInterval

    init(_ request: URLRequest) {
        url = request.url
        method = request.httpMethod
        authorization = request.value(forHTTPHeaderField: "Authorization")
        contentType = request.value(forHTTPHeaderField: "Content-Type")
        accept = request.value(forHTTPHeaderField: "Accept")
        cookies = request.value(forHTTPHeaderField: "Cookie")
        cachePolicy = request.cachePolicy
        handlesCookies = request.httpShouldHandleCookies
        timeout = request.timeoutInterval
        if let data = request.httpBody {
            body = data
        } else if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var result = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                result.append(contentsOf: buffer.prefix(count))
            }
            body = result
        } else {
            body = nil
        }
    }
}

private final class TransportFixture: @unchecked Sendable {
    private let lock = NSLock()
    private let id = UUID().uuidString
    private let handler: @Sendable (TransportURLProtocol, Int) -> Void
    private var captured: [TransportCapturedRequest] = []
    private var active: [TransportURLProtocol] = []
    private var stopped = 0
    let endpoint = URL(string: "https://service.invalid/v1/chat/completions?api-version=2025-01-01-preview")!

    init(handler: @escaping @Sendable (TransportURLProtocol, Int) -> Void) {
        self.handler = handler
        TransportProtocolRegistry.shared.add(self, id: id)
    }

    var requests: [TransportCapturedRequest] { lock.withLock { captured } }
    var connections: [TransportURLProtocol] { lock.withLock { active } }
    var stopCount: Int { lock.withLock { stopped } }

    func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TransportURLProtocol.self]
        return configuration
    }

    func request(url: URL? = nil) -> URLRequest {
        var request = URLRequest(url: url ?? endpoint, timeoutInterval: 2)
        request.httpMethod = "POST"
        request.httpBody = Data("{\"model\":\"transport-model\",\"messages\":[{\"role\":\"user\",\"content\":\"你好\"}]}".utf8)
        request.setValue("Bearer transport-fixture", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue(id, forHTTPHeaderField: "X-Transport-Check")
        return request
    }

    func start(_ connection: TransportURLProtocol) {
        let request = TransportCapturedRequest(connection.request)
        let index = lock.withLock {
            captured.append(request)
            active.append(connection)
            return captured.count
        }
        handler(connection, index)
    }

    func stop() { lock.withLock { stopped += 1 } }
    func close() { TransportProtocolRegistry.shared.remove(id: id) }
}

private final class TransportProtocolRegistry: @unchecked Sendable {
    static let shared = TransportProtocolRegistry()
    private let lock = NSLock()
    private var fixtures: [String: TransportFixture] = [:]

    func add(_ fixture: TransportFixture, id: String) { lock.withLock { fixtures[id] = fixture } }
    func remove(id: String) { _ = lock.withLock { fixtures.removeValue(forKey: id) } }
    func fixture(for request: URLRequest) -> TransportFixture? {
        guard let id = request.value(forHTTPHeaderField: "X-Transport-Check") else { return nil }
        return lock.withLock { fixtures[id] }
    }
}

private final class TransportURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let fixture = TransportProtocolRegistry.shared.fixture(for: request) else {
            fail(URLError(.unsupportedURL))
            return
        }
        fixture.start(self)
    }

    override func stopLoading() { TransportProtocolRegistry.shared.fixture(for: request)?.stop() }

    func sendHeaders(status: Int = 200, headers: [String: String] = [:]) {
        let headers = headers.merging(["Content-Type": "application/octet-stream"]) { supplied, _ in supplied }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .allowed)
    }

    func send(_ data: Data) { client?.urlProtocol(self, didLoad: data) }
    func finish() { client?.urlProtocolDidFinishLoading(self) }
    func fail(_ error: URLError) { client?.urlProtocol(self, didFailWithError: error) }

    func respond(_ data: Data, status: Int = 200, headers: [String: String] = [:]) {
        sendHeaders(status: status, headers: headers)
        send(data)
        finish()
    }

    func redirect(to endpoint: URL) {
        var redirectedRequest = request
        redirectedRequest.url = endpoint
        let response = HTTPURLResponse(url: request.url!, statusCode: 307, httpVersion: "HTTP/1.1", headerFields: ["Location": endpoint.absoluteString])!
        client?.urlProtocol(self, wasRedirectedTo: redirectedRequest, redirectResponse: response)
    }
}
