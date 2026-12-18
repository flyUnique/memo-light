import BackupCore
@testable import BackupLAN
import Foundation
import Network
import Testing

struct InvitationCheckTests {
    @Test func onlyRecentLocalCandidatesMayAskTheHost() throws {
        let key = Data(repeating: 15, count: 32)
        let local = LANInvitation(token: key, fingerprint: key, expiresAt: Date().addingTimeInterval(-180))
        let nearby = NearbyOffer(invitation: local, psm: 129)
        #expect(throws: LANError.invitationExpired) { try LANInvitation(qrPayload: local.qrPayload) }
        #expect(throws: LANError.invitationExpired) { try NearbyOffer(encoded: nearby.encoded) }
        #expect(try LANInvitation.forJoin(local.qrPayload) == local)
        #expect(try NearbyOffer.forJoin(nearby.encoded) == nearby)
        #expect(throws: LANError.invalidInvitation) { try LANInvitation.forJoin(local.qrPayload + ":") }
        #expect(throws: LANError.invalidInvitation) { try NearbyOffer.forJoin(nearby.encoded + "|") }
        let old = LANInvitation(token: key, fingerprint: key, expiresAt: Date().addingTimeInterval(-86_400))
        #expect(throws: LANError.invitationExpired) { try LANInvitation.forJoin(old.qrPayload) }
        #expect(throws: LANError.invitationExpired) { try NearbyOffer.forJoin(NearbyOffer(invitation: old, psm: 0).encoded) }
        for target in [LANInvitation.Destination.tailscale(host: "100.65.0.1", port: 443),
                       .relay(host: "relay.example.com", port: 443, ticket: key)] {
            #expect(throws: LANError.invitationExpired) { try LANInvitation.forJoin(local.addressed(to: target).qrPayload) }
        }
    }

