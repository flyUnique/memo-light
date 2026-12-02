#if os(macOS)
import BackupCore
@testable import BackupLAN
import BackupSources
import BackupStorage
import Darwin
import Foundation
import Testing

struct BackupReplayTests {
    enum Device: CaseIterable { case mac, iPhone }

    enum Connection: CaseIterable {
        case local, tailnet

        func connect() async throws -> (LANSession, LANSession) {
            let identity = try TLSIdentity.generate()
            switch self {
            case .local:
                let host = try await LANHost.start(identity: identity, advertise: false)
                async let accepting = host.accept()
                let client = try await LANSession.connect(invitation: host.invitation, endpoint: host.loopbackEndpoint)
                return try await (accepting, client)
            case .tailnet:
                // Real explicit-port TLS on loopback so the test does not require a tailnet.
                let host = try await LANHost.start(identity: identity, route: .tailscale(host: "100.64.10.20"),
                                                   tailscaleLoopbackTest: true)
                let invitation = try LANInvitation(qrPayload: host.invitation.qrPayload)
                async let accepting = host.accept()
                let client = try await LANSession.connect(invitation: invitation, relayTrustAnchor: nil,
                                                          tailscaleLoopbackTest: true)
                return try await (accepting, client)
            }
        }
    }

    @Test(arguments: Device.allCases, Connection.allCases)
    func reconnectAfterCommitPreservesTheOriginalAndFinishesTheBatch(sender: Device, connection: Connection) async throws {
        try await verifyReplay(sender: sender, connect: connection.connect)
    }

