import BackupCore
@testable import BackupLAN
import Foundation
import Network
import Testing

#if os(macOS)
@Suite(.serialized)
struct NetworkTests {
    @Test(arguments: [false, true])
    func peerTransfersAndImmediatelySendsBackOnSameConnection(macSends: Bool) async throws {
        let host = try await LANHost.start(identity: TLSIdentity.generate(), advertise: false)
        let invitation = try LANInvitation(qrPayload: host.invitation.qrPayload)
        #expect(invitation == host.invitation)

        async let accepting = host.accept()
        let client = try await LANSession.connect(invitation: invitation, endpoint: host.loopbackEndpoint)
        let server = try await accepting

        let sender = macSends ? server : client
        let recipient = macSends ? client : server
        let receiver = ReceivingLibrary()
        let returnLibrary = ReceivingLibrary()
        let contents = Data(repeating: 0x43, count: 256 * 1024 + 17)
        let photo = descriptor(length: contents.count)

        async let approval: Void = recipient.approve(receiver: receiver, onBatchOffer: { _ in true })
        try await sender.approve(receiver: returnLibrary, onBatchOffer: { _ in true })
        try await approval
        try #require(try await sender.beginBatch(count: 2))
        #expect(try await sender.probe(photo) == .missing)
        #expect(try await sender.commit(photo, body: OutgoingBody(contents)) == .stored)
        #expect(await receiver.bytes == contents)
        #expect(try await sender.probe(photo) == .alreadyPresent)
        try await sender.finishBatch(failed: 0)
        // The original recipient immediately initiates a batch over the same connection.
        try #require(try await recipient.beginBatch(count: 1))
        #expect(try await recipient.commit(photo, body: OutgoingBody(contents)) == .stored)
        try await recipient.finishBatch(failed: 0)
        #expect(await returnLibrary.bytes == contents)
        await recipient.disconnect()
        await sender.waitForDisconnect()
    }

    @Test
    func crossedOffersReturnBusyAndPreserveTheSameConnection() async throws {
        let (wire, session) = try await connectRawPeer()
        defer { wire.cancel() }
        let receiver = ReceivingLibrary()
        async let approval: Void = session.approve(receiver: receiver, onBatchOffer: { _ in true })
        try await wire.send(.ready(requiresBatch: true))
        guard case .ready(true, _, _, _) = try await wire.receiveControl() else {
            throw LANError.invalidMessage
        }
        try await approval

        async let collided = session.beginBatch(count: 1)
        guard case .offerBatch(let localID, 1) = try await wire.receiveControl(headerTimeout: .seconds(5)) else {
            throw LANError.invalidMessage
        }
        // Both offers are on the wire before either peer answers.
        let peerID = UUID()
        try await wire.send(.offerBatch(id: peerID, total: 1))
        try await wire.send(.batchBusy(id: localID))
        guard case .batchBusy(let busyID) = try await wire.receiveControl(headerTimeout: .seconds(5)) else {
            throw LANError.invalidMessage
        }
        #expect(busyID == peerID)
        do {
            _ = try await collided
            Issue.record("A crossed offer should report a recoverable busy result")
        } catch LANError.sessionBusy {}

        let retryID = UUID()
        try await wire.send(.offerBatch(id: retryID, total: 1))
        guard case .batchDecision(let id, true) = try await wire.receiveControl(headerTimeout: .seconds(5)) else {
            throw LANError.invalidMessage
        }
        #expect(id == retryID)
        let finishID = UUID()
        try await wire.send(.finishBatch(id: finishID, failed: 1))
        guard case .batchFinished(let finished) = try await wire.receiveControl(headerTimeout: .seconds(5)) else {
            throw LANError.invalidMessage
        }
        #expect(finished == finishID)
        async let reversed = session.beginBatch(count: 1)
        guard case .offerBatch(let reverseID, 1) = try await wire.receiveControl(headerTimeout: .seconds(5)) else {
            throw LANError.invalidMessage
        }
        try await wire.send(.batchDecision(id: reverseID, accepted: false))
        let accepted = try await reversed
        #expect(!accepted)
        await session.disconnect()
    }

