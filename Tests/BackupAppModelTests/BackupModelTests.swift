#if os(macOS)
@testable import BackupAppModel
import BackupCore
@testable import BackupLAN
import BackupStorage
import BackupSources
import CryptoKit
import Foundation
import Testing

@MainActor
struct BackupModelTests {
    private let settings: TestSettings

    init() throws {
        settings = try TestSettings()
    }

    @Test
    func profileParametersSurviveRestartButTheChannelBelongsToEachWindow() async throws {
        let model = settings.makeModel()
        await model.load()
        #expect(model.selectedChannel == .localNetwork && model.pairingGuidance == nil)
        model.selectChannel(.tailscale)
        #expect(model.pairingGuidance?.contains("Tailscale") == true)
        model.startPairing()
        #expect(model.invitation == nil && !model.isBusy)
        model.settingsDraft.tailscaleHost = " 100.67.1.2 "
        await model.saveSettings(for: .tailscale)
        #expect(model.selectedChannel == .tailscale && model.pairingGuidance == nil)
        model.settingsDraft.relayHost = "relay.example.com"
        let testKey = String(repeating: "A0", count: 32)
        model.settingsDraft.relayAccessKey = testKey
        await model.refreshSavedParameters()
        #expect(model.hasSettingsChanges(for: .relay))
        await model.saveSettings(for: .relay)
        #expect(!model.hasSettingsChanges(for: .relay) && model.settingsFeedback(for: .relay) == "已保存。")
        model.selectChannel(.relay)
        #expect(model.pairingGuidance == nil && !model.hasSettingsChanges(for: .relay))
        model.settingsDraft.relayPort = "70000"
        #expect(model.settingsDraft.relayAccessKey.isEmpty)
        await model.saveSettings(for: .relay)
        #expect(model.settingsFeedback(for: .relay)?.contains("TLS 端口") == true)
        #expect(model.pairingGuidance == nil)
        await model.discardSettings(for: .relay)
        model.settingsDraft.relayHost = "other.example.com"
        #expect(model.settingsDraft.relayAccessKey.isEmpty)
        await model.discardSettings(for: .relay)

        let reopened = settings.makeModel()
        await reopened.load()
        #expect(reopened.selectedChannel == .localNetwork && model.selectedChannel == .relay)
        #expect(try reopened.settingsDraft.route(for: .relay) == .relay(host: "relay.example.com", port: 443))
        #expect(reopened.settingsDraft.relayAccessKey == testKey)
        #expect(try reopened.settingsDraft.route(for: .tailscale) == .tailscale(host: "100.67.1.2"))
        model.closeWindow()
        #expect(model.selectedChannel == .localNetwork && model.settingsDraft.relayAccessKey.isEmpty)
    }

    @Test
    func libraryRefreshKeepsTheConnectionNoticeAndRecoversAfterRetry() async throws {
        let model = settings.makeModel()
        defer { model.closeWindow() }
        await model.useBackupFolder(settings.directory)
        let folder = try #require(model.folder)
        await model.refresh()
        let corruptRecord = folder.appendingPathComponent(String(repeating: "a", count: 64))
        try FileManager.default.createDirectory(at: corruptRecord, withIntermediateDirectories: false)
        model.showNotice("连接已结束。可以重新配对后重试。")
        await model.refresh()
        #expect(model.libraryReadError?.contains("1 张照片无法读取") == true)
        #expect(model.notice == "连接已结束。可以重新配对后重试。")
        try FileManager.default.removeItem(at: corruptRecord)
        await model.refresh()
        #expect(model.libraryReadError == nil && !model.isLoadingLibrary)
        #expect(model.notice == "连接已结束。可以重新配对后重试。")
    }

    @Test
    func savingDiscardingAndValidatingOnlyAffectsTheChosenProfile() async throws {
        let model = settings.makeModel()
        await model.load()
        model.settingsDraft.tailscaleHost = "mac.test.ts.net"
        model.settingsDraft.relayHost = "relay.example.com"
        model.settingsDraft.relayPort = "8443"
        #expect(model.settingsValidationMessage(for: .tailscale) == nil)
        #expect(model.settingsValidationMessage(for: .relay)?.contains("密钥") == true)
        await model.saveSettings(for: .relay)
        let relayError = try #require(model.settingsFeedback(for: .relay))
        await model.saveSettings(for: .tailscale)
        #expect(model.settingsFeedback(for: .relay) == relayError)
        #expect(model.settingsDraft.relayHost == "relay.example.com" && model.hasSettingsChanges(for: .relay))
        model.selectChannel(.relay)
        #expect(model.pairingGuidance == "尚未配置公网中继参数。")
        let reopened = settings.makeModel()
        await reopened.load()
        #expect(reopened.settingsDraft.tailscaleHost == "mac.test.ts.net")
        #expect(reopened.settingsDraft.relayHost.isEmpty && reopened.settingsDraft.relayPort == "443")

        model.settingsDraft.relayAccessKey = String(repeating: "b3", count: 32)
        model.settingsDraft.tailscaleHost = "invalid"
        #expect(model.settingsValidationMessage(for: .tailscale) != nil)
        #expect(model.settingsValidationMessage(for: .relay) == nil)
        #expect(model.pairingGuidance != nil)
        await model.saveSettings(for: .relay)
        #expect(model.settingsFeedback(for: .relay) == "已保存。" && model.pairingGuidance == nil)
        #expect(model.settingsDraft.tailscaleHost == "invalid" && model.hasSettingsChanges(for: .tailscale))
        model.settingsDraft.relayHost = "new.example.com"
        #expect(model.settingsDraft.relayAccessKey.isEmpty)
        await model.discardSettings(for: .tailscale)
        #expect(model.settingsDraft.tailscaleHost == "mac.test.ts.net" && model.hasSettingsChanges(for: .relay))
        model.settingsDraft.tailscaleHost = ""
        await model.discardSettings(for: .relay)
        #expect(model.settingsDraft.relayHost == "relay.example.com" && model.settingsDraft.tailscaleHost.isEmpty)
        await model.saveSettings(for: .tailscale)
        #expect(!model.hasSettingsChanges(for: .tailscale) && model.pairingGuidance == nil)

        model.settingsDraft.relayHost = ""
        await model.saveSettings(for: .relay)
        #expect(model.settingsDraft == PairingChannelForm())
        model.settingsDraft.relayPort = "8123"
        #expect(model.settingsValidationMessage(for: .relay) != nil)
        model.settingsDraft.relayPort = ""
        await model.saveSettings(for: .relay)
        #expect(model.settingsDraft.relayPort == "443")
    }

