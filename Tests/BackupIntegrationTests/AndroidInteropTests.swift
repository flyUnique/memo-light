#if os(macOS)
import BackupCore
@testable import BackupLAN
import BackupSources
import BackupStorage
import Foundation
import Network
import Testing

struct AndroidInteropTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEMOLIGHT_ANDROID_INTEROP_DIR"] != nil), .timeLimit(.minutes(2)))
    func kotlinClientCanRejectSendReceiveAndReplay() async throws {
        let environment = ProcessInfo.processInfo.environment
        let root = URL(fileURLWithPath: try #require(environment["MEMOLIGHT_ANDROID_INTEROP_DIR"]))
        let photo = URL(fileURLWithPath: try #require(environment["MEMOLIGHT_ANDROID_INTEROP_PHOTO"]))
        let library = try FileBackupRepository(root: root.appendingPathComponent("MacLibrary"))
        let identity = try TLSIdentity.generate()
        let host: LANHost
        switch environment["MEMOLIGHT_ANDROID_INTEROP_CHANNEL"] {
        case "tailscale":
            host = try await LANHost.start(identity: identity, route: .tailscale(host: "fd7a:115c:a1e0::2"),
                                           tailscaleLoopbackTest: true)
        case "relay":
            let relayPort = try #require(environment["MEMOLIGHT_TEST_RELAY_PORT"].flatMap { UInt16($0) })
            let accessKey = try #require(environment["MEMOLIGHT_RELAY_ACCESS_KEY"])
            let certificate = URL(fileURLWithPath: try #require(environment["MEMOLIGHT_TEST_RELAY_CA"]))
            host = try await LANHost.start(identity: identity, route: .relay(host: "localhost", port: relayPort),
                                           relayAccessKey: accessKey, relayTrustAnchor: Data(contentsOf: certificate))
        case "lan-device":
            host = try await LANHost.start(identity: identity, advertise: true)
        default:
            host = try await LANHost.start(identity: identity, advertise: false)
        }
        guard case .hostPort(_, let port) = await host.loopbackEndpoint else { throw LANError.networkUnavailable }
        // The isolated test directory is owned by the test launcher. Do not print the invitation.
        let parameters = root.appendingPathComponent("invitation")
        try Data("\(host.invitation.qrPayload)\n\(port.rawValue)\n".utf8).write(to: parameters, options: [.atomic])
        defer { try? FileManager.default.removeItem(at: parameters) }
        let session = try await host.accept()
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
            #expect(try await library.list().records.count == 1)
        } catch {
            await session.disconnect()
            throw error
        }
        await session.disconnect()
    }
}
#endif
