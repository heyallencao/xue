import NetworkExtension

/// The loopback packet tunnel. IPv4 TCP packets between the tunnel addresses
/// are reflected (source/destination swapped) back into the interface so the
/// phone's own developer services answer without any port being opened by
/// xue. Reflection stops entirely when the tunnel stops; non-matching
/// packets are dropped, never forwarded anywhere.
final class PacketTunnelProvider: NEPacketTunnelProvider {
    private let queue = DispatchQueue(label: "app.xue.mobile.loopback.packets")
    private var running = false

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        setTunnelNetworkSettings(LoopbackNetworkSettings.make()) { error in
            self.queue.async {
                if error == nil {
                    self.running = true
                    self.readPackets()
                }
                completionHandler(error)
            }
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        self.queue.async {
            self.running = false
            completionHandler()
        }
    }

    private func readPackets() {
        guard running else { return }
        packetFlow.readPackets { [weak self] packets, protocols in
            guard let self, self.running else { return }
            var reflected: [Data] = []
            for (packet, family) in zip(packets, protocols) where family.int32Value == AF_INET {
                if let reflectedPacket = LoopbackPacket.reflect(packet) {
                    reflected.append(reflectedPacket)
                }
            }
            if !reflected.isEmpty {
                self.packetFlow.writePackets(reflected, withProtocols: Array(repeating: NSNumber(value: AF_INET), count: reflected.count))
            }
            self.queue.async { self.readPackets() }
        }
    }
}