    #if os(macOS)
    @Test(arguments: [false, true])
    func fastJoinerUsesTheSamePinnedConnectionForCheckAndHello(nearby: Bool) async throws {
        let host = try await LANHost.start(identity: TLSIdentity.generate(), advertise: false)
        let fastClock: @Sendable () -> Date = { Date().addingTimeInterval(300) }
        let endpoint = await host.loopbackEndpoint
        let client: LANSession
        if nearby {
            let offer = host.nearbyOffer(psm: 129)
            await #expect(throws: LANError.authenticationFailed) {
                _ = try await LANSession.connect(nearby: offer, endpoint: endpoint, now: fastClock)
            }
            await host.allowNearby()
            client = try await LANSession.connect(nearby: offer, endpoint: endpoint, now: fastClock)
        } else {
            client = try await LANSession.connect(invitation: host.invitation, endpoint: endpoint, now: fastClock)
        }
        let server = try await host.accept()
        #expect((client.nearbyVerificationCode != nil) == nearby)
        #expect(client.nearbyVerificationCode == server.nearbyVerificationCode)
        await #expect(throws: LANError.invitationUsed) { _ = try await host.accept() }
        await client.disconnect()
        await server.waitForDisconnect()
    }

    enum HostResponse: CaseIterable, Sendable { case closes, legacy, wrongID, wrongExpiry, expired }

    @Test(arguments: HostResponse.allCases, [false, true])
    func failedClockCheckNeverReleasesTokenOrNonce(response: HostResponse, nearby: Bool) async throws {
        let identity = try TLSIdentity.generate()
        let invitation = try LANInvitation.make(fingerprint: identity.fingerprint)
        let parameters = try LANWire.serverParameters(identity: identity.identity)
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let socket = try NWListener(using: parameters)
        let (ports, ready) = AsyncStream<NWEndpoint.Port>.makeStream()
        let (candidates, incoming) = AsyncStream<NWConnection>.makeStream()
        defer { socket.cancel(); ready.finish(); incoming.finish() }
        socket.stateUpdateHandler = { [weak socket] state in
            if case .ready = state, let port = socket?.port { ready.yield(port) }
        }
        socket.newConnectionHandler = { connection in incoming.yield(connection) }
        socket.start(queue: .global())
        let port = try await before(.seconds(3)) {
            var iterator = ports.makeAsyncIterator()
            return try #require(await iterator.next())
        }
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: port)
        let joiner = Task {
            let fastClock: @Sendable () -> Date = { Date().addingTimeInterval(300) }
            if nearby {
                let offer = NearbyOffer(invitation: invitation, psm: 129)
                return try await LANSession.connect(nearby: offer, endpoint: endpoint, now: fastClock)
            }
            return try await LANSession.connect(invitation: invitation, endpoint: endpoint, now: fastClock)
        }
        defer { joiner.cancel() }
        let candidate = try await before(.seconds(3)) {
            var iterator = candidates.makeAsyncIterator()
            return try #require(await iterator.next())
        }
        let wire = LANWire(candidate)
        defer { wire.cancel() }
        try await wire.start()
        let id = invitation.id.uuidString.lowercased()
        let expiry = Int64(invitation.expiresAt.timeIntervalSince1970)
        guard case .checkInvitation(3, id, expiry) = try await wire.receiveControl(headerTimeout: .seconds(3)) else {
            throw LANError.invalidMessage
        }
        switch response {
        case .closes: wire.cancel()
        case .legacy: try await wire.send(.rejectedInvitation)
        case .wrongID: try await wire.send(.invitationCurrent(id: UUID().uuidString.lowercased(), expiresAt: expiry))
        case .wrongExpiry: try await wire.send(.invitationCurrent(id: id, expiresAt: expiry - 1))
        case .expired: try await wire.send(.expiredInvitation)
        }
        if response != .closes {
            await #expect(throws: BackupError.disconnected) {
                _ = try await wire.receiveControl(headerTimeout: .seconds(3))
            }
        }
        let expected: LANError = response == .expired ? .invitationExpired : .clockMismatch
        await #expect(throws: expected) { _ = try await joiner.value }
    }

    @Test(arguments: [false, true])
    func checkingNeverConsumesOrAuthorizesAnInvitation(remote: Bool) async throws {
        let identity = try TLSIdentity.generate()
        let host = if remote {
            try await LANHost.start(identity: identity, route: .tailscale(host: "100.64.0.1"), tailscaleLoopbackTest: true)
        } else {
            try await LANHost.start(identity: identity, advertise: false)
        }
        let invite = host.invitation
        let id = invite.id.uuidString.lowercased()
        let expiry = Int64(invite.expiresAt.timeIntervalSince1970)
        let endpoint = await host.loopbackEndpoint
        let correct = LANMessage.checkInvitation(version: 3, id: id, expiresAt: expiry)
        for request in [LANMessage.checkInvitation(version: 2, id: id, expiresAt: expiry),
                        .checkInvitation(version: 3, id: UUID().uuidString.lowercased(), expiresAt: expiry),
                        .checkInvitation(version: 3, id: id, expiresAt: expiry + 1), correct] {
            let wire = LANWire(NWConnection(to: endpoint, using: LANWire.clientParameters(fingerprint: invite.fingerprint)))
            defer { wire.cancel() }
            try await wire.start()
            try await wire.send(request)
            let reply = try await wire.receiveControl(headerTimeout: .seconds(3))
            if case .checkInvitation(3, id, expiry) = request, !remote {
                guard case .invitationCurrent(id, expiry) = reply else { throw LANError.invalidMessage }
                try await wire.send(.hello(version: 3, token: Data()))
                guard case .rejectedInvitation = try await wire.receiveControl(headerTimeout: .seconds(3)) else {
                    throw LANError.invalidMessage
                }
            } else {
                guard case .expiredInvitation = reply else { throw LANError.invalidMessage }
            }
        }
        let client = try await LANSession.connect(invitation: invite, endpoint: endpoint)
        let server = try await host.accept()
        await #expect(throws: LANError.invitationUsed) { _ = try await host.accept() }
        await client.disconnect()
        await server.waitForDisconnect()
    }
    #endif
}
