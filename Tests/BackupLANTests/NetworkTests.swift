import BackupCore
@testable import BackupLAN
import Foundation
import Network
import Security
import Testing

#if os(macOS)
@Suite(.serialized)
struct NetworkTests {
    @Test(arguments: BackupDirection.allCases)
    func transferInDirection(direction: BackupDirection) async throws {
        let host = try await LANHost.start(direction: direction, identity: TLSIdentity.generate(), advertise: false)
        let invitation = try LANInvitation(qrPayload: host.invitation.qrPayload)
        #expect(invitation == host.invitation)

        async let accepting = host.accept()
        let client = try await LANSession.connect(invitation: invitation, endpoint: host.loopbackEndpoint)
        let server = try await accepting
        #expect(server.direction == direction)
        #expect(client.direction == direction)
        #expect(server.isSender == (direction == .macToIPhone))
        #expect(client.isSender != server.isSender)

        let sender = server.isSender ? server : client
        let recipient = server.isSender ? client : server
        let receiver = ReceivingLibrary()
        let contents = Data(repeating: 0x43, count: 256 * 1024 + 17)
        let photo = descriptor(length: contents.count)

        async let approval: Void = recipient.approve(receiver: receiver, onBatchOffer: { _ in true })
        try await sender.approve()
        try await approval
        try #require(try await sender.beginBatch(count: 2))
        #expect(try await sender.probe(photo) == .missing)
        #expect(try await sender.commit(photo, body: OutgoingBody(contents)) == .stored)
        #expect(await receiver.bytes == contents)
        #expect(try await sender.probe(photo) == .alreadyPresent)
        try await sender.finishBatch(failed: 0)
        await recipient.disconnect()
        await sender.waitForDisconnect()
    }