    @Test(arguments: Connection.allCases)
    func eitherDeviceCanSendOnTheSamePairing(connection: Connection) async throws {
        try await verifyRoundTrip(sessions: connection.connect())
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEMOLIGHT_TEST_BONJOUR"] == "1"))
    func eitherDeviceCanSendThroughAdvertisedBonjour() async throws {
        let host = try await LANHost.start(identity: TLSIdentity.generate(), advertise: true)
        async let accepting = host.accept()
        let joining = try await LANSession.connect(invitation: host.invitation)
        try await verifyRoundTrip(sessions: (accepting, joining))
    }

    @Test func nearbySessionRetainsDualApprovalAndBidirectionalReplay() async throws {
        let host = try await LANHost.start(identity: TLSIdentity.generate(), advertise: false)
        await host.allowNearby()
        let peer = try await LANSession.connect(nearby: host.nearbyOffer(psm: 129), loopback: host.loopbackEndpoint)
        let mac = try await host.accept()
        #expect(mac.nearbyVerificationCode != nil)
        #expect(mac.nearbyVerificationCode == peer.nearbyVerificationCode)
        try await verifyRoundTrip(sessions: (mac, peer))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEMOLIGHT_BENCHMARK_PHOTO"] != nil))
    func benchmarkLargePhotoOverLoopback() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["MEMOLIGHT_BENCHMARK_PHOTO"])
        let file = URL(fileURLWithPath: path)
        guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 else {
            throw BackupError.sourceUnavailable
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let macLibrary = try FileBackupRepository(root: root.appendingPathComponent("Mac"))
        let phoneLibrary = try FileBackupRepository(root: root.appendingPathComponent("iPhone"))
        let (mac, phone) = try await Connection.local.connect()
        do {
            let macEvents = PhotoEvents()
            let phoneEvents = PhotoEvents()
            async let macApproval: Void = mac.approve(
                receiver: macLibrary, onBatchOffer: { $0 == 1 }, onPhotoProgress: { await macEvents.append($0) }
            )
            try await phone.approve(
                receiver: phoneLibrary, onBatchOffer: { $0 == 1 }, onPhotoProgress: { await phoneEvents.append($0) }
            )
            try await macApproval
            for (phase, sender, expectedStored) in [("forward", mac, 1), ("reverse", phone, 1), ("replay", mac, 0)] {
                let outgoing = PhotoEvents()
                let incoming = sender === mac ? phoneEvents : macEvents
                let duration = try await ContinuousClock().measure {
                    let progress = try await transfer(files: [file], from: sender, onPhotoProgress: { await outgoing.append($0) })
                    try #require(!progress.interrupted && progress.failures.isEmpty && progress.pending == 0)
                    try #require(progress.stored == expectedStored && progress.skipped == 1 - expectedStored)
                }
                let sent = await outgoing.take()
                let received = await incoming.take()
                #expect(Array(sent.prefix(3)) == [.preparing, .hashing, .checkingExisting])
                #expect(received.first == .checkingExisting)
                #expect(sent.last == .some(nil) && received.last == .some(nil))
                if expectedStored == 1 {
                    #expect(received.contains(.waitingForOriginal))
                    for events in [sent, received] {
                        let bytes = events.compactMap { event -> Int64? in
                            guard case .transferring(let count, let total) = event else { return nil }
                            #expect(total == Int64(size))
                            return count
                        }
                        #expect(bytes.first == 0 && bytes.last == Int64(size))
                        #expect(bytes.count >= (size > photoChunkSize ? 3 : 2))
                        #expect(zip(bytes, bytes.dropFirst()).allSatisfy { $0 < $1 })
                        #expect(events.dropLast().last == .finalizing(totalBytes: Int64(size)))
                    }
                } else {
                    #expect(sent == [.preparing, .hashing, .checkingExisting, nil])
                    #expect(received == [.checkingExisting, nil])
                }
                var usage = rusage()
                try #require(getrusage(RUSAGE_SELF, &usage) == 0)
                print("Loopback \(phase) bytes=\(size) elapsed=\(duration) processPeakRSSBytes=\(usage.ru_maxrss) \(await outgoing.timings())")
            }
            let macInventory = try await macLibrary.list()
            let phoneInventory = try await phoneLibrary.list()
            #expect(macInventory.unreadableCount == 0 && phoneInventory.unreadableCount == 0)
            #expect(macInventory.records.count == 1 && phoneInventory.records.count == 1)
            #expect(macInventory.records.first?.photo == phoneInventory.records.first?.photo)
        } catch {
            await mac.disconnect()
            throw error
        }
        await mac.disconnect()
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEMOLIGHT_BENCHMARK_SMALL_DIRECTORY"] != nil))
    func benchmarkSmallPhotoBatch() async throws {
        let environment = ProcessInfo.processInfo.environment
        let path = try #require(environment["MEMOLIGHT_BENCHMARK_SMALL_DIRECTORY"])
        let files = try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: path),
                                                               includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "jpg" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        try #require(files.count > 1)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let senderLibrary = try FileBackupRepository(root: root.appendingPathComponent("Sender"))
        let receiverLibrary = try FileBackupRepository(root: root.appendingPathComponent("Receiver"))
        let route = environment["MEMOLIGHT_TEST_RELAY_PORT"] == nil ? "lan" : "relay"
        let (sender, receiver) = try await (route == "lan" ? Connection.local.connect() : TestRelay().connect())
        do {
            let count = files.count
            async let senderApproval: Void = sender.approve(receiver: senderLibrary, onBatchOffer: { $0 == count })
            try await receiver.approve(receiver: receiverLibrary, onBatchOffer: { $0 == count })
            try await senderApproval
            for (phase, stored) in [("first", count), ("replay", 0)] {
                let events = PhotoEvents()
                let duration = try await ContinuousClock().measure {
                    let result = try await transfer(files: files, from: sender, onPhotoProgress: { await events.append($0) })
                    try #require(!result.interrupted && result.failures.isEmpty)
                    try #require(result.stored == stored && result.skipped == count - stored)
                }
                print("Small photos \(route) \(phase) count=\(count) elapsed=\(duration) \(await events.timings())")
            }
            #expect(try await receiverLibrary.list().records.count == count)
        } catch {
            await sender.disconnect()
            throw error
        }
        await sender.disconnect()
    }

    private struct TestRelay {
        let port: UInt16
        let key: String
        let anchor: Data
        var route: BackupAccessRoute { .relay(host: "localhost", port: port) }

        // scripts/test-relay.sh provisions an isolated relay and a temporary test CA.
        init() throws {
            let environment = ProcessInfo.processInfo.environment
            port = try #require(environment["MEMOLIGHT_TEST_RELAY_PORT"].flatMap(UInt16.init))
            key = try #require(environment["MEMOLIGHT_RELAY_ACCESS_KEY"])
            let anchorFile = try #require(environment["MEMOLIGHT_TEST_RELAY_CA"])
            anchor = try Data(contentsOf: URL(fileURLWithPath: anchorFile))
        }

        func connect() async throws -> (LANSession, LANSession) {
            let host = try await LANHost.start(identity: TLSIdentity.generate(), route: route, relayAccessKey: key,
                                               relayTrustAnchor: anchor)
            do {
                let invitation = try LANInvitation(qrPayload: host.invitation.qrPayload)
                #expect(invitation.accessRoute == route)
                async let accepting = host.accept()
                let client = try await LANSession.connect(invitation: invitation, relayTrustAnchor: anchor)
                return try await (accepting, client)
            } catch {
                await host.cancel()
                throw error
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEMOLIGHT_TEST_RELAY_PORT"] != nil),
          arguments: Device.allCases)
    func relayReconnectVerifiesTheSameFiles(sender: Device) async throws {
        try await verifyReplay(sender: sender, connect: TestRelay().connect)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEMOLIGHT_TEST_RELAY_PORT"] != nil))
    func eitherDeviceCanSendThroughOneRelayTunnel() async throws {
        try await verifyRoundTrip(sessions: TestRelay().connect())
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEMOLIGHT_TEST_RELAY_PORT"] != nil))
    func relayRequiresTrustedServiceAndPinnedDevice() async throws {
        let relay = try TestRelay()
        let identity = try TLSIdentity.generate()
        await #expect(throws: LANError.self) {
            _ = try await LANHost.start(identity: identity, route: relay.route,
                                        relayAccessKey: relay.key)
        }
        let host = try await LANHost.start(identity: identity, route: relay.route,
                                           relayAccessKey: relay.key, relayTrustAnchor: relay.anchor)
        let invitation = host.invitation
        let incorrect = LANInvitation(id: invitation.id, token: invitation.token, fingerprint: Data(repeating: 0, count: 32),
                                      expiresAt: invitation.expiresAt, destination: invitation.destination)
        await #expect(throws: LANError.authenticationFailed) {
            _ = try await LANSession.connect(invitation: incorrect, relayTrustAnchor: relay.anchor)
        }
        await host.cancel()
    }

    private func verifyReplay(sender: Device, connect: () async throws -> (LANSession, LANSession)) async throws {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let library = temporary.appendingPathComponent("Memolight")
        let first = temporary.appendingPathComponent("first.png")
        let next = temporary.appendingPathComponent("next.png")
        let renamed = temporary.appendingPathComponent("renamed.png")
        let firstBytes = try self.firstImage()
        let nextBytes = try self.secondImage()
        try firstBytes.write(to: first)
        try nextBytes.write(to: next)
        let repository = try FileBackupRepository(root: library)

        let interrupted = try await send(files: [first, next], to: repository, from: sender, sessions: connect(), dropAcknowledgement: true)
        #expect(interrupted.interrupted)
        #expect(interrupted.pending == 2)
        #expect(try await repository.list().records.map(\.photo.displayName) == ["first.png"])

        try FileManager.default.copyItem(at: first, to: renamed)
        let reopened = try FileBackupRepository(root: library)
        let retry = try await send(files: [renamed, next], to: reopened, from: sender, sessions: connect())
        #expect(!retry.interrupted)
        #expect(retry.skipped == 1)
        #expect(retry.stored == 1)
        #expect(retry.failures.isEmpty)
        let inventory = try await reopened.list()
        #expect(inventory.unreadableCount == 0)
        #expect(inventory.records.map(\.photo.displayName) == ["first.png", "next.png"])
        #expect(try inventory.records.map { try Data(contentsOf: $0.fileURL) } == [firstBytes, nextBytes])
        #expect(try Data(contentsOf: first) == firstBytes)
        #expect(try Data(contentsOf: next) == nextBytes)
    }

    private func send(
        files: [URL], to repository: FileBackupRepository, from device: Device, sessions: (LANSession, LANSession),
        dropAcknowledgement: Bool = false
    ) async throws -> BackupProgress {
        let (server, client) = sessions
        let sender = device == .mac ? server : client
        let recipient = device == .mac ? client : server
        do {
            async let approval: Void = recipient.approve(
                receiver: repository, onBatchOffer: { $0 == files.count },
                onBatchUpdate: { update in
                    // This callback runs after publication and before the receipt is sent.
                    if dropAcknowledgement, update.stored == 1 { await recipient.disconnect() }
                }
            )
            try await sender.approve(receiver: repository, onBatchOffer: { _ in false })
            try await approval
            let progress = try await transfer(files: files, from: sender)
            await sender.disconnect()
            return progress
        } catch {
            await sender.disconnect()
            throw error
        }
    }

    private func transfer(
        files: [URL], from sender: LANSession, onPhotoProgress: PhotoProgressObserver? = nil
    ) async throws -> BackupProgress {
        try #require(try await sender.beginBatch(count: files.count))
        let source = FilePhotoSource(files: files)
        let progress = await BackupRunner().run(
            items: source.itemIDs, source: source, receiver: sender, onPhotoProgress: onPhotoProgress
        )
        if !progress.interrupted { try await sender.finishBatch(failed: progress.failures.count) }
        return progress
    }

    private func verifyRoundTrip(sessions: (LANSession, LANSession)) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let macLibrary = try FileBackupRepository(root: root.appendingPathComponent("Mac"))
        let phoneLibrary = try FileBackupRepository(root: root.appendingPathComponent("iPhone"))
        let fromMac = root.appendingPathComponent("from-mac.png")
        let fromPhone = root.appendingPathComponent("from-phone.png")
        let firstBytes = try self.firstImage()
        let nextBytes = try self.secondImage()
        try firstBytes.write(to: fromMac)
        try nextBytes.write(to: fromPhone)

        let (mac, phone) = sessions
        do {
            async let macApproval: Void = mac.approve(receiver: macLibrary, onBatchOffer: { $0 == 1 })
            try await phone.approve(receiver: phoneLibrary, onBatchOffer: { $0 == 1 })
            try await macApproval
            // Decline an offer, then send from the opposite device without creating another invitation.
            #expect(try await mac.beginBatch(count: 2) == false)
            let forward = try await transfer(files: [fromPhone], from: phone)
            let reverse = try await transfer(files: [fromMac], from: mac)
            let repeatBatch = try await transfer(files: [fromPhone], from: phone)
            #expect(forward.stored == 1 && reverse.stored == 1)
            #expect(repeatBatch.stored == 0 && repeatBatch.skipped == 1)
            let macCopies = try await macLibrary.list().records
            let phoneCopies = try await phoneLibrary.list().records
            #expect(try macCopies.map { try Data(contentsOf: $0.fileURL) } == [nextBytes])
            #expect(try phoneCopies.map { try Data(contentsOf: $0.fileURL) } == [firstBytes])
        } catch {
            await mac.disconnect()
            throw error
        }
        await mac.disconnect()
    }

    private func firstImage() throws -> Data {
        try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAACklEQVR4nGNgAAIAAAUAAXpeqz8AAAAASUVORK5CYII="))
    }

    private func secondImage() throws -> Data {
        try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAYAAAD0In+KAAAADklEQVR4nGP4z8DwHwQBEPgD/U6VwW8AAAAASUVORK5CYII="))
    }
}

private actor PhotoEvents {
    private var events: [PhotoTransferProgress?] = []
    private var previous: (Stage, ContinuousClock.Instant)?
    private var durations: [Stage: Duration] = [:]

    private enum Stage: String, CaseIterable {
        case preparation, presence, transfer, commit

        init?(_ event: PhotoTransferProgress?) {
            switch event {
            case .preparing, .hashing: self = .preparation
            case .checkingExisting: self = .presence
            case .transferring: self = .transfer
            case .finalizing: self = .commit
            case .waitingForOriginal, nil: return nil
            }
        }
    }

    func append(_ event: PhotoTransferProgress?) {
        let now = ContinuousClock.now
        if let (stage, start) = previous {
            durations[stage, default: .zero] += start.duration(to: now)
        }
        previous = Stage(event).map { ($0, now) }
        events.append(event)
    }

    func take() -> [PhotoTransferProgress?] {
        defer { events.removeAll() }
        return events
    }

    func timings() -> String {
        Stage.allCases.map { "\($0.rawValue)=\(durations[$0, default: .zero])" }.joined(separator: " ")
    }
}
#endif