    @Test
    func competingDevicesCanAlwaysRetryAfterBothAttemptToSend() async throws {
        let host = try await LANHost.start(identity: TLSIdentity.generate(), advertise: false)
        let phone = try await LANSession.connect(invitation: host.invitation, endpoint: host.loopbackEndpoint)
        let mac = try await host.accept()
        async let receiverReady: Void = phone.approve(receiver: ReceivingLibrary(), onBatchOffer: { _ in true })
        try await mac.approve(receiver: ReceivingLibrary(), onBatchOffer: { _ in true })
        try await receiverReady

        for _ in 0..<8 {
            let (macAccepted, phoneAccepted) = try await before(.seconds(5)) {
                async let macResult = beginUnlessBusy(mac)
                async let phoneResult = beginUnlessBusy(phone)
                return try await (macResult, phoneResult)
            }
            #expect(!(macAccepted && phoneAccepted))
            if macAccepted { try await mac.finishBatch(failed: 1) }
            if phoneAccepted { try await phone.finishBatch(failed: 1) }
        }
        try #require(try await phone.beginBatch(count: 1))
        try await phone.finishBatch(failed: 1)
        try #require(try await mac.beginBatch(count: 1))
        try await mac.finishBatch(failed: 1)
        await mac.disconnect()
        await phone.waitForDisconnect()
    }

    private func beginUnlessBusy(_ session: LANSession) async throws -> Bool {
        do {
            return try await session.beginBatch(count: 1)
        } catch LANError.sessionBusy {
            return false
        }
    }

    @Test
    func recipientCanStartSendingFromItsCompletionCallback() async throws {
        let host = try await LANHost.start(identity: TLSIdentity.generate(), advertise: false)
        let phone = try await LANSession.connect(invitation: host.invitation, endpoint: host.loopbackEndpoint)
        let mac = try await host.accept()
        let result = AsyncStream<Bool>.makeStream()
        async let receiverReady: Void = mac.approve(
            receiver: ReceivingLibrary(), onBatchOffer: { _ in true },
            onBatchUpdate: { update in
                if update.isFinished {
                    let accepted = try? await mac.beginBatch(count: 1)
                    result.continuation.yield(accepted == true)
                    result.continuation.finish()
                }
            }
        )
        try await phone.approve(receiver: ReceivingLibrary(), onBatchOffer: { _ in true })
        try await receiverReady
        try #require(try await phone.beginBatch(count: 1))
        try await phone.finishBatch(failed: 1)
        let reversed = try await before(.seconds(3)) {
            var reader = result.stream.makeAsyncIterator()
            return await reader.next()
        }
        try #require(reversed == true)
        try await mac.finishBatch(failed: 1)
        await mac.disconnect()
        await phone.waitForDisconnect()
    }

