import Foundation
import NetworkExtension
import Observation

/// App-side control for the on-device loopback packet tunnel (P0). The
/// provider extension reflects 10.7.0.1/32 traffic to the phone's own
/// RemotePairing service; nothing here opens ports or changes other routes.
/// iOS asks the person to allow the VPN configuration once per install.
@MainActor
@Observable
final class LoopbackTunnelManager {
    enum Status: Equatable {
        case idle, connecting, connected, stopping, failed(String)
    }

    private static let providerBundleID = Bundle.main.builtInPlugInsURL.flatMap { pluginsURL in
        Bundle(url: pluginsURL.appendingPathComponent("XueTunnel.appex"))?.bundleIdentifier
    }
    private(set) var status: Status = .idle

    /// Idempotent start: reuses the saved profile if one exists. A tunnel
    /// that is already up is stopped first so revised settings apply.
    func start() async {
        guard status != .connecting else { return }
        guard let providerBundleID = Self.providerBundleID else {
            status = .failed("找不到随 App 打包的 XueTunnel 扩展。请检查 Xcode 中的扩展嵌入和签名配置。")
            return
        }
        if status == .connected {
            await stop()
            try? await Task.sleep(for: .seconds(2))
        }
        Self.appendDiagnostic("start requested, status=\(status)")
        do {
            let manager = try await savedManager() ?? NETunnelProviderManager()
            let configuration = NETunnelProviderProtocol()
            configuration.providerBundleIdentifier = providerBundleID
            configuration.serverAddress = "On this iPhone"
            configuration.disconnectOnSleep = false
            manager.protocolConfiguration = configuration
            manager.localizedDescription = "雪糕本机回环"
            manager.isEnabled = true
            // Never on-demand: only the owner's explicit connect brings the
            // tunnel up, so it can never displace another VPN on its own.
            manager.isOnDemandEnabled = false
            status = .connecting
            try await manager.saveToPreferences()
            try await manager.loadFromPreferences()
            Self.appendDiagnostic("startVPNTunnel issued")
            try manager.connection.startVPNTunnel()
            await refreshStatus()
            Self.appendDiagnostic("post-launch status=\(status)")
        } catch {
            Self.appendDiagnostic("start failed: \(error)")
            status = .failed("隧道启动失败：\(Self.shortError(error))。请在弹窗中允许 VPN 配置；若签名缺少 Network Extensions 能力，请检查 provisioning。")
        }
    }

    /// P0 diagnostics: the tunnel state must be observable from the Mac
    /// without a person reading the screen. Debug builds only.
    static func appendDiagnostic(_ line: String) {
        #if DEBUG
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let url = docs.appendingPathComponent("tunnel-diagnostic.txt")
        let stamp = ISO8601DateFormatter().string(from: Date())
        if let handle = FileHandle(forWritingAtPath: url.path) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            _ = try? handle.write(contentsOf: Data("[\(stamp)] \(line)\n".utf8))
        } else {
            try? Data("[\(stamp)] \(line)\n".utf8).write(to: url, options: .atomic)
        }
        #endif
    }

    func stop() async {
        let manager = try? await savedManager()
        guard let manager else { status = .idle; return }
        status = .stopping
        manager.connection.stopVPNTunnel()
        await refreshStatus()
    }

    func refreshStatus() async {
        let manager = try? await savedManager()
        switch manager?.connection.status ?? .invalid {
        case .connected: status = .connected
        case .connecting, .reasserting: status = .connecting
        case .disconnecting: status = .stopping
        case .disconnected, .invalid: status = status == .connecting ? .failed("隧道没有在预期时间内连接。") : .idle
        @unknown default: status = .idle
        }
    }

    private func savedManager() async throws -> NETunnelProviderManager? {
        guard let providerBundleID = Self.providerBundleID else { return nil }
        let managers = try await NETunnelProviderManager.loadAllFromPreferences()
        return managers.first { ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == providerBundleID }
    }

    private static func shortError(_ error: Error) -> String {
        (error as? NEVPNError)?.localizedDescription ?? "内部错误"
    }
}