    @Test
    func concurrentWindowsCanSaveSeparateProfilesAndKeepAConflictingDraft() async throws {
        let first = settings.makeModel()
        let second = settings.makeModel()
        await first.load()
        await second.load()
        first.selectChannel(.tailscale)
        #expect(first.pairingGuidance == "尚未配置 Tailscale 地址。")
        first.settingsDraft.relayHost = "first.example.org"
        first.settingsDraft.relayAccessKey = String(repeating: "a1", count: 32)
        second.settingsDraft.relayHost = "other.example.org"
        second.settingsDraft.relayAccessKey = String(repeating: "b2", count: 32)
        second.settingsDraft.tailscaleHost = "mac.test.ts.net"
        await first.saveSettings(for: .relay)
        await second.saveSettings(for: .tailscale)
        await first.refreshSavedParameters()
        #expect(first.selectedChannel == .tailscale && first.pairingGuidance == nil)
        #expect(first.settingsDraft.tailscaleHost == "mac.test.ts.net")
        #expect(second.settingsFeedback(for: .tailscale) == "已保存。")
        #expect(second.settingsDraft.relayHost == "other.example.org")
        await second.saveSettings(for: .relay)
        #expect(second.settingsFeedback(for: .relay)?.contains("窗口") == true)
        #expect(second.settingsDraft.relayHost == "other.example.org")
        second.settingsDraft.tailscaleHost = "100.70.80.4"
        await second.discardSettings(for: .relay)
        #expect(second.settingsDraft.relayHost == "first.example.org" && !second.hasSettingsChanges(for: .relay))
        #expect(second.settingsDraft.tailscaleHost == "100.70.80.4" && second.hasSettingsChanges(for: .tailscale))
        let reopened = settings.makeModel()
        await reopened.load()
        #expect(reopened.settingsDraft.tailscaleHost == "mac.test.ts.net" && reopened.settingsDraft.relayAccessKey == first.settingsDraft.relayAccessKey)
    }

    @Test
    func restoringSettingsWithoutTheProtectionKeyKeepsTheFolderAndAllowsRecovery() async throws {
        let first = settings.makeModel()
        await first.load()
        await first.useBackupFolder(settings.directory)
        first.settingsDraft.relayHost = "relay.example.com"
        first.settingsDraft.relayAccessKey = String(repeating: "19", count: 32)
        await first.saveSettings(for: .relay)
        let restoredSettings = try TestSettings()
        try FileManager.default.copyItem(at: settings.databaseURL, to: restoredSettings.databaseURL)
        let restored = restoredSettings.makeModel()
        await restored.load()
        #expect(restored.relayKeyUnavailable)
        #expect(restored.folder?.resolvingSymlinksInPath() == first.folder?.resolvingSymlinksInPath())
        restored.selectChannel(.relay)
        #expect(restored.pairingGuidance?.contains("密钥") == true)
        restored.settingsDraft.tailscaleHost = "other.ts.net"
        #expect(restored.settingsValidationMessage(for: .tailscale) == nil)
        await restored.saveSettings(for: .tailscale)
        #expect(restored.relayKeyUnavailable)
        restored.selectChannel(.localNetwork)
        #expect(restored.pairingGuidance == nil)
        restored.settingsDraft.relayAccessKey = String(repeating: "2b", count: 32)
        await restored.saveSettings(for: .relay)
        #expect(!restored.relayKeyUnavailable)
        restored.selectChannel(.relay)
        #expect(restored.pairingGuidance == nil)
    }

    @Test
    func draftsDoNotOverwriteAnEditedProfileFromAnotherWindow() async throws {
        let first = settings.makeModel()
        let second = settings.makeModel()
        await first.load()
        await second.load()
        second.settingsDraft.tailscaleHost = "100.70.2.3"
        first.settingsDraft.tailscaleHost = "100.69.1.2"
        await first.saveSettings(for: .tailscale)
        second.selectChannel(.tailscale)
        await second.refreshSavedParameters()
        #expect(second.hasSettingsChanges(for: .tailscale))
        await second.saveSettings(for: .tailscale)
        #expect(second.settingsFeedback(for: .tailscale)?.contains("窗口") == true)
        await second.discardSettings(for: .tailscale)
        #expect(!second.hasSettingsChanges(for: .tailscale))
        #expect(try second.settingsDraft.route(for: .tailscale) == .tailscale(host: "100.69.1.2"))
        #expect(first.selectedChannel == .localNetwork && second.selectedChannel == .tailscale)
    }

