#if os(macOS)
@testable import BackupAppModel
import BackupCore
@testable import BackupLAN
import BackupStorage
import Foundation
import Testing

@MainActor
struct BackupModelTests {
    private let settings: TestSettings

    init() throws {
        settings = try TestSettings()
    }

    @Test
    func explicitChannelsRequireValidConnectionSettings() throws {
        let model = settings.makeModel()
        #expect(try model.channelForm.route() == .localNetwork)
        model.channelForm.channel = .tailscale
        model.startPairing(.iphoneToMac)
        #expect(!model.isBusy && model.invitation == nil && model.notice != nil)
        model.channelForm.tailscaleHost = " 100.67.1.2 "
        #expect(try model.channelForm.route() == .tailscale(host: "100.67.1.2"))

        model.channelForm.channel = .relay
        model.channelForm.relayHost = "relay.example.com"
        let testKey = String(repeating: "A0", count: 32)
        model.channelForm.relayAccessKey = testKey
        #expect(try model.channelForm.route() == .relay(host: "relay.example.com", port: 443))
        model.channelForm.relayPort = "70000"
        #expect(model.channelForm.relayAccessKey.isEmpty)
        model.startPairing(.iphoneToMac)
        #expect(model.notice?.contains("TLS 端口") == true)
        #expect(!model.isBusy && model.activeChannel == nil)
        model.channelForm.relayPort = "8443"
        model.channelForm.relayAccessKey = testKey
        model.channelForm.relayHost = "other.example.com"
        #expect(model.channelForm.relayAccessKey.isEmpty)
        model.channelForm.relayAccessKey = testKey
        model.channelForm.channel = .localNetwork
        #expect(model.channelForm.relayAccessKey.isEmpty)
        model.channelForm.channel = .relay
        model.channelForm.relayAccessKey = testKey
        model.closeWindow()
        #expect(model.channelForm.relayAccessKey.isEmpty)
        #expect(settings.makeModel().channelForm.channel == .localNetwork)
    }

    @Test
    func aSessionShowsItsInvitedChannelUntilDisconnect() async throws {
        let model = settings.makeModel()
        let (server, peer) = try await connect(direction: .iphoneToMac)
        model.setSession(server, channel: .relay)
        #expect(model.activeChannel == .relay && model.isDirectionLocked)
        #expect(!model.isReady)
        model.disconnect()
        #expect(model.activeChannel == nil && !model.isDirectionLocked)
        try await before(.seconds(5)) { await peer.waitForDisconnect() }
    }

    @Test
    func disconnectWhileAwaitingApprovalPreservesPendingSelection() async throws {
        let model = settings.makeModel()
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
        let model = settings.makeModel()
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
        let model = settings.makeModel()
        let base = settings.directory
        let other = base.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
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

        let reopened = settings.makeModel()
        await reopened.load()
        #expect(reopened.folder?.resolvingSymlinksInPath() == authorized.resolvingSymlinksInPath())
        reopened.closeWindow()
    }

    @Test
    func legacyFolderAndLastDirectionSurviveReopening() async throws {
        let bookmark = try settings.directory.bookmarkData(options: .withSecurityScope)
        settings.preferences.set(bookmark, forKey: "backupFolder")
        let model = settings.makeModel()
        await model.load()
        let folder = try #require(model.folder)
        let expectedFolder = settings.directory.appendingPathComponent("Memolight", isDirectory: true)
        #expect(folder.resolvingSymlinksInPath() == expectedFolder.resolvingSymlinksInPath())
        #expect(settings.preferences.data(forKey: "backupFolder") == nil)
        #expect(model.preferredDirection == .iphoneToMac)
        model.setPreferredDirection(.macToIPhone)
        #expect(model.preferredDirection == .macToIPhone)
        model.closeWindow()

        let reopened = settings.makeModel()
        await reopened.load()
        #expect(reopened.preferredDirection == .macToIPhone)
        #expect(reopened.direction == nil)
        #expect(reopened.folder?.resolvingSymlinksInPath() == folder.resolvingSymlinksInPath())
        reopened.closeWindow()
    }

    @Test
    func failedMigrationKeepsLegacyBookmarkAndSelection() async throws {
        let bookmark = try settings.directory.bookmarkData(options: .withSecurityScope)
        settings.preferences.set(bookmark, forKey: "backupFolder")
        let invalid = Data("damaged database".utf8)
        try invalid.write(to: settings.databaseURL)
        let model = settings.makeModel()
        await model.load()
        #expect(model.folder == nil)
        #expect(model.notice?.contains("本机配置") == true)
        #expect(settings.preferences.data(forKey: "backupFolder") == bookmark)
        model.setPreferredDirection(.macToIPhone)
        #expect(model.preferredDirection == .iphoneToMac)
        #expect(model.notice?.contains("本机配置") == true)
        model.useBackupFolder(settings.directory)
        #expect(model.folder == nil)
        #expect(model.notice?.contains("本机配置") == true)
        #expect(try Data(contentsOf: settings.databaseURL) == invalid)
    }

    @Test
    func otherWindowCanChangePreferenceWithoutChangingAnActiveSession() async throws {
        let active = settings.makeModel()
        await active.load()
        let (server, peer) = try await connect(direction: .iphoneToMac)
        active.setSession(server)
        active.setPreferredDirection(.macToIPhone)
        #expect(active.preferredDirection == .iphoneToMac)

        let otherWindow = settings.makeModel()
        await otherWindow.load()
        #expect(otherWindow.preferredDirection == .iphoneToMac)
        otherWindow.setPreferredDirection(.macToIPhone)
        await active.load()
        #expect(active.direction == .iphoneToMac)
        #expect(active.preferredDirection == .iphoneToMac)
        let nextWindow = settings.makeModel()
        await nextWindow.load()
        #expect(nextWindow.preferredDirection == .macToIPhone)
        active.closeWindow()
        try await before(.seconds(5)) { await peer.waitForDisconnect() }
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

private final class TestSettings {
    private let suiteName = "MemolightTest." + UUID().uuidString
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    var databaseURL: URL { directory.appendingPathComponent("settings.sqlite3") }
    let preferences: UserDefaults

    init() throws {
        preferences = try #require(UserDefaults(suiteName: suiteName))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    deinit {
        preferences.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: directory)
    }

    @MainActor
    func makeModel() -> BackupModel {
        BackupModel(configurationStore: LocalConfigurationStore(databaseURL: databaseURL), legacyPreferences: preferences)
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
