@testable import BackupLAN
import Foundation
import Network
import Testing

struct LANSubnetTests {
    private let plain = UUID(uuidString: "00112233-4455-4677-8899-AABBCCDDEEFF")!
    private let local = LANSubnet(address: "192.168.1.10", mask: "255.255.255.0")!
    private let service = NWEndpoint.service(name: "fixture", type: LANInvitation.serviceType, domain: "local.", interface: nil)
    private let peer = UUID(uuidString: "00112233-4455-8D01-8899-C0A80114C000")!
    private let direct = NWEndpoint.hostPort(host: "192.168.1.20", port: 49152)

    @Test func sameSubnetPrivateHostsUseThePublishedHighPortOnly() throws {
        let host = try #require(LANSubnet(address: "192.168.1.20", mask: "255.255.255.0"))
        #expect(host.serviceID(plain, port: 49152) == peer)
        #expect(host.serviceID(plain, port: 32767) == plain)
        #expect(host.destination(for: peer) == nil)
        #expect(local.destination(for: peer) == direct)
        #expect(local.destination(for: plain) == nil)
        for mask in ["255.255.255.254", "255.255.255.255", "255.0.255.0", "254.0.0.0"] {
            #expect(LANSubnet(address: "10.0.0.1", mask: mask) == nil)
        }
        for address in ["127.0.0.1", "100.64.0.1", "172.32.0.1", "169.254.0.7", "192.168.1.0", "10.0.1.255"] {
            #expect(LANSubnet(address: address, mask: "255.255.255.0") == nil)
        }
        #expect(local.destination(for: host.serviceID(plain, port: 65535)) == .hostPort(host: "192.168.1.20", port: 65535))
        for suffix in ["C0A80100C000", "C0A801FFC000", "C0A80214C000", "C0A8011401BB",
                       "7F000001C000", "0A000001C000", "64400001C000"] {
            let id = try #require(UUID(uuidString: "00112233-4455-8D01-8899-" + suffix))
            #expect(local.destination(for: id) == nil)
        }
        let alternateVariant = try #require(UUID(uuidString: "00112233-4455-8D01-7899-C0A80114C000"))
        #expect(local.destination(for: alternateVariant) == nil)
    }

    @Test func ineligibleAndRoutedEndpointsDoNotDialTheHint() async throws {
        let links = LinkHistory(nil, local)
        for (id, expected) in [(plain, service), (peer, service), (peer, NWEndpoint.hostPort(host: "100.64.0.7", port: 443))] {
            let actual = try await LANSubnet.connect(id: id, service: expected, current: { await links.next() }) { endpoint, _ in
                endpoint
            }
            #expect(actual == expected)
        }
    }

    @Test func cancellationStopsDiscoveryAndTheSecondDial() async {
        let links = LinkHistory(local, local)
        await #expect(throws: CancellationError.self) {
            try await LANSubnet.connect(id: peer, service: service, current: { await links.next() }) { endpoint, _ in
                _ = await links.record(endpoint)
                throw CancellationError()
            }
        }
        #expect(await links.endpoints == [direct])
    }

    @Test(arguments: [false, true])
    func discoveryFallbackRechecksTheCurrentLink(changed: Bool) async throws {
        let links = LinkHistory(local, changed ? nil : local)
        let result = try? await LANSubnet.connect(id: peer, service: service, current: { await links.next() }) { endpoint, _ in
            if await links.record(endpoint) < 3 { throw LANError.networkUnavailable }
            return endpoint
        }
        #expect(result == (changed ? nil : direct))
        #expect(await links.endpoints == (changed ? [direct, service] : [direct, service, direct]))
    }

    @Test(arguments: [false, true])
    func pinFailureStopsFurtherDialing(afterFallback: Bool) async {
        let links = LinkHistory(local, local)
        await #expect(throws: LANError.authenticationFailed) {
            try await LANSubnet.connect(id: peer, service: service, current: { await links.next() }) { endpoint, _ in
                if await links.record(endpoint) == 1, afterFallback { throw LANError.timedOut }
                throw LANError.authenticationFailed
            }
        }
        #expect(await links.endpoints == (afterFallback ? [direct, service] : [direct]))
    }
}

private actor LinkHistory {
    private var links: [LANSubnet?]
    private(set) var endpoints: [NWEndpoint] = []

    init(_ first: LANSubnet?, _ second: LANSubnet?) { links = [first, second] }
    func next() -> LANSubnet? { links.isEmpty ? nil : links.removeFirst() }
    func record(_ endpoint: NWEndpoint) -> Int {
        endpoints.append(endpoint)
        return endpoints.count
    }
}
