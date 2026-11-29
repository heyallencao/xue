import Foundation

/// Reflects TCP packets between the tunnel's local address and the loopback
/// service address by swapping the IPv4 source/destination fields.
///
/// Mechanism reference: Poki's single-packet reflection (its LoopbackPacket is
/// AGPL — this is an original implementation of the documented idea). The swap
/// keeps the one's-complement checksum valid: the checksum is a symmetric sum
/// of the header fields, so interchanging two 32-bit fields changes nothing.
/// No userspace TCP stack and no checksum fixup are needed; the OS's own TCP
/// engine talks to the phone's RemotePairing listener through the tunnel.
enum LoopbackPacket {
    /// The address iOS assigns to the tunnel interface (see
    /// `LoopbackNetworkSettings`).
    static let tunnelLocalAddress: [UInt8] = [10, 7, 0, 2]
    /// The service address apps dial; every packet to it is reflected back.
    static let serviceAddress: [UInt8] = [10, 7, 0, 1]

    /// Returns the reflected packet, or nil for anything that is not an
    /// unfragmented IPv4 TCP exchange between the two tunnel addresses.
    static func reflect(_ packet: Data) -> Data? {
        var bytes = [UInt8](packet)
        guard bytes.count >= 40, bytes[0] >> 4 == 4 else { return nil }
        let headerLength = Int(bytes[0] & 0x0f) * 4
        let totalLength = Int(bytes[2]) << 8 | Int(bytes[3])
        let fragmentField = Int(bytes[6]) << 8 | Int(bytes[7])
        guard headerLength >= 20,
              totalLength == bytes.count,
              headerLength + 20 <= totalLength,
              fragmentField & 0x3fff == 0, // not a fragment (MF off, offset 0)
              bytes[9] == 6, // TCP only
              Array(bytes[12..<16]) == serviceAddress || Array(bytes[12..<16]) == tunnelLocalAddress,
              Array(bytes[16..<20]) == serviceAddress || Array(bytes[16..<20]) == tunnelLocalAddress,
              bytes[12..<16].elementsEqual(bytes[16..<20]) == false
        else { return nil }
        let tcpHeaderLength = Int(bytes[headerLength + 12] >> 4) * 4
        guard tcpHeaderLength >= 20, headerLength + tcpHeaderLength <= totalLength else { return nil }
        for index in 0..<4 { bytes.swapAt(12 + index, 16 + index) }
        return Data(bytes)
    }
}
