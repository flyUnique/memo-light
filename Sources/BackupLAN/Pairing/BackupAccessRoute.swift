import Darwin
import Foundation
import Network

/// Selects how the joining device reaches the host for one manually approved backup session.
public enum BackupAccessRoute: Equatable, Sendable {
    case localNetwork
    case tailscale(host: String)
    case relay(host: String, port: UInt16)

    /// Normalizes addresses and rejects unsupported endpoints before opening a listener or connection.
    public func validated() throws -> Self {
        switch self {
        case .localNetwork: return self
        case .tailscale(let input):
            guard let host = Self.normalizeHost(input),
                  Self.isTailscaleIP(host) || host.hasSuffix(".ts.net") else {
                throw LANError.invalidTailscaleAddress
            }
            return .tailscale(host: host)
        case .relay(let input, let port):
            guard let host = Self.normalizeHost(input), port > 0 else { throw LANError.invalidRelayAddress }
            return .relay(host: host, port: port)
        }
    }

    private static func normalizeHost(_ input: String) -> String? {
        var host = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard host.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
        if host.hasPrefix("["), host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
            guard IPv6Address(host) != nil else { return nil }
        }
        guard !host.contains("%") else { return nil }
        var ipv4 = in_addr()
        var ipv6 = in6_addr()
        if inet_pton(AF_INET, host, &ipv4) == 1 || inet_pton(AF_INET6, host, &ipv6) == 1 { return host }
        // Network accepts abbreviated IPv4 strings (for example, "123"). Require an explicit address.
        if IPv4Address(host) != nil || IPv6Address(host) != nil { return nil }
        if host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty, host.utf8.count <= 253 else { return nil }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.allSatisfy({ label in
            (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
            label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
        }), !labels.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
        return host
    }

    static func isTailscaleIP(_ host: String) -> Bool {
        if let ipv4 = IPv4Address(host) {
            let bytes = ipv4.rawValue
            return bytes[0] == 100 && (64...127).contains(bytes[1])
        }
        return IPv6Address(host)?.rawValue.starts(with: [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0]) == true
    }

    /// Resolve MagicDNS once and use only a numeric tailnet address for the Mac listener and its invitation.
    /// This keeps a changing DNS answer from redirecting the connection to a public interface.
    static func tailscaleAddress(_ host: String) async throws -> String {
        if isTailscaleIP(host) { return host }
        let (addresses, result) = AsyncThrowingStream<String, any Error>.makeStream(bufferingPolicy: .bufferingOldest(1))
        // getaddrinfo may block while the system DNS configuration changes. Keep it off the cooperative executor.
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                result.yield(try resolveMagicDNS(host))
                result.finish()
            } catch {
                result.finish(throwing: error)
            }
        }
        return try await before(LANWire.pairingTimeout) {
            var iterator = addresses.makeAsyncIterator()
            guard let ip = try await iterator.next() else { throw CancellationError() }
            return ip
        }
    }

    private static func resolveMagicDNS(_ host: String) throws -> String {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        var results: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &results) == 0, let first = results else {
            throw LANError.tailscaleUnavailable
        }
        defer { freeaddrinfo(first) }
        var candidate: UnsafeMutablePointer<addrinfo>? = first
        while let entry = candidate {
            let address = entry.pointee
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(address.ai_addr, address.ai_addrlen, &buffer, socklen_t(buffer.count),
                           nil, 0, NI_NUMERICHOST) == 0 {
                let ip = String(decoding: buffer.prefix(while: { $0 != 0 }).map(UInt8.init(bitPattern:)), as: UTF8.self)
                if isTailscaleIP(ip) { return ip }
            }
            candidate = address.ai_next
        }
        throw LANError.tailscaleUnavailable
    }
}