    @Test
    func rejectsUnsupportedProtocolBeforeAcceptingAValidClient() async throws {
        let host = try await LANHost.start(direction: .iphoneToMac, identity: TLSIdentity.generate(), advertise: false)
        async let accepting = host.accept()
        await #expect(throws: LANError.incompatibleVersion) {
            _ = try await LANSession.connect(invitation: host.invitation, endpoint: host.loopbackEndpoint, version: 999)
        }
        let client = try await LANSession.connect(invitation: host.invitation, endpoint: host.loopbackEndpoint)
        let server = try await accepting
        await #expect(throws: LANError.invitationUsed) {
            _ = try await host.accept()
        }
        await client.disconnect()
        await server.waitForDisconnect()
    }

    @Test
    func rejectsWrongCertificatePinBeforeSubmittingInvitation() async throws {
        let host = try await LANHost.start(direction: .iphoneToMac, identity: TLSIdentity.generate(), advertise: false)
        let other = try TLSIdentity.generate()
        let invitation = LANInvitation(
            id: host.invitation.id, token: host.invitation.token, fingerprint: other.fingerprint,
            expiresAt: host.invitation.expiresAt
        )
        async let accepting = host.accept()
        await #expect(throws: LANError.authenticationFailed) {
            _ = try await LANSession.connect(invitation: invitation, endpoint: host.loopbackEndpoint)
        }
        let client = try await LANSession.connect(invitation: host.invitation, endpoint: host.loopbackEndpoint)
        let server = try await accepting
        await client.disconnect()
        await server.waitForDisconnect()
    }

    @Test
    func brokenSourcePreservesSerialFramingForTheNextPhoto() async throws {
        let host = try await LANHost.start(direction: .iphoneToMac, identity: TLSIdentity.generate(), advertise: false)
        async let accepting = host.accept()
        let sender = try await LANSession.connect(invitation: host.invitation, endpoint: host.loopbackEndpoint)
        let recipient = try await accepting
        let receiver = ReceivingLibrary()
        async let approval: Void = recipient.approve(receiver: receiver, onBatchOffer: { _ in true })
        try await sender.approve()
        try await approval
        try #require(try await sender.beginBatch(count: 2))

        let contents = Data(repeating: 0x27, count: 128 * 1024)
        let photo = descriptor(length: contents.count)
        await #expect(throws: BackupError.sourceUnavailable) {
            _ = try await sender.commit(photo, body: OutgoingBody(contents, failsAfterFirstRead: true))
        }
        #expect(await receiver.bytes == nil)
        #expect(try await sender.commit(photo, body: OutgoingBody(contents)) == .stored)
        #expect(await receiver.bytes == contents)
        try await sender.finishBatch(failed: 1)
        await sender.disconnect()
    }

    @Test(arguments: BackupDirection.allCases)
    func localBatchCountErrorsPreservePairing(direction: BackupDirection) async throws {
        let host = try await LANHost.start(direction: direction, identity: TLSIdentity.generate(), advertise: false)
        async let accepting = host.accept()
        let client = try await LANSession.connect(invitation: host.invitation, endpoint: host.loopbackEndpoint)
        let server = try await accepting
        let sender = server.isSender ? server : client
        let recipient = server.isSender ? client : server
        let receiver = ReceivingLibrary()
        async let approval: Void = recipient.approve(receiver: receiver, onBatchOffer: { _ in true })
        try await sender.approve()
        try await approval
        try #require(try await sender.beginBatch(count: 2))

        let contents = Data([0x42])
        let photo = descriptor(length: contents.count)
        #expect(try await sender.commit(photo, body: OutgoingBody(contents)) == .stored)
        await #expect(throws: LANError.invalidBatch) { try await sender.finishBatch(failed: 0) }
        #expect(try await sender.probe(photo) == .alreadyPresent)
        await #expect(throws: LANError.invalidBatch) { _ = try await sender.probe(photo) }
        await #expect(throws: LANError.invalidBatch) {
            _ = try await sender.commit(photo, body: OutgoingBody(contents))
        }
        try await sender.finishBatch(failed: 0)
        try #require(try await sender.beginBatch(count: 1))
        try await sender.finishBatch(failed: 1)
        #expect(await receiver.probeCount == 1)
        #expect(await receiver.commitCount == 1)
        await sender.disconnect()
    }

    @Test(arguments: BackupDirection.allCases)
    func batchApprovalGatesPhotosAndSupportsDeclineAndReplay(direction: BackupDirection) async throws {
        let host = try await LANHost.start(direction: direction, identity: TLSIdentity.generate(), advertise: false)
        async let accepting = host.accept()
        let client = try await LANSession.connect(invitation: host.invitation, endpoint: host.loopbackEndpoint)
        let server = try await accepting
        let sender = server.isSender ? server : client
        let recipient = server.isSender ? client : server
        let rejectedDigest = String(repeating: "b", count: 64)
        let receiver = ReceivingLibrary(rejectedDigest: rejectedDigest)
        let (offers, offerChannel) = AsyncStream<Int>.makeStream()
        let (decisions, decisionChannel) = AsyncStream<Bool>.makeStream()
        let updates = BatchUpdates()
        defer { decisionChannel.finish() }
        async let approval: Void = recipient.approve(
            receiver: receiver,
            onBatchOffer: { count in
                offerChannel.yield(count)
                var reader = decisions.makeAsyncIterator()
                return await reader.next() ?? false
            },
            onBatchUpdate: { await updates.append($0) }
        )
        try await sender.approve()
        try await approval

        let contents = Data(repeating: 0x44, count: 128 * 1024)
        let photo = descriptor(length: contents.count)
        var offered = offers.makeAsyncIterator()

        async let first = sender.beginBatch(count: 1)
        #expect(await offered.next() == 1)
        await #expect(throws: LANError.batchApprovalRequired) { _ = try await sender.probe(photo) }
        await #expect(throws: LANError.batchApprovalRequired) {
            _ = try await sender.commit(photo, body: OutgoingBody(contents))
        }
        decisionChannel.yield(false)
        let declined = try await first
        #expect(!declined)
        #expect(await receiver.probeCount == 0)
        #expect(await receiver.bytes == nil)
        #expect(await updates.values.isEmpty)

        async let next = sender.beginBatch(count: 4)
        #expect(await offered.next() == 4)
        decisionChannel.yield(true)
        let accepted = try await next
        #expect(accepted)
        #expect(try await sender.probe(photo) == .missing)
        #expect(try await sender.commit(photo, body: OutgoingBody(contents)) == .stored)
        #expect(try await sender.probe(photo) == .alreadyPresent)
        let rejected = PhotoDescriptor(digest: rejectedDigest, byteCount: 1, displayName: "rejected.png")
        await #expect(throws: BackupError.corruptBackup) { _ = try await sender.probe(rejected) }
        try await sender.finishBatch(failed: 2)

        let firstUpdates = await updates.values
        #expect(firstUpdates.map(\.completed) == [0, 1, 2, 3, 4])
        #expect(firstUpdates.map(\.pending) == [4, 3, 2, 1, 0])
        let summary = try #require(firstUpdates.last)
        #expect(summary.total == 4)
        #expect(summary.stored == 1)
        #expect(summary.skipped == 1)
        #expect(summary.failed == 2)
        #expect(summary.isFinished)

        async let replay = sender.beginBatch(count: 1)
        #expect(await offered.next() == 1)
        decisionChannel.yield(true)
        let replayAccepted = try await replay
        #expect(replayAccepted)
        #expect(try await sender.probe(photo) == .alreadyPresent)
        try await sender.finishBatch(failed: 0)
        let replaySummary = try #require(await updates.values.last)
        #expect(replaySummary.stored == 0)
        #expect(replaySummary.skipped == 1)
        #expect(replaySummary.isFinished)
        #expect(await receiver.bytes == contents)
        await sender.disconnect()
    }

    @Test(arguments: [false, true])
    func stopsPendingReviewForPeerDisconnectOrPrematurePhoto(sendsPhotoEarly: Bool) async throws {
        let (wire, server) = try await connectRawPeer()
        defer { wire.cancel() }
        let receiver = ReceivingLibrary()
        let (offers, offersChannel) = AsyncStream<Void>.makeStream()
        let (decisions, decisionsChannel) = AsyncStream<Bool>.makeStream()
        let (cancellations, cancellationChannel) = AsyncStream<Bool>.makeStream()
        defer { decisionsChannel.finish() }
        async let approval: Void = server.approve(
            receiver: receiver,
            onBatchOffer: { _ in
                offersChannel.yield(())
                var reader = decisions.makeAsyncIterator()
                defer { cancellationChannel.yield(Task.isCancelled) }
                return await reader.next() ?? false
            }
        )
        try await wire.send(.ready(requiresBatch: false))
        guard case .ready(requiresBatch: true) = try await wire.receiveControl(headerTimeout: .seconds(5)) else {
            Issue.record("Expected the receiver to require batch approval")
            return
        }
        try await approval

        try await wire.send(.offerBatch(id: UUID(), total: 1))
        try await before(.seconds(5)) {
            var reader = offers.makeAsyncIterator()
            _ = await reader.next()
        }
        if sendsPhotoEarly {
            try await wire.send(.commit(id: UUID(), photo: descriptor(length: 128 * 1024)))
        } else {
            wire.cancel()
        }
        try await before(.seconds(5)) {
            await server.waitForDisconnect()
        }
        let promptWasCancelled = try await before(.seconds(5)) {
            var reader = cancellations.makeAsyncIterator()
            return await reader.next()
        }
        #expect(promptWasCancelled == true)
        #expect(await receiver.commitCount == 0)
    }

    @Test
    func receiverWithoutBatchCallbackNeverArmsReception() async throws {
        let (wire, server) = try await connectRawPeer()
        defer { wire.cancel() }
        let receiver = ReceivingLibrary()
        try await wire.send(.ready(requiresBatch: false))
        await #expect(throws: LANError.batchApprovalRequired) {
            try await server.approve(receiver: receiver)
        }

        async let approval: Void = server.approve(receiver: receiver, onBatchOffer: { _ in true })
        guard case .ready(requiresBatch: true) = try await wire.receiveControl(headerTimeout: .seconds(5)) else {
            Issue.record("Expected readiness only after configuring batch review")
            return
        }
        try await approval

        try await wire.send(.commit(id: UUID(), photo: descriptor(length: 1)))
        try await before(.seconds(5)) {
            await server.waitForDisconnect()
        }
        #expect(await receiver.commitCount == 0)
    }

    @Test
    func senderRejectsPeerWithoutBatchReview() async throws {
        let (wire, server) = try await connectRawPeer(direction: .macToIPhone)
        defer { wire.cancel() }
        try await wire.send(.ready(requiresBatch: false))
        await #expect(throws: LANError.batchApprovalRequired) {
            try await server.approve()
        }
    }

    @Test
    func truncatedTransferNeverAcknowledgesOrCommitsPhoto() async throws {
        let (wire, server) = try await connectRawPeer()
        defer { wire.cancel() }
        let (progress, progressChannel) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let receiver = ReceivingLibrary(onChunk: { progressChannel.yield(()) })
        try await approveRawBatch(count: 1, wire: wire, server: server, receiver: receiver)

        let id = UUID()
        try await wire.send(.commit(id: id, photo: descriptor(length: 128 * 1024)))
        try await wire.send(bytes: Data(repeating: 0x13, count: 64 * 1024))
        try await before(.seconds(5)) {
            var events = progress.makeAsyncIterator()
            _ = await events.next()
        }
        wire.cancel()
        await server.waitForDisconnect()
        #expect(await receiver.bytes == nil)
    }

    @Test
    func invalidDescriptorNeverReachesStorageAndKeepsNextFrameAligned() async throws {
        let (wire, server) = try await connectRawPeer()
        defer { wire.cancel() }
        let receiver = ReceivingLibrary()
        try await approveRawBatch(count: 2, wire: wire, server: server, receiver: receiver)

        let id = UUID()
        let invalid = PhotoDescriptor(digest: String(repeating: "a", count: 64), byteCount: 1, displayName: "")
        try await wire.send(.commit(id: id, photo: invalid))
        try await wire.send(bytes: Data([0x01]))
        try await wire.send(.endBody(id: id))
        guard case .itemError(let reply, let failure) = try await wire.receiveControl(headerTimeout: .seconds(5)) else {
            Issue.record("Expected an invalid descriptor response")
            return
        }
        #expect(reply == id)
        #expect(failure.error == .invalidDescriptor)
        #expect(await receiver.commitCount == 0)

        let next = UUID()
        try await wire.send(.probe(id: next, photo: descriptor(length: 1)))
        guard case .presence(let probeID, .missing) = try await wire.receiveControl(headerTimeout: .seconds(5)) else {
            Issue.record("Expected the next probe to succeed")
            return
        }
        #expect(probeID == next)
    }

    @Test
    func observesPeerDisconnectAfterPeerApprovesAndBeforeLocalApproval() async throws {
        let (wire, server) = try await connectRawPeer()
        defer { wire.cancel() }
        try await wire.send(.ready(requiresBatch: false))
        try await Task.sleep(for: .milliseconds(100))
        wire.cancel()
        try await before(.seconds(2)) {
            await server.waitForDisconnect()
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEMOLIGHT_TEST_BONJOUR"] == "1"))
    func pairingUsesAdvertisedBonjourService() async throws {
        let host = try await LANHost.start(direction: .iphoneToMac, identity: TLSIdentity.generate(), advertise: true)
        async let accepting = host.accept()
        let client = try await LANSession.connect(invitation: host.invitation)
        let server = try await accepting
        #expect(client.direction == server.direction)
        await client.disconnect()
        await server.waitForDisconnect()
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEMOLIGHT_TEST_KEYCHAIN"] == "1"))
    func installationIdentityPersistsAndRecoversAfterPrivateKeyLoss() async throws {
        let label = "Memolight.BackupLANTests.\(UUID())"
        let keyQuery = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: Data(label.utf8)
        ] as CFDictionary
        defer {
            let certificate = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: label,
                kSecAttrAccount as String: "x509"
            ] as CFDictionary
            SecItemDelete(keyQuery)
            SecItemDelete(certificate)
        }
        let initial = try TLSIdentity.installation(label: label)
        let reloaded = try TLSIdentity.installation(label: label)
        #expect(initial.fingerprint == reloaded.fingerprint)
        var key: SecKey?
        #expect(SecIdentityCopyPrivateKey(reloaded.identity, &key) == errSecSuccess)
        let privateKey = try #require(key)
        let isExportable = SecKeyCopyExternalRepresentation(privateKey, nil) != nil
        #expect(!isExportable)

        try await checkPairing(identity: reloaded)

        // A migrated Keychain may retain the certificate without its non-exportable private key.
        try #require(SecItemDelete(keyQuery) == errSecSuccess)
        let replacement = try TLSIdentity.installation(label: label)
        try #require(replacement.fingerprint != initial.fingerprint)
        #expect(try TLSIdentity.installation(label: label).fingerprint == replacement.fingerprint)
        try await checkPairing(identity: replacement)
    }

    @Test
    func expirationRejectsDecodedInvitation() async throws {
        let invitation = LANInvitation(
            id: UUID(), token: Data(repeating: 4, count: 32), fingerprint: Data(repeating: 8, count: 32),
            expiresAt: Date(timeIntervalSince1970: 100)
        )
        #expect(throws: LANError.invitationExpired) {
            _ = try LANInvitation(qrPayload: invitation.qrPayload)
        }
    }

    private func checkPairing(identity: TLSIdentity) async throws {
        let host = try await LANHost.start(direction: .iphoneToMac, identity: identity, advertise: false)
        async let accepting = host.accept()
        let client = try await LANSession.connect(invitation: host.invitation, endpoint: host.loopbackEndpoint)
        let server = try await accepting
        await client.disconnect()
        await server.waitForDisconnect()
    }

    private func connectRawPeer(direction: BackupDirection = .iphoneToMac) async throws -> (LANWire, LANSession) {
        let host = try await LANHost.start(direction: direction, identity: TLSIdentity.generate(), advertise: false)
        let endpoint = await host.loopbackEndpoint
        let parameters = LANWire.clientParameters(fingerprint: host.invitation.fingerprint)
        let wire = LANWire(NWConnection(to: endpoint, using: parameters))
        do {
            try await wire.start()
            try await wire.send(.hello(version: LANWire.version, token: host.invitation.token))
            guard case .accepted = try await wire.receiveControl(headerTimeout: .seconds(5)) else {
                throw LANError.invalidMessage
            }
            return (wire, try await host.accept())
        } catch {
            wire.cancel()
            throw error
        }
    }

    private func approveRawBatch(
        count: Int, wire: LANWire, server: LANSession, receiver: any BackupReceiver
    ) async throws {
        async let approval: Void = server.approve(receiver: receiver, onBatchOffer: { _ in true })
        try await wire.send(.ready(requiresBatch: false))
        guard case .ready(requiresBatch: true) = try await wire.receiveControl(headerTimeout: .seconds(5)) else {
            throw LANError.invalidMessage
        }
        try await approval

        let id = UUID()
        try await wire.send(.offerBatch(id: id, total: count))
        guard case .batchDecision(let reply, accepted: true) = try await wire.receiveControl(headerTimeout: .seconds(5)),
              reply == id else { throw LANError.invalidMessage }
    }

    private func descriptor(length: Int) -> PhotoDescriptor {
        PhotoDescriptor(digest: String(repeating: "a", count: 64), byteCount: Int64(length), displayName: "photo.png")
    }
}

