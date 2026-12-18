#if os(macOS)
import BackupCore
@testable import BackupLAN
import BackupSources
import BackupStorage
import Foundation
import Network
import Testing

struct AndroidInteropTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEMOLIGHT_ANDROID_INTEROP_HOST"] == "android"),
          .timeLimit(.minutes(2)))
    func swiftClientCanRejectSendReceiveAndReplayWithAndroidHost() async throws {
        let environment = ProcessInfo.processInfo.environment
        let root = URL(fileURLWithPath: try #require(environment["MEMOLIGHT_ANDROID_INTEROP_DIR"]))
        let photo = URL(fileURLWithPath: try #require(environment["MEMOLIGHT_ANDROID_INTEROP_PHOTO"]))
        let fields = try await published(root.appendingPathComponent("invitation")).split(whereSeparator: \.isNewline)
        let payload = String(try #require(fields.first))
        let channel = environment["MEMOLIGHT_ANDROID_INTEROP_CHANNEL"]
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: fields.dropFirst().first
            .flatMap { UInt16($0) }.flatMap(NWEndpoint.Port.init(rawValue:)) ?? .any)
        let session: LANSession
        let offset = environment["MEMOLIGHT_INTEROP_FAST_CLOCK"] == "1" ? 300.0 : 0.0
        let now: @Sendable () -> Date = { Date().addingTimeInterval(offset) }
        switch channel {
        case "nearby":
            session = try await LANSession.connect(nearby: NearbyOffer.forJoin(payload), endpoint: endpoint, now: now)
        case "bluetooth":
            session = try await LANSession.connect(nearby: NearbyOffer(encoded: payload), loopback: endpoint)
        case "tailscale":
            session = try await LANSession.connect(invitation: LANInvitation(qrPayload: payload), relayTrustAnchor: nil,
                                                   tailscaleLoopbackTest: true)
        case "relay":
            let certificate = URL(fileURLWithPath: try #require(environment["MEMOLIGHT_TEST_RELAY_CA"]))
            session = try await LANSession.connect(invitation: LANInvitation(qrPayload: payload),
                                                   relayTrustAnchor: Data(contentsOf: certificate))
        case "lan-device":
            session = try await LANSession.connect(invitation: LANInvitation(qrPayload: payload))
        default:
            session = try await LANSession.connect(invitation: LANInvitation.forJoin(payload), endpoint: endpoint, now: now)
        }

        do {
            if channel == "nearby" || channel == "bluetooth" {
                let peerCode = try await published(root.appendingPathComponent("host-verification")).trimmingCharacters(in: .whitespacesAndNewlines)
                #expect(!peerCode.isEmpty && peerCode == session.nearbyVerificationCode)
            }
            let library = try FileBackupRepository(root: root.appendingPathComponent("SwiftLibrary"))
            let received = AsyncStream<LANBatchUpdate>.makeStream()
            let monitor = Task {
                await session.waitForDisconnect()
                received.continuation.finish()
            }
            defer { monitor.cancel(); received.continuation.finish() }
            try await session.approve(receiver: library, onBatchOffer: { $0 == 1 }) { update in
                if update.isFinished { received.continuation.yield(update) }
            }
            #expect(try await session.beginBatch(count: 2) == false)
            let source = FilePhotoSource(files: [photo])
            let first = try await send(source, on: session)
            #expect(first.stored == 1 && first.skipped == 0)
            var updates = received.stream.makeAsyncIterator()
            let incoming = try #require(await updates.next())
            #expect(incoming.stored == 1 && incoming.failed == 0)
            let replay = try await send(source, on: session)
            #expect(replay.stored == 0 && replay.skipped == 1)
            let incomingReplay = try #require(await updates.next())
            #expect(incomingReplay.stored == 0 && incomingReplay.skipped == 1)
            let records = try await library.list().records
            let record = try #require(records.first)
            #expect(records.count == 1)
            #expect(try Data(contentsOf: record.fileURL, options: .mappedIfSafe) == Data(contentsOf: photo, options: .mappedIfSafe))
        } catch {
            await session.disconnect()
            throw error
        }
        await session.disconnect()
    }

    private func published(_ url: URL) async throws -> String {
        let start = ContinuousClock.now
        while start.duration(to: .now) < .seconds(45) {
            if FileManager.default.fileExists(atPath: url.path) { return try String(contentsOf: url, encoding: .utf8) }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw LANError.timedOut
    }

    private func send(_ source: FilePhotoSource, on session: LANSession) async throws -> BackupProgress {
        try #require(try await session.beginBatch(count: 1))
        let progress = await BackupRunner().run(items: source.itemIDs, source: source, receiver: session)
        try #require(!progress.interrupted && progress.failures.isEmpty)
        try await session.finishBatch(failed: 0)
        return progress
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEMOLIGHT_ANDROID_INTEROP_DIR"] != nil), .timeLimit(.minutes(2)))
    func kotlinClientCanRejectSendReceiveAndReplay() async throws {
        let environment = ProcessInfo.processInfo.environment
        let root = URL(fileURLWithPath: try #require(environment["MEMOLIGHT_ANDROID_INTEROP_DIR"]))
        let photo = URL(fileURLWithPath: try #require(environment["MEMOLIGHT_ANDROID_INTEROP_PHOTO"]))
        let library = try FileBackupRepository(root: root.appendingPathComponent("MacLibrary"))
        let identity = try TLSIdentity.generate()
        let host: LANHost
        let channel = environment["MEMOLIGHT_ANDROID_INTEROP_CHANNEL"]
        switch channel {
        case "tailscale":
            host = try await LANHost.start(identity: identity, route: .tailscale(host: "fd7a:115c:a1e0::2"),
                                           tailscaleLoopbackTest: true)
        case "relay":
            let relayPort = try #require(environment["MEMOLIGHT_TEST_RELAY_PORT"].flatMap { UInt16($0) })
            let accessKey = try #require(environment["MEMOLIGHT_RELAY_ACCESS_KEY"])
            let certificate = URL(fileURLWithPath: try #require(environment["MEMOLIGHT_TEST_RELAY_CA"]))
            host = try await LANHost.start(identity: identity, route: .relay(host: "localhost", port: relayPort),
                                           relayAccessKey: accessKey, relayTrustAnchor: Data(contentsOf: certificate))
        case "lan-device", "wechat":
            host = try await LANHost.start(identity: identity, advertise: true)
        default:
            host = try await LANHost.start(identity: identity, advertise: false)
        }
        guard case .hostPort(_, let port) = await host.loopbackEndpoint else { throw LANError.networkUnavailable }
        let payload: String
        if channel == "nearby" {
            await host.allowNearby()
            payload = host.nearbyOffer(psm: 129).encoded
        } else if channel == "wechat" {
            payload = try #require(host.miniProgramPayload)
        } else {
            payload = host.invitation.qrPayload
        }
        // The isolated test directory is owned by the test launcher. Do not print the invitation.
        let parameters = root.appendingPathComponent("invitation")
        try Data("\(payload)\n\(port.rawValue)\n".utf8).write(to: parameters, options: [.atomic])
        defer { try? FileManager.default.removeItem(at: parameters) }
        let session = try await host.accept()
        if channel == "nearby" { try #require(session.nearbyVerificationCode != nil) }
        do {
            let received = AsyncStream<LANBatchUpdate>.makeStream()
            let monitor = Task {
                await session.waitForDisconnect()
                received.continuation.finish()
            }
            defer { monitor.cancel(); received.continuation.finish() }
            try await session.approve(receiver: library, onBatchOffer: { $0 == 1 }) { update in
                if update.isFinished { received.continuation.yield(update) }
            }
            if channel == "wechat" {
                // The client holds its first encrypted offer until it sees ours.
                _ = try await published(root.appendingPathComponent("offering"))
                await #expect(throws: LANError.sessionBusy) { try await session.beginBatch(count: 1) }
            }
            var batches = received.stream.makeAsyncIterator()
            let original = try #require(await batches.next())
            #expect(original.stored == 1 && original.failed == 0)
            #expect(try await session.beginBatch(count: 2) == false)
            try #require(try await session.beginBatch(count: 1))
            let source = FilePhotoSource(files: [photo])
            let result = await BackupRunner().run(items: source.itemIDs, source: source, receiver: session)
            try #require(result.stored == 1 && !result.interrupted)
            try await session.finishBatch(failed: 0)
            let replay = try #require(await batches.next())
            #expect(replay.skipped == 1 && replay.stored == 0)
            if channel == "wechat" {
                let resend = try await send(source, on: session)
                #expect(resend.skipped == 1 && resend.stored == 0)
                let record = try #require(try await library.list().records.first)
                #expect(try Data(contentsOf: record.fileURL) == Data(contentsOf: photo))
            }
            #expect(try await library.list().records.count == 1)
        } catch {
            await session.disconnect()
            throw error
        }
        await session.disconnect()
    }
}
#endif
