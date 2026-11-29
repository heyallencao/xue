import Foundation
import XueCore

#if DEBUG
/// Records request lifecycle facts without headers, URLs, or conversation data.
final class DebugRequestLoggingTransport: ModelHTTPTransport {
    private let inner: ModelHTTPTransport
    private static let lock = NSLock()

    init(wrapping inner: ModelHTTPTransport) {
        self.inner = inner
        // Preserve old diagnostics while applying the current storage policy.
        if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            for name in ["request-log.txt", "tunnel-diagnostic.txt"] {
                var url = docs.appendingPathComponent(name)
                guard FileManager.default.fileExists(atPath: url.path) else { continue }
                try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try? url.setResourceValues(values)
            }
        }
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let id = UUID().uuidString
        Self.log("request=\(id) started mode=data")
        do {
            let result = try await inner.data(for: request)
            Self.log("request=\(id) status=\(result.1.statusCode)")
            return result
        } catch {
            Self.log("request=\(id) failed")
            throw error
        }
    }

    func bytes(for request: URLRequest) async throws -> (AsyncThrowingStream<Data, Error>, HTTPURLResponse) {
        let id = UUID().uuidString
        Self.log("request=\(id) started mode=stream")
        do {
            let result = try await inner.bytes(for: request)
            Self.log("request=\(id) status=\(result.1.statusCode)")
            return result
        } catch {
            Self.log("request=\(id) failed")
            throw error
        }
    }

    private static func log(_ fact: String) {
        lock.lock()
        defer { lock.unlock() }
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        var url = docs.appendingPathComponent("model-transport-diagnostic.txt")
        do {
            if !FileManager.default.fileExists(atPath: url.path) {
                guard FileManager.default.createFile(atPath: url.path, contents: nil,
                    attributes: [.protectionKey: FileProtectionType.complete]) else { return }
            }
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try url.setResourceValues(values)
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data("\(Date().ISO8601Format()) \(fact)\n".utf8))
        } catch {
            // Diagnostics must not change request delivery.
        }
    }
}
#endif