    @Test
    func nearbyBroadcastLossWithdrawsOnlyItsOwnInvitationAndAllowsRetry() async throws {
        let model = settings.makeModel { _, _ in
            try await LANHost.start(identity: TLSIdentity.generate(), advertise: false)
        }
        defer { model.closeWindow() }
        var broadcastLost: (@MainActor (String) -> Void)?
        var waitingHost: LANHost?
        var released = 0
        let nearby = BackupModel.NearbyPublication(
            start: { host, _, lost in
                waitingHost = host
                broadcastLost = lost
            },
            accepted: {},
            cancel: { released += 1 }
        )
        model.startPairing(nearby: nearby)
        try await waitUntil { model.invitation != nil }
        let first = try #require(model.invitation)
        let stale = try #require(broadcastLost)
        #expect(model.invitationStatus == "等待附近设备")
        #expect(first.nearbyDisplayID.count == 6)
        stale("请打开蓝牙后重试。")
        #expect(model.invitation == nil && model.invitationStatus == nil)
        #expect(model.notice == "请打开蓝牙后重试。" && !model.isBusy && released == 1)
        model.startPairing(nearby: nearby)
        try await waitUntil { model.invitation != nil }
        let second = try #require(model.invitation)
        #expect(second != first)
        stale("旧邀请停止")
        #expect(model.invitation == second && model.notice == nil)
        let pendingHost = try #require(waitingHost)
        let secondLoss = try #require(broadcastLost)
        let phone = try await LANSession.connect(nearby: pendingHost.nearbyOffer(psm: 129),
                                                 loopback: pendingHost.loopbackEndpoint)
        try await waitUntil { model.hasSession }
        secondLoss("已停止发布")
        #expect(model.hasSession && model.notice == nil)
        model.disconnect()
        await phone.disconnect()
        #expect(model.invitation == nil && released == 2)
    }

    @Test
    func backgroundingKeepsOnlyAnAlreadyPublishedRemoteInvitation() async throws {
        let model = settings.makeModel { route, _ in
            let identity = try TLSIdentity.generate()
            if route == .localNetwork { return try await LANHost.start(identity: identity, advertise: false) }
            return try await LANHost.start(identity: identity, route: route, tailscaleLoopbackTest: true)
        }
        defer { model.closeWindow() }
        await model.load()
        model.settingsDraft.tailscaleHost = "100.70.21.8"
        await model.saveSettings(for: .tailscale)
        model.selectChannel(.tailscale)
        try #require(model.pairingGuidance == nil)
        model.startPairing()
        model.appDidEnterBackground()
        #expect(model.invitation == nil && !model.isBusy)

        model.startPairing()
        try await waitUntil { model.invitation != nil }
        let remote = try #require(model.invitation)
        model.appDidEnterBackground()
        #expect(model.invitation == remote)
        model.cancelHostingInvitation()
        #expect(model.invitation == nil)

        model.selectChannel(.localNetwork)
        model.startPairing()
        try await waitUntil { model.invitation != nil }
        model.appDidEnterBackground()
        #expect(model.invitation == nil && !model.isBusy)
    }

    @Test
    func nearbyExpirationUsesTheNearbyRecoveryAction() async throws {
        let model = settings.makeModel { _, _ in throw LANError.invitationExpired }
        defer { model.closeWindow() }
        model.startPairing(nearby: .init(start: { _, _, _ in }, accepted: {}, cancel: {}))
        try await waitUntil { !model.isBusy }
        #expect(model.notice == "附近配对已过期，请重新开启附近配对。")
    }

    @Test
    func leavingTheForegroundWithdrawsOnlyAnUnacceptedHostedInvitation() async throws {
        var localHost: LANHost?
        let model = settings.makeModel { _, _ in
            try await LANHost.start(identity: TLSIdentity.generate(), advertise: false)
        }
        defer { model.closeWindow() }
        let nearby = BackupModel.NearbyPublication(
            start: { host, _, _ in localHost = host },
            accepted: {},
            cancel: {}
        )

        model.startPairing(nearby: nearby)
        try await waitUntil { model.invitation != nil }
        let old = try #require(model.invitation)
        model.cancelHostingInvitation()
        #expect(model.invitation == nil && !model.isBusy)

        model.startPairing(nearby: nearby)
        try await waitUntil { model.invitation != nil }
        #expect(model.invitation != old)
        let host = try #require(localHost)
        let peer = try await LANSession.connect(nearby: host.nearbyOffer(psm: 129), loopback: host.loopbackEndpoint)
        try await waitUntil { model.hasSession }
        model.cancelHostingInvitation()
        #expect(model.hasSession)
        await peer.disconnect()
    }

