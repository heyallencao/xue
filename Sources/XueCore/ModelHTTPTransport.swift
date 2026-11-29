import Foundation

/// Raw HTTP boundary shared by model adapters. Credentials must be resolved for
/// the request's final, complete endpoint before calling this transport.
public protocol ModelHTTPTransport: Sendable {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
    func bytes(for request: URLRequest) async throws -> (AsyncThrowingStream<Data, Error>, HTTPURLResponse)
}

/// Deliberately contains no underlying errors, URLs, headers, or response bodies.
public enum ModelHTTPTransportError: Error, Equatable, Sendable, LocalizedError {
    case invalidEndpoint
    case redirectBlocked
    case timeout
    case cancelled
    case invalidResponse
    /// Connection-level failure with a fixed-category cause. Only enumerations
    /// and numeric codes survive the boundary — never raw system error text.
    case network(NetworkCondition)

    public enum NetworkCondition: Equatable, Sendable {
        case noInternet
        case dataNotAllowed
        case dns
        case refused
        case secure
        case other(Int)
    }

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint:
            "模型服务地址无效；必须使用符合服务地址规则的 HTTPS 完整地址。"
        case .redirectBlocked:
            "模型服务重定向已被阻止；目标必须与凭据绑定的完整服务地址一致。"
        case .timeout:
            "模型服务请求超时。"
        case .cancelled:
            "模型服务请求已取消。"
        case .invalidResponse:
            "模型服务未返回有效的 HTTP 响应。"
        case .network(let condition):
            Self.networkCopy(condition)
        }
    }

    /// Fixed, user-facing copy per network category; no URLs or system text.
    public static func networkCopy(_ condition: NetworkCondition) -> String {
        switch condition {
        case .noInternet:
            "设备当前没有可用互联网连接；请检查系统是否允许 xue 使用无线局域网或蜂窝数据。"
        case .dataNotAllowed:
            "系统限制了 xue 的蜂窝数据使用。"
        case .dns:
            "无法解析模型服务地址；请检查网络或服务地址。"
        case .refused:
            "无法连接到模型服务主机。"
        case .secure:
            "与模型服务的安全连接建立失败。"
        case .other(let code):
            "模型服务网络请求失败（错误码 \(code)）；请检查网络后重试。"
        }
    }

    /// Maps URLError codes to fixed categories; unknown codes keep only their
    /// numeric value.
    public static func condition(for code: URLError.Code) -> NetworkCondition {
        switch code {
        case .notConnectedToInternet: .noInternet
        case .dataNotAllowed: .dataNotAllowed
        case .cannotFindHost, .dnsLookupFailed: .dns
        case .cannotConnectToHost, .networkConnectionLost: .refused
        case .secureConnectionFailed, .serverCertificateUntrusted, .clientCertificateRequired: .secure
        default: .other(code.rawValue)
        }
    }
}

/// Uses an isolated session without cookie, credential, or response caching.
/// The injected configuration is copied; protocolClasses can supply a test
/// URLProtocol without weakening the URL or redirect policy.
public struct URLSessionModelHTTPTransport: ModelHTTPTransport {
    private let session: URLSession

    public init(configuration: URLSessionConfiguration = .ephemeral) {
        let configuration = configuration.copy() as! URLSessionConfiguration
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: configuration)
    }

    public func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (chunks, response) = try await bytes(for: request)
        var data = Data()
        for try await chunk in chunks {
            guard !Task.isCancelled else { throw ModelHTTPTransportError.cancelled }
            data.append(chunk)
        }
        // AsyncThrowingStream may end normally when its consumer is cancelled.
        guard !Task.isCancelled else { throw ModelHTTPTransportError.cancelled }
        return (data, response)
    }

    /// Returns once headers arrive, then forwards unmodified network chunks.
    /// Chunk boundaries carry no SSE, line, or UTF-8 decoding semantics. Cancelling
    /// a waiting consumer or releasing the stream cancels its actual network task.
    public func bytes(for request: URLRequest) async throws -> (AsyncThrowingStream<Data, Error>, HTTPURLResponse) {
        guard !Task.isCancelled else { throw ModelHTTPTransportError.cancelled }
        guard let endpoint = request.url,
              ModelServiceEndpointValidator.validatedEndpointString(from: endpoint.absoluteString) == endpoint.absoluteString else {
            throw ModelHTTPTransportError.invalidEndpoint
        }
        var request = request
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false

        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        let delegate = ModelHTTPTaskDelegate(request: request, body: continuation)
        continuation.onTermination = { @Sendable termination in
            if case .cancelled = termination { delegate.cancel() }
        }
        let response = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.start(in: session, headers: continuation)
            }
        } onCancel: {
            delegate.cancel()
        }
        guard !Task.isCancelled else {
            delegate.cancel()
            throw ModelHTTPTransportError.cancelled
        }
        return (stream, response)
    }
}

