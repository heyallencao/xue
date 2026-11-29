import Foundation
import NetworkExtension

enum LoopbackNetworkSettings {
    static func make() -> NEPacketTunnelNetworkSettings {
        let hostMask = "255.255.255.255"
        let service = LoopbackPacket.serviceAddress.map { String($0) }.joined(separator: ".")
        let local = LoopbackPacket.tunnelLocalAddress.map { String($0) }.joined(separator: ".")

        let routes = NEIPv4Settings(addresses: [local], subnetMasks: [hostMask])
        routes.includedRoutes = [
            NEIPv4Route(destinationAddress: service, subnetMask: hostMask)
        ]
        routes.excludedRoutes = [NEIPv4Route.default()]

        let configuration = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: service)
        configuration.mtu = NSNumber(value: 1500)
        configuration.ipv4Settings = routes
        return configuration
    }
}
