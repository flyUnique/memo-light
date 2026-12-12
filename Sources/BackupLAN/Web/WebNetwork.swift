import Darwin
import Network

/// Bind and admit on the same subnet. Do not open a wildcard listener or a VPN interface.
struct WebNetwork: Sendable {
    let address: IPv4Address
    private let mask: UInt32

    private init(_ address: IPv4Address, mask: UInt32) {
        self.address = address
        self.mask = mask
    }

    static let loopback = WebNetwork(.loopback, mask: .max)

    init?(address: String, mask: String) {
        guard let ip = IPv4Address(address), ip.isPrivateLAN, let subnet = IPv4Address(mask) else { return nil }
        let bits = subnet.number
        guard bits != 0, bits != .max, (~bits & (~bits &+ 1)) == 0 else { return nil }
        self.init(ip, mask: bits)
    }

    static func local() throws -> WebNetwork {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0 else { throw LANError.networkUnavailable }
        defer { freeifaddrs(interfaces) }
        var current = interfaces
        while let entry = current?.pointee {
            current = entry.ifa_next
            guard String(cString: entry.ifa_name).hasPrefix("en"),
                  entry.ifa_flags & UInt32(IFF_UP | IFF_RUNNING) == UInt32(IFF_UP | IFF_RUNNING),
                  let ip = ipv4(entry.ifa_addr), let mask = ipv4(entry.ifa_netmask),
                  let network = Self(address: ip, mask: mask) else { continue }
            return network
        }
        throw LANError.networkUnavailable
    }

    private static func ipv4(_ address: UnsafePointer<sockaddr>?) -> String? {
        guard let address, address.pointee.sa_family == AF_INET else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard getnameinfo(address, socklen_t(address.pointee.sa_len), &buffer, socklen_t(buffer.count),
                          nil, 0, NI_NUMERICHOST) == 0 else { return nil }
        return String(decoding: buffer.prefix(while: { $0 != 0 }).map(UInt8.init(bitPattern:)), as: UTF8.self)
    }

    func permits(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(.ipv4(let ip), _) = endpoint else { return false }
        return (ip.isPrivateLAN || ip == .loopback) && ((ip.number ^ address.number) & mask) == 0
    }
}

private extension IPv4Address {
    var number: UInt32 { rawValue.reduce(0) { $0 << 8 | UInt32($1) } }

    var isPrivateLAN: Bool {
        let bytes = rawValue
        return bytes[0] == 10 || (bytes[0] == 172 && (16...31).contains(bytes[1])) ||
            (bytes[0] == 192 && bytes[1] == 168)
    }
}