/// URLSession serializes delegate calls, while cancellation can arrive on any
/// executor. The lock protects every mutable field; continuations and network
/// cancellation are always invoked after releasing it.
private final class ModelHTTPTaskDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    /// Bound on a followed same-endpoint redirect chain so a service that
    /// keeps redirecting to itself cannot loop the delegate forever.
    static let maxFollowedRedirects = 3

    private let request: URLRequest
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var headers: CheckedContinuation<HTTPURLResponse, Error>?
    private var body: AsyncThrowingStream<Data, Error>.Continuation?
    private var completed = false
    private var completionError: ModelHTTPTransportError?
    private var redirectCount = 0

    init(request: URLRequest, body: AsyncThrowingStream<Data, Error>.Continuation) {
        self.request = request
        self.body = body
    }

    func start(in session: URLSession, headers: CheckedContinuation<HTTPURLResponse, Error>) {
        let task = session.dataTask(with: request)
        task.delegate = self
        let earlyError: ModelHTTPTransportError? = lock.withLock {
            guard !completed else { return completionError ?? .invalidResponse }
            self.task = task
            self.headers = headers
            return nil
        }
        if let earlyError {
            task.cancel()
            headers.resume(throwing: earlyError)
        } else {
            // A cancellation racing this resume already cancelled this task.
            task.resume()
        }
    }

    func cancel() {
        finish(with: .cancelled, cancellingTask: true)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest proposedRequest: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard let target = proposedRequest.url,
              let source = response.url,
              isBoundEndpoint(source), isBoundEndpoint(target),
              hasSameOrigin(source, target) else {
            finish(with: .redirectBlocked, cancellingTask: true)
            completionHandler(nil)
            return
        }
        // A service answering the same bound URL with a redirect forever would
        // otherwise loop the delegate without limit; bound the chain and fail
        // honestly instead.
        redirectCount += 1
        guard redirectCount <= Self.maxFollowedRedirects else {
            finish(with: .redirectBlocked, cancellingTask: true)
            completionHandler(nil)
            return
        }
        // Never accept a new path, query, authority, or credential binding. Keep
        // the original method, headers and body even for a 301/302/303 response.
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        guard let response = response as? HTTPURLResponse, let endpoint = response.url else {
            finish(with: .invalidResponse, cancellingTask: true)
            completionHandler(.cancel)
            return
        }
        guard isBoundEndpoint(endpoint) else {
            finish(with: .redirectBlocked, cancellingTask: true)
            completionHandler(.cancel)
            return
        }
        let continuation = lock.withLock {
            let continuation = headers
            headers = nil
            return continuation
        }
        guard let continuation else {
            completionHandler(.cancel)
            return
        }
        continuation.resume(returning: response)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let continuation = lock.withLock { body }
        continuation?.yield(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let sanitizedError: ModelHTTPTransportError?
        switch error {
        case let error as URLError where error.code == .timedOut:
            sanitizedError = .timeout
        case let error as URLError where error.code == .cancelled:
            sanitizedError = .cancelled
        case let error as URLError:
            sanitizedError = .network(ModelHTTPTransportError.condition(for: error.code))
        case .some:
            sanitizedError = .network(.other(-1))
        case .none:
            sanitizedError = nil
        }
        finish(with: sanitizedError, cancellingTask: false)
    }

    private func isBoundEndpoint(_ endpoint: URL) -> Bool {
        endpoint.absoluteString == request.url?.absoluteString
            && ModelServiceEndpointValidator.validatedEndpointString(from: endpoint.absoluteString) == endpoint.absoluteString
    }

    private func hasSameOrigin(_ first: URL, _ second: URL) -> Bool {
        first.scheme?.lowercased() == second.scheme?.lowercased()
            && first.host?.lowercased() == second.host?.lowercased()
            && (first.port ?? 443) == (second.port ?? 443)
    }

    private func finish(with error: ModelHTTPTransportError?, cancellingTask: Bool) {
        let pending = lock.withLock { () -> (
            URLSessionDataTask?,
            CheckedContinuation<HTTPURLResponse, Error>?,
            AsyncThrowingStream<Data, Error>.Continuation?
        )? in
            guard !completed else { return nil }
            completed = true
            completionError = error
            let pending = (task, headers, body)
            task = nil
            headers = nil
            body = nil
            return pending
        }
        guard let (task, headers, body) = pending else { return }
        if cancellingTask { task?.cancel() }
        headers?.resume(throwing: error ?? ModelHTTPTransportError.invalidResponse)
        if let error { body?.finish(throwing: error) }
        else { body?.finish() }
    }
}
