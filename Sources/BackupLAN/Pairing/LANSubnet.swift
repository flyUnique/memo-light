import Darwin
import Foundation
import Network

/// Optional route hint for an ordinary v1 LAN code. Nearby and routed invitations never use it.
struct LANSubnet: Sendable {
    private let address: IPv4Address
    private let mask: UInt32
    private let interface: NWInterface?

    init?(address: String, mask: String, interface: NWInterface? = nil) {
        guard let address = IPv4Address(address), let mask = IPv4Address(mask)?.bits,
              (8...30).contains(mask.nonzeroBitCount), (~mask & (~mask &+ 1)) == 0,
              address.isPrivateHost(mask: mask) else { return nil }
        self.address = address
        self.mask = mask
        self.interface = interface
    }

    func serviceID(_ random: UUID, port: UInt16) -> UUID {
        guard port >= 32768 else { return random }
        let ip = address.rawValue
        var bytes = random.uuid
        (bytes.6, bytes.7) = (0x8d, 0x01)
        (bytes.10, bytes.11, bytes.12, bytes.13) = (ip[0], ip[1], ip[2], ip[3])
        (bytes.14, bytes.15) = (UInt8(port >> 8), UInt8(truncatingIfNeeded: port))
        return UUID(uuid: bytes)
    }

    private static func hasHint(_ id: UUID) -> Bool {
        let bytes = id.uuid
        return bytes.6 == 0x8d && bytes.7 == 0x01 && bytes.8 & 0xc0 == 0x80
    }

    func destination(for id: UUID) -> NWEndpoint? {
        let bytes = id.uuid
        let port = UInt16(bytes.14) << 8 | UInt16(bytes.15)
        guard Self.hasHint(id), port >= 32768, let target = NWEndpoint.Port(rawValue: port),
              let ip = IPv4Address(Data([bytes.10, bytes.11, bytes.12, bytes.13])),
              ip.isPrivateHost(mask: mask), ip != address, (ip.bits ^ address.bits) & mask == 0 else { return nil }
        return .hostPort(host: .ipv4(ip), port: target)
    }

    /// Finish all address selection before any application data. A TLS failure is terminal.
    static func connect<T: Sendable>(
        id: UUID, service: NWEndpoint, current: @Sendable () async -> LANSubnet? = LANSubnet.current,
        dial: @escaping @Sendable (NWEndpoint, NWInterface?) async throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        guard case .service = service, hasHint(id),
              let link = await current(), let endpoint = link.destination(for: id) else {
            try Task.checkCancellation()
            return try await dial(service, nil)
        }
        try Task.checkCancellation()
        do {
            return try await before(.milliseconds(3500)) { try await dial(endpoint, link.interface) }
        } catch LANError.networkUnavailable, LANError.timedOut {
            try Task.checkCancellation()
        }
        do {
            return try await before(.seconds(5)) { try await dial(service, nil) }
        } catch LANError.networkUnavailable, LANError.timedOut {
            try Task.checkCancellation()
        }
        let refreshed = await current()
        try Task.checkCancellation()
        guard let refreshed, let retry = refreshed.destination(for: id) else { throw LANError.networkUnavailable }
        return try await dial(retry, refreshed.interface)
    }

    static func current() async -> LANSubnet? {
        let monitor = NWPathMonitor()
        let (paths, source) = AsyncStream<NWPath>.makeStream(bufferingPolicy: .bufferingNewest(1))
        monitor.pathUpdateHandler = { path in source.yield(path) }
        monitor.start(queue: .global(qos: .utility))
        defer { monitor.cancel(); source.finish() }
        let path = try? await before(.milliseconds(500)) {
            var iterator = paths.makeAsyncIterator()
            return await iterator.next()
        }
        guard let path, path.status == .satisfied, path.supportsIPv4, !path.usesInterfaceType(.other),
              let network = path.availableInterfaces.first(where: {
                  ($0.type == .wifi || $0.type == .wiredEthernet) && path.usesInterfaceType($0.type)
              }), network.name.hasPrefix("en") else { return nil }
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0 else { return nil }
        defer { freeifaddrs(interfaces) }
        var current = interfaces
        while let entry = current?.pointee {
            current = entry.ifa_next
            guard String(cString: entry.ifa_name) == network.name,
                  entry.ifa_flags & UInt32(IFF_UP | IFF_RUNNING) == UInt32(IFF_UP | IFF_RUNNING),
                  let ip = ipv4(entry.ifa_addr), let mask = ipv4(entry.ifa_netmask),
                  let link = Self(address: ip, mask: mask, interface: network) else { continue }
            return link
        }
        return nil
    }

    private static func ipv4(_ address: UnsafePointer<sockaddr>?) -> String? {
        guard let address, address.pointee.sa_family == AF_INET else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard getnameinfo(address, socklen_t(address.pointee.sa_len), &buffer, socklen_t(buffer.count),
                          nil, 0, NI_NUMERICHOST) == 0 else { return nil }
        return String(decoding: buffer.prefix(while: { $0 != 0 }).map(UInt8.init(bitPattern:)), as: UTF8.self)
    }
}

private extension IPv4Address {
    var bits: UInt32 { rawValue.reduce(0) { $0 << 8 | UInt32($1) } }

    func isPrivateHost(mask: UInt32) -> Bool {
        let host = bits & ~mask
        guard host != 0, host != ~mask else { return false }
        let bytes = rawValue
        return bytes[0] == 10 || (bytes[0] == 172 && (16...31).contains(bytes[1])) ||
            (bytes[0] == 192 && bytes[1] == 168)
    }
}