    @Test
    func rejectsUnsupportedProtocolBeforeAcceptingAValidClient() async throws {
        let host = try await LANHost.start(identity: TLSIdentity.generate(), advertise: false)
        async let accepting = host.accept()
        await #expect(throws: LANError.incompatibleVersion) {
            _ = try await LANSession.connect(invitation: host.invitation, endpoint: host.loopbackEndpoint, version: 2)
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
        let host = try await LANHost.start(identity: TLSIdentity.generate(), advertise: false)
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

    @Test(arguments: [1, 2, 3, 4])
    func brokenSourcePreservesSerialFramingForTheNextPhoto(blocksBeforeFailure: Int) async throws {
        let host = try await LANHost.start(identity: TLSIdentity.generate(), advertise: false)
        async let accepting = host.accept()
        let sender = try await LANSession.connect(invitation: host.invitation, endpoint: host.loopbackEndpoint)
        let recipient = try await accepting
        let receiver = ReceivingLibrary()
        let receivedStages = PhotoStages()
        async let approval: Void = recipient.approve(
            receiver: receiver, onBatchOffer: { _ in true },
            onPhotoProgress: { await receivedStages.append($0) }
        )
        try await sender.approve(receiver: ReceivingLibrary(), onBatchOffer: { _ in false })
        try await approval
        try #require(try await sender.beginBatch(count: 2))

        let contents = Data(repeating: 0x27, count: 5 * photoChunkSize + 17)
        let photo = descriptor(length: contents.count)
        let failureOffset = blocksBeforeFailure * photoChunkSize
        await #expect(throws: BackupError.sourceUnavailable) {
            _ = try await sender.commit(photo, body: OutgoingBody(contents, failureOffset: failureOffset))
        }
        let total = Int64(contents.count)
        let stages = await receivedStages.values
        #expect(Array(stages.prefix(2)) == [
            .transferring(bytes: 0, totalBytes: total),
            .transferring(bytes: Int64(photoChunkSize), totalBytes: total)
        ])
        #expect(stages.last == .some(nil))
        #expect(await receiver.receivedByteCount == failureOffset)
        #expect(await receiver.bytes == nil)
        #expect(try await sender.commit(photo, body: OutgoingBody(contents)) == .stored)
        #expect(await receiver.bytes == contents)
        try await sender.finishBatch(failed: 1)
        await sender.disconnect()
    }

    @Test(arguments: [false, true])
    func sendsAGroupOfV3ProbesBeforeWaitingAndValidatesReplyIDs(wrongReply: Bool) async throws {
        let (peer, sender) = try await connectRawPeer()
        defer { peer.cancel() }
        async let readiness: Void = sender.approve(receiver: ReceivingLibrary(), onBatchOffer: { _ in false })
        try await peer.send(.ready(requiresBatch: true))
        guard case .ready = try await peer.receiveControl(headerTimeout: .seconds(5)) else {
            Issue.record("Expected ready")
            return
        }
        try await readiness

        async let offer = sender.beginBatch(count: 2)
        guard case .offerBatch(let batchID, 2) = try await peer.receiveControl(headerTimeout: .seconds(5)) else {
            Issue.record("Expected batch offer")
            return
        }
        try await peer.send(.batchDecision(id: batchID, accepted: true))
        try #require(try await offer)

        let a = descriptor(length: 1)
        let b = PhotoDescriptor(digest: String(repeating: "b", count: 64), byteCount: 2, displayName: "second.png")
        async let lookup = sender.probeTogether([a, b])
        guard case .probe(let first, a) = try await peer.receiveControl(headerTimeout: .seconds(5)),
              case .probe(let second, b) = try await peer.receiveControl(headerTimeout: .seconds(5)) else {
            Issue.record("Expected both v3 probes before replying")
            return
        }
        #expect(first != second)
        try await peer.send(.presence(id: first, result: .alreadyPresent))
        try await peer.send(.itemError(id: wrongReply ? UUID() : second, failure: LANItemFailure(BackupError.corruptBackup)))
        let results = try await lookup
        if wrongReply {
            #expect(results.interrupted)
            #expect(results.replies == [.success(.alreadyPresent)])
            await sender.disconnect()
            return
        }
        #expect(!results.interrupted)
        #expect(results.replies == [.success(.alreadyPresent), .failure(.corruptBackup)])

        async let finish: Void = sender.finishBatch(failed: 1)
        guard case .finishBatch(let end, 1) = try await peer.receiveControl(headerTimeout: .seconds(5)) else {
            Issue.record("Expected finish after both results")
            return
        }
        try await peer.send(.batchFinished(id: end))
        try await finish
        await sender.disconnect()
    }

    @Test(arguments: [false, true])
    func localBatchCountErrorsPreservePairing(macSends: Bool) async throws {
        let host = try await LANHost.start(identity: TLSIdentity.generate(), advertise: false)
        async let accepting = host.accept()
        let client = try await LANSession.connect(invitation: host.invitation, endpoint: host.loopbackEndpoint)
        let server = try await accepting
        let sender = macSends ? server : client
        let recipient = macSends ? client : server
        let receiver = ReceivingLibrary()
        async let approval: Void = recipient.approve(receiver: receiver, onBatchOffer: { _ in true })
        try await sender.approve(receiver: ReceivingLibrary(), onBatchOffer: { _ in false })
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

    @Test(arguments: [false, true])
    func batchApprovalGatesPhotosAndSupportsDeclineAndReplay(macSends: Bool) async throws {
        let host = try await LANHost.start(identity: TLSIdentity.generate(), advertise: false)
        async let accepting = host.accept()
        let client = try await LANSession.connect(invitation: host.invitation, endpoint: host.loopbackEndpoint)
        let server = try await accepting
        let sender = macSends ? server : client
        let recipient = macSends ? client : server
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
        try await sender.approve(receiver: ReceivingLibrary(), onBatchOffer: { _ in false })
        try await approval

        let contents = Data(repeating: 0x44, count: 128 * 1024)
        let photo = descriptor(length: contents.count)
        var offered = offers.makeAsyncIterator()

        async let first = sender.beginBatch(count: 1)
        #expect(await offered.next() == 1)
        await #expect(throws: LANError.sessionBusy) { _ = try await recipient.beginBatch(count: 1) }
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

        try await updates.waitForFinish()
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
        try await updates.waitForFinish()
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
        try await wire.send(.ready(requiresBatch: true))
        guard case .ready(true, _, _, _) = try await wire.receiveControl(headerTimeout: .seconds(5)) else {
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
    func readySessionRejectsPhotoBeforeAnyOffer() async throws {
        let (wire, server) = try await connectRawPeer()
        defer { wire.cancel() }
        let receiver = ReceivingLibrary()
        try await wire.send(.ready(requiresBatch: true))

        async let approval: Void = server.approve(receiver: receiver, onBatchOffer: { _ in true })
        guard case .ready(true, _, _, _) = try await wire.receiveControl(headerTimeout: .seconds(5)) else {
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
        let (wire, server) = try await connectRawPeer()
        defer { wire.cancel() }
        try await wire.send(.ready(requiresBatch: false))
        await #expect(throws: LANError.batchApprovalRequired) {
            try await server.approve(receiver: ReceivingLibrary(), onBatchOffer: { _ in false })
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
        try await wire.send(.ready(requiresBatch: true))
        try await Task.sleep(for: .milliseconds(100))
        wire.cancel()
        try await before(.seconds(2)) {
            await server.waitForDisconnect()
        }
    }

    @Test
    func peerWiFiIsEnabledOnlyForBonjourPairing() throws {
        let fingerprint = Data(repeating: 1, count: 32)
        let service = NWEndpoint.service(name: "Memolight-test", type: LANInvitation.serviceType, domain: "local.", interface: nil)
        let direct = NWEndpoint.hostPort(host: "127.0.0.1", port: 443)
        let identity = try TLSIdentity.generate().identity

        #expect(LANWire.clientParameters(fingerprint: fingerprint, endpoint: service).includePeerToPeer)
        #expect(!LANWire.clientParameters(fingerprint: fingerprint, endpoint: direct).includePeerToPeer)
        #expect(try LANWire.serverParameters(identity: identity, advertisesBonjour: true).includePeerToPeer)
        #expect(try !LANWire.serverParameters(identity: identity).includePeerToPeer)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEMOLIGHT_TEST_BONJOUR"] == "1"))
    func pairingUsesAdvertisedBonjourService() async throws {
        let host = try await LANHost.start(identity: TLSIdentity.generate(), advertise: true)
        async let accepting = host.accept()
        let client = try await LANSession.connect(invitation: host.invitation)
        let server = try await accepting
        await client.disconnect()
        await server.waitForDisconnect()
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

    enum BodyCase: CaseIterable, Sendable {
        case legacy, wrongValue, malformed, stream, unrecognizedStream, exact, tail, wrongID, wrongOffset, earlyCommit, duplicate
    }

    @Test(arguments: BodyCase.allCases)
    func negotiatedSenderWaitsAtEachBoundaryAndRequiresFinalCommit(scenario: BodyCase) async throws {
        let (wire, sender) = try await connectRawPeer()
        defer { wire.cancel() }
        let active = scenario != .legacy && scenario != .wrongValue && scenario != .malformed && scenario != .stream
        let ready = switch scenario {
        case .legacy: #"{"ready":{"requiresBatch":true}}"#
        case .stream: #"{"ready":{"requiresBatch":true,"bodyWindow":196608,"bodyStream":true}}"#
        case .unrecognizedStream: #"{"ready":{"requiresBatch":true,"bodyWindow":196608,"bodyStream":"true"}}"#
        case .wrongValue: #"{"ready":{"requiresBatch":true,"bodyWindow":196607}}"#
        case .malformed: #"{"ready":{"requiresBatch":true,"bodyWindow":"196608"}}"#
        default: #"{"ready":{"requiresBatch":true,"bodyWindow":196608}}"#
        }
        async let approval: Void = sender.approve(receiver: ReceivingLibrary(), onBatchOffer: { _ in false })
        let payload = Data(ready.utf8)
        try await wire.sendRaw(Data([1, 0, 0, 0, UInt8(payload.count)]) + payload)
        guard case .ready(true, 4, 196608, .some(let stream)) = try await wire.receiveControl(headerTimeout: .seconds(3)) else {
            throw LANError.invalidMessage
        }
        try await approval
        #expect(stream.value == true)
        #expect(await sender.commitWindow == 1)
        async let batch = sender.beginBatch(count: 1)
        guard case .offerBatch(let offer, 1) = try await wire.receiveControl(headerTimeout: .seconds(3)) else {
            throw LANError.invalidMessage
        }
        try await wire.send(.batchDecision(id: offer, accepted: true))
        try #require(try await batch)
        let window = 196_608
        let total = 2 * window + (scenario == .exact ? 0 : 19)
        let source = OutgoingBody(Data(repeating: 0x31, count: total), readLimit: 29_001)
        let photo = descriptor(length: total)
        let result = Task { try await sender.commit(photo, body: source) }
        defer { result.cancel() }
        guard case .commit(let id, photo) = try await wire.receiveControl(headerTimeout: .seconds(3)) else {
            throw LANError.invalidMessage
        }
        var offset = 0
        while offset < total {
            guard case .bytes(let data) = try await wire.receive(headerTimeout: .seconds(3)) else {
                throw LANError.invalidMessage
            }
            if active { try #require(data.count <= window - offset % window) }
            offset += data.count
            if active, offset % window == 0, offset < total {
                #expect(await source.offset == offset)
                let receipt = LANMessage.bodyReceived(id: id, offset: Int64(offset))
                switch scenario {
                case .wrongID: try await wire.send(.bodyReceived(id: UUID(), offset: Int64(offset)))
                case .wrongOffset: try await wire.send(.bodyReceived(id: id, offset: Int64(offset + 1)))
                case .earlyCommit: try await wire.send(.committed(id: id, result: .stored))
                case .duplicate:
                    try await wire.send(receipt)
                    try await wire.send(receipt)
                default:
                    try await wire.send(receipt)
                    continue
                }
                await #expect(throws: BackupError.disconnected) { _ = try await result.value }
                return
            }
        }
        guard case .endBody(id) = try await wire.receiveControl(headerTimeout: .seconds(3)) else {
            throw LANError.invalidMessage
        }
        try await wire.send(.committed(id: id, result: .stored))
        #expect(try await result.value == .stored)
        await sender.disconnect()
    }

    @Test(arguments: [false, true])
    func receivingWindowsDrainAfterStorageFailureAndRejectCrossingFrames(crossBoundary: Bool) async throws {
        let (wire, server) = try await connectRawPeer()
        defer { wire.cancel() }
        let receiver = ReceivingLibrary(failFirstWrite: true)
        try await approveRawBatch(count: 2, wire: wire, server: server, receiver: receiver,
                                  ready: .ready(requiresBatch: true, bodyWindow: 196608))
        let block = Data(repeating: 0x77, count: photoChunkSize)
        let photo = descriptor(length: 6 * photoChunkSize)
        for index in 0..<2 {
            let id = UUID()
            try await wire.send(.commit(id: id, photo: photo))
            if crossBoundary {
                try await wire.send(photoChunks: [block, block, block.dropLast()])
                try await wire.send(bytes: Data([1, 2]))
                await #expect(throws: BackupError.disconnected) {
                    _ = try await wire.receiveControl(headerTimeout: .seconds(3))
                }
                return
            }
            try await wire.send(photoChunks: [block, block, block])
            guard case .bodyReceived(id, 196608) = try await wire.receiveControl(headerTimeout: .seconds(3)) else {
                throw LANError.invalidMessage
            }
            if index == 1 { #expect(await receiver.receivedByteCount == 196_608) }
            try await wire.send(photoChunks: [block, block, block])
            try await wire.send(.endBody(id: id))
            let result = try await wire.receiveControl(headerTimeout: .seconds(3))
            if index == 0 {
                guard case .itemError(id, let failure) = result, failure.code == .storage else {
                    throw LANError.invalidMessage
                }
                #expect(await receiver.bytes == nil)
            } else {
                guard case .committed(id, .stored) = result else { throw LANError.invalidMessage }
                #expect(await receiver.bytes == Data(repeating: 0x77, count: 393_216))
            }
        }
        let end = UUID()
        try await wire.send(.finishBatch(id: end, failed: 1))
        guard case .batchFinished(end) = try await wire.receiveControl(headerTimeout: .seconds(3)) else {
            throw LANError.invalidMessage
        }
    }

    enum CommitCase: CaseIterable, Sendable {
        case legacy, unknown, two, four, wrongID, rejectedItem, overLimit
    }

    @Test(arguments: CommitCase.allCases)
    func commitWindowRequiresApprovalAndKeepsVerifiedPrefix(scenario: CommitCase) async throws {
        let (wire, sender) = try await connectRawPeer()
        defer { wire.cancel() }
        let count = scenario == .four ? 4 : 2
        let incorrectReply = scenario == .wrongID
        let serial = scenario == .legacy || scenario == .unknown || scenario == .overLimit
        async let readiness: Void = sender.approve(receiver: ReceivingLibrary(), onBatchOffer: { _ in false })
        let ready = switch scenario {
        case .legacy: #"{"ready":{"requiresBatch":true}}"#
        case .unknown: #"{"ready":{"requiresBatch":true,"commitWindow":99}}"#
        default: #"{"ready":{"requiresBatch":true,"commitWindow":4}}"#
        }
        try await wire.send(JSONDecoder().decode(LANMessage.self, from: Data(ready.utf8)))
        _ = try await wire.receiveControl(headerTimeout: .seconds(3))
        try await readiness
        async let offer = sender.beginBatch(count: count)
        guard case .offerBatch(let batch, _) = try await wire.receiveControl(headerTimeout: .seconds(3)) else {
            throw LANError.invalidMessage
        }
        try await wire.send(.batchDecision(id: batch, accepted: true))
        try #require(try await offer)
        let items = (0..<count).map {
            SourceItemID(String(repeating: String($0), count: scenario == .overLimit ? 56 * 1024 + 1 : 56 * 1024))
        }
        async let run = BackupRunner().run(items: items, source: SmallPhotos(), receiver: sender)
        for _ in items {
            guard case .probe(let id, _) = try await wire.receiveControl(headerTimeout: .seconds(3)) else {
                throw LANError.invalidMessage
            }
            try await wire.send(.presence(id: id, result: .missing))
        }
        var ids: [UUID] = []
        for item in items {
            // An old peer acknowledges each file immediately. A capable peer can defer all replies.
            guard case .commit(let id, _) = try await wire.receiveControl(headerTimeout: .seconds(2)),
                  case .bytes(let bytes) = try await wire.receive(),
                  case .endBody(id) = try await wire.receiveControl(headerTimeout: .seconds(2)) else {
                throw LANError.invalidMessage
            }
            #expect(bytes == Data(item.value.utf8))
            if serial { try await wire.send(.committed(id: id, result: .stored)) }
            else { ids.append(id) }
        }
        for (index, id) in ids.enumerated() {
            if index == 1 && incorrectReply {
                try await wire.send(.committed(id: UUID(), result: .stored))
            } else if index == 0 && scenario == .rejectedItem {
                try await wire.send(.itemError(id: id, failure: LANItemFailure(BackupError.corruptBackup)))
            } else {
                try await wire.send(.committed(id: id, result: .stored))
            }
        }
        let result = await run
        #expect(result.interrupted == incorrectReply)
        #expect(result.failedIndices == (scenario == .rejectedItem ? [0] : []))
        #expect(result.stored == (incorrectReply || scenario == .rejectedItem ? 1 : count))
        #expect(result.pending == (incorrectReply ? count - 1 : 0))
        await sender.disconnect()
    }

    private struct SmallPhotos: PhotoSource {
        func prepare(_ item: SourceItemID) throws -> PreparedPhoto {
            let bytes = Data(item.value.utf8)
            return try PreparedPhoto(displayName: "sample.jpg", byteCount: Int64(bytes.count),
                                     open: { OutgoingBody(bytes) }, discard: {})
        }
    }

    private func connectRawPeer() async throws -> (LANWire, LANSession) {
        let host = try await LANHost.start(identity: TLSIdentity.generate(), advertise: false)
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
        count: Int, wire: LANWire, server: LANSession, receiver: any BackupReceiver,
        ready: LANMessage = .ready(requiresBatch: true)
    ) async throws {
        async let approval: Void = server.approve(receiver: receiver, onBatchOffer: { _ in true })
        try await wire.send(ready)
        guard case .ready(true, _, _, _) = try await wire.receiveControl(headerTimeout: .seconds(5)) else {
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
    private(set) var receivedByteCount = 0
    private(set) var probeCount = 0
    private(set) var commitCount = 0
    private let onChunk: @Sendable () -> Void
    private let rejectedDigest: String?
    private let failFirstWrite: Bool

    init(rejectedDigest: String? = nil, failFirstWrite: Bool = false, onChunk: @escaping @Sendable () -> Void = {}) {
        self.rejectedDigest = rejectedDigest
        self.failFirstWrite = failFirstWrite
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
            if failFirstWrite && commitCount == 1 { throw BackupError.storage("fixture") }
            received.append(bytes)
            receivedByteCount += bytes.count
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
    private let finishes = AsyncStream<Void>.makeStream()

    func append(_ update: LANBatchUpdate) {
        values.append(update)
        if update.isFinished { finishes.continuation.yield(()) }
    }

    func waitForFinish() async throws {
        try await before(.seconds(5)) { [finishes] in
            var reader = finishes.stream.makeAsyncIterator()
            _ = await reader.next()
        }
    }
}

private actor PhotoStages {
    private(set) var values: [PhotoTransferProgress?] = []
    func append(_ update: PhotoTransferProgress?) { values.append(update) }
}

private actor OutgoingBody: PhotoBody {
    let data: Data
    let failureOffset: Int?
    let readLimit: Int
    var offset = 0

    init(_ data: Data, failureOffset: Int? = nil, readLimit: Int = photoChunkSize) {
        self.readLimit = readLimit
        self.data = data
        self.failureOffset = failureOffset
    }

    func read(maxBytes: Int) throws -> Data? {
        if let failureOffset, offset >= failureOffset { throw BackupError.sourceUnavailable }
        guard offset < data.count else { return nil }
        let length = min(maxBytes, readLimit, data.count - offset)
        defer { offset += length }
        return data.subdata(in: offset..<(offset + length))
    }

    func close() {}
}
#endif