private actor ReceivingLibrary: BackupReceiver {
    private(set) var bytes: Data?
    private(set) var probeCount = 0
    private(set) var commitCount = 0
    private let onChunk: @Sendable () -> Void
    private let rejectedDigest: String?

    init(rejectedDigest: String? = nil, onChunk: @escaping @Sendable () -> Void = {}) {
        self.rejectedDigest = rejectedDigest
        self.onChunk = onChunk
    }

    func probe(_ photo: PhotoDescriptor) throws -> PhotoPresence {
        probeCount += 1
        if photo.digest == rejectedDigest { throw BackupError.corruptBackup }
        return bytes == nil ? .missing : .alreadyPresent
    }

    func commit(_ photo: PhotoDescriptor, body: any PhotoBody) async throws -> PhotoCommit {
        commitCount += 1
        var received = Data()
        while let bytes = try await body.read(maxBytes: 8 * 1024) {
            received.append(bytes)
            onChunk()
        }
        await body.close()
        try #require(Int64(received.count) == photo.byteCount)
        bytes = received
        return .stored
    }
}

private actor BatchUpdates {
    private(set) var values: [LANBatchUpdate] = []

    func append(_ update: LANBatchUpdate) {
        values.append(update)
    }
}

private actor OutgoingBody: PhotoBody {
    let data: Data
    let failsAfterFirstRead: Bool
    var offset = 0

    init(_ data: Data, failsAfterFirstRead: Bool = false) {
        self.data = data
        self.failsAfterFirstRead = failsAfterFirstRead
    }

    func read(maxBytes: Int) throws -> Data? {
        if failsAfterFirstRead, offset > 0 { throw BackupError.sourceUnavailable }
        guard offset < data.count else { return nil }
        let length = min(maxBytes, data.count - offset)
        defer { offset += length }
        return data.subdata(in: offset..<(offset + length))
    }

    func close() {}
}
#endif
