#if os(macOS)
@testable import BackupAppModel
import BackupCore
@testable import BackupLAN
import Foundation
import Testing

@MainActor
struct BackupModelTests {
    @Test
    func disconnectWhileAwaitingApprovalPreservesPendingSelection() async throws {
        let model = BackupModel()
        let review = BatchReview()
        let peer = try await pairSender(model) { await review.decide($0) }
        model.select(items: [SourceItemID("one")], source: DelayedSource())
        model.send()
        try await waitUntil { await review.offeredCount == 1 }
        await peer.disconnect()
        try await waitUntil { !model.hasSession && !model.isRunning }
        #expect(model.sendPhase == .interrupted)
        #expect(model.progress?.pending == 1)
        #expect(model.selectionCount == 1)
    }

    @Test
    func delayedOriginalFromDisconnectedSessionDoesNotBlockTheNextBatch() async throws {
        let model = BackupModel()
        let source = DelayedSource()
        let peer = try await pairSender(model) { _ in true }
        model.select(items: [SourceItemID("one")], source: source)
        model.send()
        try await waitUntil { await source.isWaiting }
        model.disconnect()
        #expect(!model.isRunning)
        try await before(.seconds(5)) { await peer.waitForDisconnect() }

        let review = BatchReview()
        let nextPeer = try await pairSender(model) { await review.decide($0) }
        model.select(items: [SourceItemID("two"), SourceItemID("three")], source: source)
        model.send()
        try await waitUntil { await review.offeredCount == 2 }
        #expect(await source.isWaiting)
        #expect(model.sendPhase == .awaitingAcceptance)
        #expect(model.progress?.total == 2)
        await source.finish()
        await review.decline()
        try await waitUntil { !model.isRunning }
        #expect(model.progress == nil)
        #expect(model.selectionCount == 2)
        #expect(model.notice?.contains("接收端") == true)
        await nextPeer.disconnect()
    }

    @Test
    func closingReceiverDuringReviewReleasesItsFolderAndRestoresTheAuthorizedLocation() async throws {
        let modelID = "MemolightTest." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: modelID))
        defer { preferences.removePersistentDomain(forName: modelID) }
        let model = BackupModel(preferences: preferences)
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let other = base.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        model.useBackupFolder(base)
        let authorized = try #require(model.folder)

        let (server, peer) = try await connect(direction: .iphoneToMac)
        model.setSession(server)
        model.approve()
        try await peer.approve()
        try await waitUntil { model.isReady }
        let offer = Task { try await peer.beginBatch(count: 1) }
        try await waitUntil { model.incomingCount == 1 }
        model.useBackupFolder(other)
        #expect(model.folder == authorized)
        #expect(!FileManager.default.fileExists(atPath: other.appendingPathComponent("Memolight").path))
        model.closeWindow()
        #expect(model.folder == nil)
        #expect(model.incomingCount == nil)
        #expect(!model.hasSession)
        try await before(.seconds(5)) { await peer.waitForDisconnect() }
        _ = await offer.result

        let reopened = BackupModel(preferences: preferences)
        await reopened.load()
        #expect(reopened.folder?.resolvingSymlinksInPath() == authorized.resolvingSymlinksInPath())
        reopened.closeWindow()
    }

    private func pairSender(
        _ model: BackupModel, onOffer: @escaping @Sendable (Int) async -> Bool
    ) async throws -> LANSession {
        let (server, peer) = try await connect(direction: .macToIPhone)
        model.setSession(server)
        model.approve()
        try await peer.approve(receiver: UnusedReceiver(), onBatchOffer: onOffer)
        try await waitUntil { model.isReady }
        return peer
    }

    private func connect(direction: BackupDirection) async throws -> (LANSession, LANSession) {
        let host = try await LANHost.start(direction: direction, identity: TLSIdentity.generate(), advertise: false)
        async let accepting = host.accept()
        let peer = try await LANSession.connect(invitation: host.invitation, endpoint: host.loopbackEndpoint)
        let server = try await accepting
        return (server, peer)
    }

    private func waitUntil(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(await condition()) {
            if ContinuousClock.now >= deadline { throw TestTimeout() }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

private struct TestTimeout: Error {}

private actor BatchReview {
    private(set) var offeredCount: Int?
    private let decisions = AsyncStream<Bool>.makeStream()

    func decide(_ count: Int) async -> Bool {
        offeredCount = count
        var iterator = decisions.stream.makeAsyncIterator()
        return await iterator.next() ?? false
    }

    func decline() {
        decisions.continuation.yield(false)
        decisions.continuation.finish()
    }
}

private actor DelayedSource: PhotoSource {
    var isWaiting: Bool { waiting != nil }
    private var waiting: CheckedContinuation<PreparedPhoto, any Error>?

    func prepare(_ item: SourceItemID) async throws -> PreparedPhoto {
        try await withCheckedThrowingContinuation { waiting = $0 }
    }

    func finish() {
        waiting?.resume(throwing: BackupError.sourceUnavailable)
        waiting = nil
    }
}

private struct UnusedReceiver: BackupReceiver {
    func probe(_ photo: PhotoDescriptor) async throws -> PhotoPresence { throw BackupError.sourceUnavailable }
    func commit(_ photo: PhotoDescriptor, body: any PhotoBody) async throws -> PhotoCommit {
        throw BackupError.sourceUnavailable
    }
}
#endif