    @Test
    func selectingAnotherChannelWithdrawsTheInvitationAndCreatesOneForTheNewRoute() async throws {
        let model = settings.makeModel { route, key in
            let identity = try TLSIdentity.generate()
            #expect(key.isEmpty)
            if route == .localNetwork { return try await LANHost.start(identity: identity, advertise: false) }
            return try await LANHost.start(identity: identity, route: route, tailscaleLoopbackTest: true)
        }
        defer { model.closeWindow() }
        await model.load()
        model.settingsDraft.tailscaleHost = "100.70.80.1"
        await model.saveSettings(for: .tailscale)
        model.selectChannel(.tailscale)
        model.startPairing()
        try await waitUntil { model.invitation != nil }
        let old = try #require(model.invitation)
        #expect(old.accessRoute == .tailscale(host: "100.70.80.1"))
        model.selectChannel(.localNetwork)
        #expect(model.invitation == nil && model.activeChannel == nil && !model.isBusy)
        model.startPairing()
        try await waitUntil { model.invitation != nil }
        let next = try #require(model.invitation)
        #expect(next.id != old.id && next.accessRoute == .localNetwork)
        await #expect(throws: (any Error).self) {
            _ = try await LANSession.connect(invitation: old, relayTrustAnchor: nil, tailscaleLoopbackTest: true)
        }
        #expect(model.invitation == next && !model.hasSession)
    }

    @Test
    func switchingWhileGeneratingDiscardsALateListenerWithoutOverwritingTheNewInvitation() async throws {
        let staleHost = try await LANHost.start(identity: TLSIdentity.generate(), advertise: false)
        let gate = HostStartGate()
        let model = settings.makeModel { route, _ in
            if route == .localNetwork {
                await gate.pause()
                return staleHost
            }
            return try await LANHost.start(identity: TLSIdentity.generate(), route: route, tailscaleLoopbackTest: true)
        }
        defer { model.closeWindow() }
        await model.load()
        model.settingsDraft.tailscaleHost = "100.70.80.4"
        await model.saveSettings(for: .tailscale)
        model.startPairing()
        try await waitUntil { await gate.isPaused }
        model.selectChannel(.tailscale)
        #expect(model.invitation == nil && !model.isBusy)
        model.startPairing()
        try await waitUntil { model.invitation != nil }
        let active = try #require(model.invitation)
        await gate.resume()
        await #expect(throws: CancellationError.self) {
            _ = try await before(.seconds(5)) { try await staleHost.accept() }
        }
        #expect(model.invitation == active && model.activeChannel == .tailscale && model.isBusy)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEMOLIGHT_TEST_RELAY_PORT"] != nil))
    func relayInvitationUsesTheSavedParametersOnlyWhenSelectedInTheWorkspace() async throws {
        let environment = ProcessInfo.processInfo.environment
        let port = try #require(environment["MEMOLIGHT_TEST_RELAY_PORT"].flatMap(UInt16.init))
        let key = try #require(environment["MEMOLIGHT_RELAY_ACCESS_KEY"])
        let anchorURL = URL(fileURLWithPath: try #require(environment["MEMOLIGHT_TEST_RELAY_CA"]))
        let anchor = try Data(contentsOf: anchorURL)
        let model = settings.makeModel { route, key in
            try await LANHost.start(identity: TLSIdentity.generate(), route: route, relayAccessKey: key, relayTrustAnchor: anchor)
        }
        defer { model.closeWindow() }
        await model.load()
        model.settingsDraft.relayHost = "localhost"
        model.settingsDraft.relayPort = String(port)
        model.settingsDraft.relayAccessKey = key
        await model.saveSettings(for: .relay)
        #expect(model.selectedChannel == .localNetwork)
        model.selectChannel(.relay)
        model.startPairing()
        try await waitUntil { model.invitation != nil }
        let invite = try #require(model.invitation)
        #expect(invite.accessRoute == .relay(host: "localhost", port: port))
        let peer = try await LANSession.connect(invitation: LANInvitation(qrPayload: invite.qrPayload), relayTrustAnchor: anchor)
        try await waitUntil { model.hasSession }
        model.selectChannel(.localNetwork)
        #expect(model.hasSession && model.activeChannel == .relay && model.selectedChannel == .localNetwork)
        model.approve()
        try await peer.approve(receiver: UnusedReceiver(), onBatchOffer: { _ in false })
        try await waitUntil { model.isReady }
        await peer.disconnect()
    }

    @Test
    func editingParametersDuringAPendingInvitationAppliesThemToTheNextInvitation() async throws {
        let model = settings.makeModel { route, _ in
            try await LANHost.start(identity: TLSIdentity.generate(), route: route, tailscaleLoopbackTest: true)
        }
        defer { model.closeWindow() }
        await model.load()
        model.settingsDraft.tailscaleHost = "100.70.80.2"
        await model.saveSettings(for: .tailscale)
        model.selectChannel(.tailscale)
        model.startPairing()
        try await waitUntil { model.invitation != nil }
        let old = try #require(model.invitation)
        await model.refreshSavedParameters()
        model.settingsDraft.tailscaleHost = "100.70.80.3"
        await model.saveSettings(for: .tailscale)
        #expect(model.settingsFeedback(for: .tailscale) == "已保存。" && old == model.invitation)
        let peer = try await LANSession.connect(invitation: old, relayTrustAnchor: nil, tailscaleLoopbackTest: true)
        try await waitUntil { model.hasSession }
        #expect(model.activeChannel == .tailscale)
        model.disconnect()
        try await before(.seconds(5)) { await peer.waitForDisconnect() }
        model.startPairing()
        try await waitUntil { model.invitation != nil }
        #expect(model.invitation?.accessRoute == .tailscale(host: "100.70.80.3"))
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

        let recipient = try #require(model.peers.first)
        model.retryPeer(recipient.id)
        let (replacement, replacementPeer) = try await connect()
        model.setSession(replacement)
        model.approve()
        try await replacementPeer.approve(receiver: UnusedReceiver(), onBatchOffer: { _ in false })
        try await waitUntil { model.canSend }
        #expect(model.peers.first?.id == recipient.id && model.peers.first?.progress?.pending == 1)
        #expect(model.singleRecipientProgressID == nil)
        await replacementPeer.disconnect()
    }

    @Test
    func delayedOriginalFromDisconnectedSessionDoesNotBlockTheNextBatch() async throws {
        let model = settings.makeModel()
        let source = DelayedSource()
        let peer = try await pairSender(model) { _ in true }
        model.select(items: [SourceItemID("one")], source: source)
        model.send()
        try await waitUntil { await source.isWaiting }
        #expect(model.outgoingPhotoProgress == .preparing && model.progress?.pending == 1)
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
        #expect(model.outgoingPhotoProgress == nil)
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
        await model.useBackupFolder(base)
        let authorized = try #require(model.folder)

        let (server, peer) = try await connect()
        model.setSession(server)
        model.approve()
        try await peer.approve(receiver: UnusedReceiver(), onBatchOffer: { _ in false })
        try await waitUntil { model.isReady }
        let offer = Task { try await peer.beginBatch(count: 1) }
        try await waitUntil { model.incomingCount == 1 }
        await model.useBackupFolder(other)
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
    func legacyFolderSurvivesReopening() async throws {
        let bookmark = try settings.directory.bookmarkData(options: .withSecurityScope)
        settings.preferences.set(bookmark, forKey: "backupFolder")
        let model = settings.makeModel()
        await model.load()
        let folder = try #require(model.folder)
        let expectedFolder = settings.directory.appendingPathComponent("Memolight", isDirectory: true)
        #expect(folder.resolvingSymlinksInPath() == expectedFolder.resolvingSymlinksInPath())
        #expect(settings.preferences.data(forKey: "backupFolder") == nil)
        model.closeWindow()

        let reopened = settings.makeModel()
        await reopened.load()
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
        model.settingsDraft.tailscaleHost = "100.69.1.2"
        await model.saveSettings(for: .tailscale)
        #expect(model.selectedChannel == .localNetwork)
        #expect(model.notice?.contains("本机配置") == true)
        await model.useBackupFolder(settings.directory)
        #expect(model.folder == nil)
        #expect(model.notice?.contains("本机配置") == true)
        #expect(try Data(contentsOf: settings.databaseURL) == invalid)
    }

    @Test
    func switchingDuringAConnectionPreservesTheSessionAndEachWindowsNextChoice() async throws {
        let active = settings.makeModel()
        await active.load()
        let review = BatchReview()
        let peer = try await pairSender(active) { await review.decide($0) }
        active.select(items: [SourceItemID("selected")], source: DelayedSource())
        active.send()
        try await waitUntil { await review.offeredCount == 1 }
        active.selectChannel(.tailscale)
        active.settingsDraft.tailscaleHost = "100.69.1.2"
        await active.saveSettings(for: .tailscale)
        #expect(active.settingsFeedback(for: .tailscale) == "已保存。")
        #expect(active.selectedChannel == .tailscale && active.activeChannel == .localNetwork)
        #expect(active.isAwaitingAcceptance && active.selectionCount == 1)
        let otherWindow = settings.makeModel()
        await otherWindow.load()
        #expect(otherWindow.selectedChannel == .localNetwork)
        #expect(otherWindow.settingsDraft.tailscaleHost == "100.69.1.2")
        otherWindow.selectChannel(.relay)
        #expect(active.selectedChannel == .tailscale)
        await review.decline()
        try await waitUntil { active.canSend }
        #expect(active.selectionCount == 1 && active.activeChannel == .localNetwork)
        active.disconnect()
        try await before(.seconds(5)) { await peer.waitForDisconnect() }
        #expect(active.selectedChannel == .tailscale && active.activeChannel == nil)
    }

    @Test
    func eitherDeviceCanSendAfterPairingAndTheFirstReceiptCanAuthorizeItsFolder() async throws {
        let otherSettings = try TestSettings()
        let mac = settings.makeModel()
        let phone = otherSettings.makeModel()
        await phone.useBackupFolder(otherSettings.directory)
        let (server, peer) = try await connect()
        mac.setSession(server)
        phone.setSession(peer)
        mac.approve()
        phone.approve()
        try await waitUntil { mac.canSend && phone.canSend }
        defer { mac.closeWindow(); phone.closeWindow() }

        let bytes = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAACklEQVR4nGNgAAIAAAUAAXpeqz8AAAAASUVORK5CYII="))
        let photo = settings.directory.appendingPathComponent("sample.png")
        try bytes.write(to: photo)
        let source = FilePhotoSource(files: [photo])
        mac.select(items: source.itemIDs, source: source)
        phone.select(items: source.itemIDs, source: source)
        #expect(mac.folder == nil)
        mac.send()
        try await waitUntil { phone.incomingCount == 1 }
        phone.select(items: [], source: source)
        #expect(phone.selectionCount == 1 && !phone.canSend)
        phone.decideIncoming(false)
        try await waitUntil { mac.canSend && phone.canSend }
        #expect(mac.progress == nil && mac.selectionCount == 1)

        mac.send()
        try await waitUntil { phone.incomingCount == 1 }
        phone.decideIncoming(true)
        try await waitUntil { mac.sendPhase == .finished && phone.records.count == 1 }
        #expect(mac.progress?.stored == 1 && phone.selectionCount == 1)

        phone.send()
        try await waitUntil { mac.incomingCount == 1 }
        #expect(mac.canChooseFolder && !mac.canSend && phone.incomingProgress?.stored == 1)
        mac.decideIncoming(true)
        #expect(mac.incomingCount == 1 && mac.folder == nil && !mac.isReceivingBatch)
        await mac.useBackupFolder(settings.directory)
        #expect(mac.incomingCount == 1 && mac.folder != nil)
        mac.decideIncoming(true)
        #expect(mac.progress == nil && !mac.canChooseFolder)
        try await waitUntil { phone.sendPhase == .finished && mac.records.count == 1 }
        #expect(mac.canSend && phone.canSend && mac.selectionCount == 1)
        #expect(try Data(contentsOf: mac.records[0].fileURL) == bytes)

        mac.send()
        try await waitUntil { phone.incomingCount == 1 }
        #expect(mac.incomingProgress?.stored == 1)
        phone.decideIncoming(true)
        try await waitUntil { mac.sendPhase == .finished && phone.canSend }
        #expect(mac.progress?.skipped == 1 && phone.records.count == 1)
        #expect(try Data(contentsOf: photo) == bytes)
    }

    @Test
    func immediateReturnOfferSupersedesThePreviousSendResult() async throws {
        let model = settings.makeModel()
        let (server, peer) = try await connect()
        let finished = AsyncStream<Void>.makeStream()
        model.setSession(server)
        model.approve()
        try await peer.approve(receiver: UnusedReceiver(), onBatchOffer: { _ in true }, onBatchUpdate: { update in
            if update.isFinished {
                finished.continuation.yield(())
                finished.continuation.finish()
            }
        })
        defer { finished.continuation.finish(); model.closeWindow() }
        try await waitUntil { model.canSend }
        // Offer the return batch as soon as the peer has acknowledged the original batch.
        let returnOffer = Task {
            for await _ in finished.stream { return try await peer.beginBatch(count: 1) }
            return false
        }
        let source = DelayedSource()
        model.select(items: [SourceItemID("one")], source: source)
        model.send()
        try await waitUntil { await source.isWaiting }
        await source.finish()
        try await waitUntil { model.incomingCount == 1 }
        model.decideIncoming(false)
        #expect(try await returnOffer.value == false)
        try await waitUntil { model.canSend }
        #expect(model.sendPhase == .selecting && model.progress == nil && model.selectionCount == 1)
    }

    @Test
    func simultaneousSendKeepsBothSelectionsAndAllowsRetryOnTheSameSession() async throws {
        let otherSettings = try TestSettings()
        let mac = settings.makeModel()
        let phone = otherSettings.makeModel()
        let (server, peer) = try await connect()
        mac.setSession(server)
        phone.setSession(peer)
        mac.approve()
        phone.approve()
        try await waitUntil { mac.canSend && phone.canSend }
        defer { mac.closeWindow(); phone.closeWindow() }
        mac.select(items: [SourceItemID("first")], source: DelayedSource())
        phone.select(items: [SourceItemID("second")], source: DelayedSource())
        mac.send()
        phone.send()
        // Either both offers cross on the wire or one reaches the peer first.
        try await waitUntil { mac.incomingCount != nil || phone.incomingCount != nil || (mac.canSend && phone.canSend) }
        if mac.incomingCount == nil && phone.incomingCount == nil {
            #expect(mac.notice?.contains("重试") == true && phone.notice?.contains("重试") == true)
        }
        mac.decideIncoming(false)
        phone.decideIncoming(false)
        try await waitUntil { mac.canSend && phone.canSend }
        #expect(mac.selectionCount == 1 && phone.selectionCount == 1)
        #expect(mac.progress == nil && phone.progress == nil)

        phone.send()
        try await waitUntil { mac.incomingCount == 1 }
        mac.send()
        #expect(!mac.isRunning && mac.incomingCount == 1)
        mac.decideIncoming(false)
        try await waitUntil { mac.canSend && phone.canSend }
    }

    @Test
    func anIncomingOfferOnAnotherConnectionReturnsBusyAndCanRetry() async throws {
        let receiver = settings.makeModel()
        defer { receiver.closeWindow() }
        let first = try await pairSender(receiver) { _ in false }
        receiver.beginAddingDevice()
        let second = try await pairSender(receiver) { _ in false }
        try await waitUntil { receiver.peers.count == 2 }

        async let offer = first.beginBatch(count: 1)
        try await waitUntil { receiver.incomingCount == 1 && receiver.incomingPeerName == "设备 1" }
        await #expect(throws: LANError.sessionBusy) { try await second.beginBatch(count: 2) }
        #expect(receiver.incomingCount == 1 && receiver.incomingPeerName == "设备 1")
        receiver.decideIncoming(false)
        #expect(try await offer == false)

        async let retry = second.beginBatch(count: 2)
        try await waitUntil { receiver.incomingCount == 2 && receiver.incomingPeerName == "设备 2" }
        receiver.decideIncoming(false)
        #expect(try await retry == false)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEMOLIGHT_TEST_BONJOUR"] == "1"))
    func pastedInvitationsAddAndReplaceTheSelectedPeer() async throws {
        let model = settings.makeModel()
        defer { model.closeWindow() }
        model.pairingCode = "无效的配对码"
        model.join(model.pairingCode)
        #expect(model.pairingCode == "无效的配对码" && model.notice != nil)

        func joinHost() async throws -> LANSession {
            let host = try await LANHost.start(identity: TLSIdentity.generate(), advertise: true)
            let accepting = Task { try await host.accept() }
            defer { accepting.cancel() }
            model.pairingCode = "  " + host.invitation.qrPayload + "\n"
            model.join(model.pairingCode)
            try await waitUntil { model.hasPendingPeer && !model.isBusy }
            #expect(model.pairingCode.isEmpty)
            let remote = try await accepting.value
            model.approve()
            try await remote.approve(receiver: UnusedReceiver(), onBatchOffer: { _ in false })
            try await waitUntil { !model.hasPendingPeer && model.isReady }
            return remote
        }

        let first = try await joinHost()
        model.beginAddingDevice()
        let second = try await joinHost()
        let peerIDs = model.peers.map(\.id)
        #expect(peerIDs.count == 2)
        let replaced = try #require(peerIDs.last)
        model.disconnectPeer(replaced)
        model.retryPeer(replaced)
        let replacement = try await joinHost()
        #expect(model.peers.map(\.id) == peerIDs && model.peers.allSatisfy(\.isConnected))
        await first.disconnect()
        await second.disconnect()
        await replacement.disconnect()
    }

    @Test
    func threePeersShareTransferSlotsAndRetainIndependentReceipts() async throws {
        let receiver = settings.makeModel()
        await receiver.useBackupFolder(settings.directory)
        defer { receiver.closeWindow() }
        let first = try await pairSender(receiver) { _ in false }
        receiver.beginAddingDevice()
        let second = try await pairSender(receiver) { _ in false }
        try await waitUntil { receiver.peers.count == 2 }
        receiver.beginAddingDevice()
        let third = try await pairSender(receiver) { _ in false }
        try await waitUntil { receiver.peers.count == 3 }

        async let firstOffer = first.beginBatch(count: 1)
        try await waitUntil { receiver.incomingCount == 1 }
        receiver.decideIncoming(true)
        #expect(try await firstOffer)
        async let secondOffer = second.beginBatch(count: 2)
        try await waitUntil { receiver.incomingCount == 2 }
        await #expect(throws: LANError.sessionBusy) { try await third.beginBatch(count: 3) }
        receiver.decideIncoming(true)
        #expect(try await secondOffer)
        await #expect(throws: LANError.sessionBusy) { try await third.beginBatch(count: 3) }
        try await first.finishBatch(failed: 1)
        let firstID = receiver.peers[0].id
        try await waitUntil { receiver.incomingResult(for: firstID)?.isFinished == true }

        async let thirdOffer = third.beginBatch(count: 3)
        try await waitUntil { receiver.incomingCount == 3 }
        receiver.decideIncoming(false)
        #expect(try await thirdOffer == false)
        try await second.finishBatch(failed: 2)
        let secondID = receiver.peers[1].id
        try await waitUntil { receiver.incomingResult(for: secondID)?.isFinished == true }
        #expect(receiver.incomingResult(for: firstID)?.failed == 1)
        #expect(receiver.incomingResult(for: secondID)?.failed == 2)
    }

    @Test
    func disconnectingARecipientReleasesItsSlotWhileAnOriginalIsStillLoading() async throws {
        let sender = settings.makeModel()
        let source = DelayedSource()
        defer { sender.closeWindow(); Task { await source.finish() } }
        let second = BatchReview()
        let third = BatchReview()
        let offers: [@Sendable (Int) async -> Bool] = [
            { _ in true }, { await second.decide($0) }, { await third.decide($0) }
        ]
        var readers: [LANSession] = []
        for (index, offer) in offers.enumerated() {
            let (server, peer) = try await connect()
            if index > 0 { sender.beginAddingDevice() }
            sender.setSession(server)
            sender.approve()
            try await peer.approve(receiver: UnusedReceiver(), onBatchOffer: offer)
            readers.append(peer)
            try await waitUntil { sender.peers.count == index + 1 }
        }
        sender.select(items: [SourceItemID("one")], source: source)
        sender.send()
        try await waitUntil { await source.isWaiting }
        #expect(sender.peers[2].phase == .queued)
        sender.disconnectPeer(sender.peers[0].id)
        try await waitUntil { await third.offeredCount == 1 }
        await second.decline()
        await third.decline()
        try await waitUntil { !sender.isRunning }
        #expect(sender.peers.map(\.phase) == [.failed, .declined, .declined])
        for reader in readers { await reader.disconnect() }
    }

    @Test
    func aDeclinedPeerCanQueueRetryWhileTwoOthersAwaitAcceptance() async throws {
        let model = settings.makeModel()
        defer { model.closeWindow() }
        let firstReview = BatchReview()
        let secondReview = BatchReview()
        let thirdReview = BatchReview()
        let first = try await pairSender(model) { await firstReview.decide($0) }
        model.beginAddingDevice()
        let second = try await pairSender(model) { await secondReview.decide($0) }
        try await waitUntil { model.peers.count == 2 }
        model.beginAddingDevice()
        let third = try await pairSender(model) { await thirdReview.decide($0) }
        try await waitUntil { model.peers.count == 3 }
        model.select(items: [SourceItemID("one")], source: DelayedSource())
        model.send()
        try await waitUntil {
            let firstCount = await firstReview.offeredCount
            let secondCount = await secondReview.offeredCount
            return firstCount == 1 && secondCount == 1
        }
        let secondID = model.peers[1].id
        await secondReview.decline()
        try await waitUntil { await thirdReview.offeredCount == 1 }
        #expect(model.peers.map(\.phase) == [.awaitingAcceptance, .declined, .awaitingAcceptance])
        let canRetry = model.canRetryPeer(secondID)
        try #require(canRetry)
        model.retryPeer(secondID)
        #expect(model.peers[1].phase == .queued)
        #expect(!model.canRetryPeer(secondID))
        #expect(await secondReview.offerCount == 1)
        await firstReview.decline()
        try await waitUntil { await secondReview.offerCount == 2 }
        try await waitUntil { model.peers[1].phase == .declined }
        #expect(model.peers[2].phase == .awaitingAcceptance)
        await thirdReview.decline()
        try await waitUntil { !model.isRunning }
        #expect(model.peers.map(\.phase) == [.declined, .declined, .declined])
        await first.disconnect()
        await second.disconnect()
        await third.disconnect()
    }

    @Test
    func additionalBluetoothRecipientWaitsWhileAnotherBluetoothBatchIsActive() async throws {
        let sender = settings.makeModel()
        defer { sender.closeWindow() }
        let consent = [BatchReview(), BatchReview(), BatchReview()]
        var readers: [LANSession] = []
        for (index, review) in consent.enumerated() {
            let (server, peer) = try await connect()
            if sender.isReady { sender.beginAddingDevice() }
            // All links use TLS loopback. Their labels exercise the app's delivery limits.
            sender.setSession(server, channel: index < 2 ? .bluetooth : .localNetwork)
            sender.approve()
            try await peer.approve(receiver: UnusedReceiver(), onBatchOffer: { await review.decide($0) })
            readers.append(peer)
            try await waitUntil { sender.peers.count == index + 1 }
        }

        sender.select(items: [SourceItemID("one")], source: DelayedSource())
        sender.send()
        try await waitUntil {
            let first = await consent[0].offeredCount
            let third = await consent[2].offeredCount
            return first == 1 && third == 1
        }
        #expect(sender.peers.map(\.phase) == [.awaitingAcceptance, .queued, .awaitingAcceptance])
        await consent[0].decline()
        try await waitUntil { await consent[1].offeredCount == 1 }
        #expect(sender.peers.map(\.phase) == [.declined, .awaitingAcceptance, .awaitingAcceptance])
        await consent[1].decline()
        await consent[2].decline()
        try await waitUntil { !sender.isRunning }
        #expect(sender.peers.map(\.phase) == [.declined, .declined, .declined])
        for reader in readers { await reader.disconnect() }
    }

    @Test
    func twoRecipientsKeepIndependentResultsAndRetryOnlyTheDeclinedDevice() async throws {
        let firstSettings = try TestSettings()
        let secondSettings = try TestSettings()
        let sender = settings.makeModel()
        let first = firstSettings.makeModel()
        let second = secondSettings.makeModel()
        await first.useBackupFolder(firstSettings.directory)
        await second.useBackupFolder(secondSettings.directory)
        defer { sender.closeWindow(); first.closeWindow(); second.closeWindow() }

        var recipientIDs: [UUID] = []
        for recipient in [first, second] {
            let (server, peer) = try await connect()
            if sender.isReady { sender.beginAddingDevice() }
            sender.setSession(server)
            recipient.setSession(peer)
            sender.approve()
            recipient.approve()
            let expectedCount = recipientIDs.count + 1
            try await waitUntil { sender.peers.count == expectedCount && recipient.isReady }
            recipientIDs = sender.peers.map(\.id)
        }

        let photo: URL
        if let path = ProcessInfo.processInfo.environment["MEMOLIGHT_TEST_MULTIPLE_RECIPIENTS_PHOTO"] {
            photo = URL(fileURLWithPath: path)
        } else {
            photo = settings.directory.appendingPathComponent("sample.png")
            let bytes = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAACklEQVR4nGNgAAIAAAUAAXpeqz8AAAAASUVORK5CYII="))
            try bytes.write(to: photo)
        }
        let source = FilePhotoSource(files: [photo])
        let originalDigest = try digestOfFile(photo)
        sender.select(items: source.itemIDs, source: source)
        sender.send()
        try await waitUntil { first.incomingCount == 1 && second.incomingCount == 1 }
        first.decideIncoming(true)
        second.decideIncoming(false)
        try await waitUntil { !sender.isRunning && first.records.count == 1 }
        #expect(sender.peers.map(\.phase) == [.finished, .declined])
        #expect(second.records.isEmpty)
        #expect(try digestOfFile(first.records[0].fileURL) == originalDigest)

        sender.retryPeer(recipientIDs[1])
        try await waitUntil { second.incomingCount == 1 }
        #expect(first.incomingCount == nil)
        second.decideIncoming(true)
        try await waitUntil { !sender.isRunning && second.records.count == 1 }
        #expect(sender.peers.map(\.phase) == [.finished, .finished])
        #expect(try digestOfFile(second.records[0].fileURL) == originalDigest)

        sender.disconnectPeer(recipientIDs[1])
        try await waitUntil { !second.isReady }
        #expect(sender.peers.map(\.isConnected) == [true, false])
        sender.retryPeer(recipientIDs[1])
        #expect(sender.reconnectingPeerName == "设备 2")
        let (replacement, replacementPeer) = try await connect()
        sender.setSession(replacement)
        second.setSession(replacementPeer)
        sender.approve()
        second.approve()
        try await waitUntil { second.canSend && sender.peers.allSatisfy(\.isConnected) }
        #expect(sender.peers.map(\.id) == recipientIDs)

        sender.send()
        try await waitUntil { first.incomingCount == 1 && second.incomingCount == 1 }
        first.decideIncoming(true)
        second.decideIncoming(true)
        try await waitUntil { !sender.isRunning }
        #expect(sender.peers.map { $0.progress?.skipped } == [1, 1])
        #expect(first.records.count == 1 && second.records.count == 1)
    }

    private func digestOfFile(_ url: URL) throws -> String {
        let reader = try FileHandle(forReadingFrom: url)
        defer { try? reader.close() }
        var hash = SHA256()
        while let chunk = try reader.read(upToCount: photoChunkSize), !chunk.isEmpty {
            hash.update(data: chunk)
        }
        return sha256Hex(hash.finalize())
    }

    private func pairSender(
        _ model: BackupModel, onOffer: @escaping @Sendable (Int) async -> Bool
    ) async throws -> LANSession {
        let (server, peer) = try await connect()
        model.setSession(server)
        model.approve()
        try await peer.approve(receiver: UnusedReceiver(), onBatchOffer: onOffer)
        try await waitUntil { model.isReady }
        return peer
    }

    private func connect() async throws -> (LANSession, LANSession) {
        let host = try await LANHost.start(identity: TLSIdentity.generate(), advertise: false)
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
    func makeModel(startHost: @escaping @Sendable (BackupAccessRoute, String) async throws -> LANHost = LANHost.start) -> BackupModel {
        BackupModel(configurationStore: LocalConfigurationStore(databaseURL: databaseURL), legacyPreferences: preferences,
                    startHost: startHost)
    }
}

private actor HostStartGate {
    private var waiter: CheckedContinuation<Void, Never>?
    var isPaused: Bool { waiter != nil }

    func pause() async {
        await withCheckedContinuation { waiter = $0 }
    }

    func resume() {
        waiter?.resume()
        waiter = nil
    }
}

private struct TestTimeout: Error {}

private actor BatchReview {
    private(set) var offeredCount: Int?
    private(set) var offerCount = 0
    private let decisions = AsyncStream<Bool>.makeStream()

    func decide(_ count: Int) async -> Bool {
        offeredCount = count
        offerCount += 1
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
