import BackupCore
import BackupLAN
import BackupStorage
import Foundation
import Observation

@MainActor
@Observable
final class BackupModel {
    enum SendPhase { case selecting, awaitingAcceptance, sending, finished, interrupted }
    enum DeliveryPhase { case idle, queued, awaitingAcceptance, sending, finished, declined, failed }

    /// A selection keeps only the user's original references. The runner prepares snapshots on demand.
    @MainActor final class Selection: Identifiable {
        let id = UUID()
        let items: [SourceItemID]
        let source: any PhotoSource
        let files: [URL]
        let identity = BackupRunner.SelectionIdentity()
        var lastSubmission: UUID?
        var needsReview: Bool { lastSubmission != nil && identity.preparedCount < items.count }

        init(items: [SourceItemID], source: any PhotoSource, files: [URL]) {
            self.items = items
            self.source = source
            self.files = files
        }
    }

    struct SendReview: Identifiable {
        let id = UUID()
        let selection: Selection
        let submission: UUID?
        let retry: Peer?
        let connections: [UUID]
    }

    var sendReview: SendReview?

    func confirmSend(_ review: SendReview) {
        guard sendReview?.id == review.id else { return }
        sendReview = nil
        guard review.submission == review.selection.lastSubmission else {
            notice = "选片或接收设备已变化。请核对后重新发送。"
            return
        }
        if let retry = review.retry {
            retryPeer(retry, reviewed: true)
        } else {
            send(expectedConnections: review.connections, selectionID: review.selection.id, reviewed: true)
        }
    }

    struct Peer: Identifiable {
        let id: UUID
        let name: String
        var channel: PairingChannel
        var displayID: String
        var isWeb = false
        var channelTitle: String { isWeb ? "局域网 · 网页" : channel.title }
        // The row survives a new pairing. Only actions rendered for its current connection can send.
        var connectionID = UUID()
        var label: String { "\(name) · \(displayID) · \(channelTitle)" }
        var lastSelection: Selection?
        var lastDeliveryID: UUID?
        // A re-paired device can use a different client without changing a past receipt.
        var lastDeliveryWasWeb = false
        var declinedIncoming = false
        var isConnected = true
        var isSelected = true
        var phase = DeliveryPhase.idle
        var progress: BackupProgress?
        var photoProgress: PhotoTransferProgress?
        var message: String?

        func shortLabel(in peers: [Peer]) -> String {
            let duplicate = peers.contains { $0.id != id && $0.isConnected && $0.displayID == displayID }
            return duplicate ? "\(displayID)（\(name)）" : displayID
        }

        var outgoingOutcome: String? {
            guard let progress else { return nil }
            return BatchOutcome.title(total: progress.total, skipped: progress.skipped, failed: progress.failed,
                                      pending: progress.pending, acknowledged: phase == .finished, web: lastDeliveryWasWeb)
        }
    }

    private struct PeerConnection {
        let session: LANSession
        let receiver: BatchLibraryReceiver
        let releaseNearby: (() -> Void)?
        let monitor: Task<Void, Never>?
    }

    private(set) var peers: [Peer] = []
    private(set) var isPairingAdditionalDevice = false
    var hasPendingPeer: Bool { session != nil }
    static func allowsAddingDevice(connected: Int, pairing: Bool, pendingReview: Bool) -> Bool {
        connected < 8 && !pairing && !pendingReview
    }

    var canAddDevice: Bool {
        Self.allowsAddingDevice(connected: connections.count, pairing: pairingInProgress || isPairingAdditionalDevice,
                                pendingReview: incomingDecision != nil)
    }
    var reconnectingPeerName: String? { peers.first { $0.id == reconnectingPeerID }?.name }
    var pendingDisplayID: String? { session?.displayID }
    var pendingRequestID: UUID? { incomingDecision?.id }
    private(set) var reviewedRequestID: UUID?
    func isAwaitingReview(from peerID: UUID) -> Bool { incomingDecision?.peerID == peerID }
    var incomingDeadline: ContinuousClock.Instant? { incomingDecision?.deadline }
    private(set) var expiredReviewPeerID: UUID?
    var expiredReviewPeer: Peer? { peers.first { $0.id == expiredReviewPeerID } }
    func dismissReviewExpiry() { expiredReviewPeerID = nil }
    var incomingPeerLabel: String? {
        peers.first { $0.id == shownIncomingPeerID }?.label ?? incomingPeerName
    }
    var shownIncomingPeerID: UUID? {
        incomingDecision?.peerID ?? peers.first { activeReceipts.contains($0.id) }?.id ?? activeReceipts.first
    }
    var incomingPeerName: String? {
        peers.first { $0.id == shownIncomingPeerID }?.name
            ?? (shownIncomingPeerID != nil && shownIncomingPeerID == pendingPeerID ? "设备 \(nextPeerNumber)" : nil)
    }

    private struct Delivery {
        let id: UUID
        let peerID: UUID
        let channel: PairingChannel
        let items: [SourceItemID]
        let shared: BackupRunner.SharedSelection
    }

    private var connections: [UUID: PeerConnection] = [:]
    private var pendingPeerID: UUID?
    private var reconnectingPeerID: UUID?
    private var nextPeerNumber = 1
    private var displayedDelivery: (peer: UUID, batch: UUID)?
    private var queuedDeliveries: [Delivery] = []
    private var activeDeliveries: [UUID: (delivery: Delivery, task: Task<Void, Never>)] = [:]
    private var activeReceipts: Set<UUID> = []
    private var receipts: [UUID: LANBatchUpdate] = [:]
    private var receiptPhotos: [UUID: PhotoTransferProgress] = [:]
    private var lastReceiptPeerID: UUID?

    // Return offers and new drafts dismiss the summary without erasing the result in the device row.
    private var displayedPeer: Peer? {
        guard let displayedDelivery else { return nil }
        return peers.first { $0.id == displayedDelivery.peer && $0.lastDeliveryID == displayedDelivery.batch }
    }

    var singleRecipientProgressID: UUID? {
        guard peers.count == 1, let peer = displayedPeer, peer.isConnected, peer.isWeb == peer.lastDeliveryWasWeb,
              peer.lastSelection?.id == selection?.id,
              peer.phase == .sending || peer.phase == .finished else { return nil }
        return peer.id
    }

    var sendPhase: SendPhase {
        switch displayedPeer?.phase {
        case .queued, .awaitingAcceptance: .awaitingAcceptance
        case .sending: .sending
        case .finished: .finished
        case .failed: .interrupted
        default: .selecting
        }
    }

    struct NearbyPairingFailure: Error {
        let message: String
    }

    var progress: BackupProgress? { displayedPeer?.progress }
    var incomingProgress: LANBatchUpdate? {
        (shownIncomingPeerID ?? lastReceiptPeerID).flatMap { receipts[$0] }
    }
    func incomingResult(for peerID: UUID) -> LANBatchUpdate? { receipts[peerID] }
    func incomingPhoto(for peerID: UUID) -> PhotoTransferProgress? { receiptPhotos[peerID] }
    func isReceiving(from peerID: UUID) -> Bool { activeReceipts.contains(peerID) }
    var outgoingPhotoProgress: PhotoTransferProgress? { displayedPeer?.photoProgress }
    var incomingPhotoProgress: PhotoTransferProgress? { shownIncomingPeerID.flatMap { receiptPhotos[$0] } }
    private(set) var incomingCount: Int?
    var isRunning: Bool { !queuedDeliveries.isEmpty || !activeDeliveries.isEmpty }
    private(set) var records: [BackupRecord] = []
    private(set) var libraryReadError: String?
    private var inventoryTask: Task<Void, Never>?
    private var loadedRevision: UInt64?
    private var requestedRevision: UInt64?
    static let libraryDidChange = Notification.Name("Memolight.libraryDidChange")
    private var libraryRequest: UUID?
    private var isPreparingLibrary = false
    var isLoadingLibrary: Bool { isPreparingLibrary || libraryRequest != nil || inventoryTask != nil }
    private(set) var notice: String?
    enum JoinRecovery { case retry, replaceCode, searchNearby }
    private(set) var joinIssue: (message: String, recovery: JoinRecovery)?
    var pairingCode = "" {
        didSet {
            if pairingCode != oldValue { joinIssue = nil }
        }
    }
    var joiningChannel: PairingChannel? {
        guard isBusy, !isHostingInvitation, !hasPendingPeer else { return nil }
        return pairingChannel
    }
    // Encode once per invitation. Nearby sessions have no shareable QR payload.
    private var ticket: (invitation: LANInvitation, payload: String?)?
    var invitation: LANInvitation? { ticket?.invitation }
    var invitationPayload: String? { ticket?.payload }
    var miniProgramPayload: String? { ticket?.payload == nil ? nil : host?.miniProgramPayload }
    private(set) var webFingerprint: String?

    private static func displayFingerprint(_ invitation: LANInvitation) -> String {
        let hex = invitation.fingerprintHex.uppercased()
        return stride(from: 0, to: hex.count, by: 8).map { hex.dropFirst($0).prefix(8) }.joined(separator: " ")
    }
    private var pairingChannel: PairingChannel?
    var activeChannel: PairingChannel? { pairingChannel ?? peers.first { $0.isConnected }?.channel }
    var activeChannelTitle: String? {
        if webFingerprint != nil { return "局域网 · 网页" }
        return pairingChannel?.title ?? peers.first { $0.isConnected }?.channelTitle
    }
    var invitationStatus: String? {
        guard invitation != nil else { return nil }
        if webFingerprint != nil { return "等待浏览器连接" }
        if publishesNearby { return "等待附近设备" }
        return pairingChannel == .localNetwork ? "等待扫码" : "等待连接"
    }
    var nearbyVerificationCode: String? { session?.nearbyVerificationCode }
    private var releaseNearby: (() -> Void)?
    var isReceivingBatch: Bool { !activeReceipts.isEmpty }
    var canChooseTargets: Bool { !pairingInProgress && !isPairingAdditionalDevice }
    var selectedPeers: [Peer] { peers.filter { $0.isConnected && $0.isSelected } }
    private func isAvailable(_ id: UUID) -> Bool {
        incomingDecision?.peerID != id && !isReceiving(from: id) && activeDeliveries[id] == nil
            && !queuedDeliveries.contains { $0.peerID == id }
    }
    var canSend: Bool { canChooseTargets && peers.contains { $0.isConnected && isAvailable($0.id) } }
    var sendingBlocker: String? {
        guard canChooseTargets else { return "请先完成或取消配对。" }
        guard !selectedPeers.isEmpty else { return "请勾选接收设备。" }
        if let busy = selectedPeers.first(where: { !isAvailable($0.id) }) {
            return "\(busy.name) 正在处理另一批照片。请等它空闲，或取消勾选后发送给其他设备。"
        }
        return nil
    }
    var canSendToSelection: Bool { selectionCount > 0 && sendingBlocker == nil }
    var isReady: Bool { peers.contains { $0.isConnected } }
    private(set) var isBusy = false
    var folder: URL? { library?.repository.root }
    private(set) var selection: Selection?
    var selectionCount: Int { selection?.items.count ?? 0 }
    struct NearbyPublication {
        let start: (LANHost, Bool, @escaping @MainActor (String) -> Void) async throws -> Void
        let accepted: () -> Void
        let cancel: () -> Void
    }

    private var connectionInProgress: Bool { isBusy || hasSession || invitation != nil }
    private var pairingInProgress: Bool { isBusy || hasPendingPeer || invitation != nil }
    var canModifyPeers: Bool {
        !pairingInProgress && !isPairingAdditionalDevice && incomingCount == nil
    }
    var canStartPairing: Bool {
        Self.allowsAddingDevice(connected: connections.count, pairing: pairingInProgress,
                                pendingReview: incomingDecision != nil) && (!isReady || isPairingAdditionalDevice)
    }
    private(set) var publishesNearby = false
    private(set) var isHostingInvitation = false

    private(set) var selectedChannel = PairingChannel.localNetwork
    private var savedParameters = PairingChannelForm()
    var settingsDraft = PairingChannelForm() {
        didSet {
            for profile in SavedConnectionSettings.Profile.allCases where !settingsDraft.matches(oldValue, for: profile) {
                profileFeedback[profile] = nil
            }
        }
    }
    private var profileFeedback: [SavedConnectionSettings.Profile: String] = [:]
    private(set) var relayKeyUnavailable = false
    private var draftBaselines: [SavedConnectionSettings.Profile: LocalConfiguration] = [:]

    func settingsFeedback(for channel: PairingChannel) -> String? {
        channel.storedProfile.flatMap { profileFeedback[$0] }
    }

    func hasSettingsChanges(for channel: PairingChannel) -> Bool {
        channel.storedProfile.map { hasDraftChanges(for: $0) } ?? false
    }

    private func hasDraftChanges(for profile: SavedConnectionSettings.Profile) -> Bool {
        let original = draftBaselines[profile].map(PairingChannelForm.init) ?? PairingChannelForm()
        return !settingsDraft.matches(original, for: profile)
    }

    var relayIssues: PairingChannelForm.RelayIssues {
        guard hasDraftChanges(for: .relay), let baseline = draftBaselines[.relay] else { return .init() }
        return settingsDraft.relayIssues(updating: baseline.connectionSettings)
    }

    func settingsValidationMessage(for channel: PairingChannel) -> String? {
        guard let profile = channel.storedProfile, hasDraftChanges(for: profile), let baseline = draftBaselines[profile] else { return nil }
        if profile == .relay {
            let issues = relayIssues
            return issues.host ?? issues.port ?? issues.key
        }
        do {
            _ = try settingsDraft.settings(for: profile, updating: baseline.connectionSettings)
            return nil
        } catch {
            return (error as? LocalizedError)?.errorDescription
        }
    }

    var pairingGuidance: String? {
        guard (try? savedParameters.route(for: selectedChannel)) == nil else { return nil }
        switch selectedChannel {
        case .localNetwork, .bluetooth: return nil
        case .tailscale: return "尚未配置 Tailscale 地址。"
        case .relay: return relayKeyUnavailable ? "无法读取已保存的中继访问密钥。" : "尚未配置公网中继参数。"
        }
    }

    private let configurationIO = ConfigurationIO()
    private var configurationEpoch = UUID()
    private var changingProfiles: Set<SavedConnectionSettings.Profile> = []
    private var host: LANHost?
    private let storeOverride: LocalConfigurationStore?
    private let startHost: @Sendable (BackupAccessRoute, String, Bool) async throws -> LANHost
    private var configurationStore: LocalConfigurationStore {
        get throws { try storeOverride ?? .applicationStore() }
    }

    #if os(macOS)
    private(set) var folderSettingsError: String?
    private var currentBookmark: Data?
    private let legacyPreferences: UserDefaults

    init(configurationStore: LocalConfigurationStore? = nil, legacyPreferences: UserDefaults = .standard,
         startHost: @escaping @Sendable (BackupAccessRoute, String, Bool) async throws -> LANHost = LANHost.start) {
        storeOverride = configurationStore
        self.legacyPreferences = legacyPreferences
        self.startHost = startHost
    }
    #else
    init(configurationStore: LocalConfigurationStore? = nil,
         startHost: @escaping @Sendable (BackupAccessRoute, String, Bool) async throws -> LANHost = LANHost.start) {
        storeOverride = configurationStore
        self.startHost = startHost
    }
    #endif
    private var session: LANSession?
    private var batchReceiver: BatchLibraryReceiver?
    private var library: BackupLibraryAccess?
    private var task: Task<Void, Never>?
    private var monitor: Task<Void, Never>?
    private var operation = UUID()
    private var incomingDecision: (id: UUID, peerID: UUID, deadline: ContinuousClock.Instant, continuation: CheckedContinuation<LANBatchDecision, Never>)?

    var hasSession: Bool { hasPendingPeer || isReady }

    func showNotice(_ message: String) {
        notice = message
    }

    func resetJoinForm() {
        if joinIssue?.recovery == .retry { task?.cancel() }
        pairingCode = ""
        joinIssue = nil
    }

    private func report(_ error: any Error, fallback: String, nearby: Bool = false) {
        if let failure = error as? NearbyPairingFailure {
            notice = failure.message
            return
        }
        if let failure = error as? LANError {
            if nearby {
                switch failure {
                case .invitationExpired:
                    notice = "附近配对已过期，请重新开启附近配对。"
                    return
                case .invalidInvitation, .invitationUsed, .authenticationFailed:
                    notice = "无法验证本次附近邀请，请在发出邀请的设备上重新开启配对。"
                    return
                default: break
                }
            }
            if let channel = activeChannel, failure == .networkUnavailable || failure == .timedOut {
                notice = channel.connectionHelp
            } else {
                notice = failure.errorDescription ?? fallback
            }
        } else if let failure = error as? BackupError {
            notice = failure.errorDescription ?? fallback
        } else {
            notice = fallback
        }
    }

    func load() async {
        isPreparingLibrary = true
        defer { isPreparingLibrary = false }
        do { try await readPreferences() }
        catch { report(error, fallback: "无法读取本机设置，请重试。") }
        #if os(iOS)
        if library == nil { await openAppLibrary() }
        #endif
        await refresh(force: false)
    }

    private func readPreferences(discarding profile: SavedConnectionSettings.Profile? = nil) async throws {
        let epoch = configurationEpoch
        let store = try configurationStore
        #if os(macOS)
        let legacy = legacyPreferences.data(forKey: "backupFolder")
        #else
        let legacy: Data? = nil
        #endif
        let configuration = try await configurationIO.perform {
            try store.configuration(importingLegacyBookmark: legacy)
        }
        guard epoch == configurationEpoch, !Task.isCancelled else { return }
        #if os(macOS)
        if let legacy, legacyPreferences.data(forKey: "backupFolder") == legacy {
            legacyPreferences.removeObject(forKey: "backupFolder")
        }
        #endif
        savedParameters = PairingChannelForm(configuration)
        relayKeyUnavailable = configuration.relayKeyUnavailable
        for item in SavedConnectionSettings.Profile.allCases {
            // A dirty draft keeps its original snapshot so conflicts remain detectable.
            if item == profile || draftBaselines[item] == nil || !hasDraftChanges(for: item) {
                draftBaselines[item] = configuration
                settingsDraft.replace(item, with: savedParameters)
            }
        }
        #if os(macOS)
        // The connected session keeps its receive authorization until it ends.
        if !connectionInProgress, libraryRequest == nil, let bookmark = configuration.folderBookmark,
           library == nil || currentBookmark != bookmark {
            await openLibrary(fallback: "无法打开已保存的接收位置，请重新选择文件夹。") {
                var stale = false
                let base = try URL(resolvingBookmarkData: bookmark, options: .withSecurityScope,
                                   relativeTo: nil, bookmarkDataIsStale: &stale)
                let opened = try BackupLibraryAccess(base: base)
                let current = stale ? try base.bookmarkData(options: .withSecurityScope) : bookmark
                if stale { try store.setFolderBookmark(current) }
                return (opened, current)
            }
        }
        #endif
    }

    func refreshSavedParameters() async {
        do { try await readPreferences() }
        catch {
            let message = (error as? BackupError)?.errorDescription ?? "无法读取本机设置，请重试。"
            for profile in SavedConnectionSettings.Profile.allCases { profileFeedback[profile] = message }
        }
    }

    func isChangingSettings(for channel: PairingChannel) -> Bool {
        channel.storedProfile.map { changingProfiles.contains($0) } ?? false
    }

    func discardSettings(for channel: PairingChannel) async {
        guard let profile = channel.storedProfile, changingProfiles.insert(profile).inserted else { return }
        let epoch = configurationEpoch
        defer { if epoch == configurationEpoch { changingProfiles.remove(profile) } }
        do {
            try await readPreferences(discarding: profile)
            if epoch == configurationEpoch { profileFeedback[profile] = nil }
        } catch {
            if epoch == configurationEpoch {
                profileFeedback[profile] = (error as? LocalizedError)?.errorDescription ?? "无法读取本机设置，请重试。"
            }
        }
    }

    func saveSettings(for channel: PairingChannel) async {
        guard let profile = channel.storedProfile, changingProfiles.insert(profile).inserted else { return }
        let epoch = configurationEpoch
        defer { if epoch == configurationEpoch { changingProfiles.remove(profile) } }
        do {
            guard let baseline = draftBaselines[profile] else {
                throw BackupError.storage("无法读取本机配置，请重试。")
            }
            let settings = try settingsDraft.settings(for: profile, updating: baseline.connectionSettings)
            let store = try configurationStore
            try await configurationIO.perform {
                try store.setBackupPreferences(connectionSettings: settings, for: profile, replacing: baseline)
            }
            guard epoch == configurationEpoch else { return }
            try await readPreferences(discarding: profile)
            if epoch == configurationEpoch { profileFeedback[profile] = "已保存。" }
        } catch {
            if epoch == configurationEpoch {
                profileFeedback[profile] = (error as? LocalizedError)?.errorDescription ?? "无法保存本机设置，请重试。"
            }
        }
    }

    #if os(macOS)
    var canChooseFolder: Bool {
        libraryRequest == nil && (!connectionInProgress || (library == nil && (isReady || incomingCount != nil)))
    }

    func useBackupFolder(_ base: URL) async {
        guard canChooseFolder else { return }
        do {
            let store = try configurationStore
            await openLibrary(fallback: "无法打开选定的备份位置。请检查目录权限和剩余空间。") {
                let opened = try BackupLibraryAccess(base: base)
                let bookmark = try base.bookmarkData(options: .withSecurityScope)
                try store.setFolderBookmark(bookmark)
                return (opened, bookmark)
            }
        } catch {
            report(error, fallback: "无法保存备份位置。请检查目录权限和剩余空间。")
            folderSettingsError = notice
        }
    }
    #else
    private func openAppLibrary() async {
        await openLibrary(fallback: "无法准备备份库。请检查设备存储空间后重试。") {
            let base = try FileManager.default.url(
                for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
            )
            return (try BackupLibraryAccess(base: base), nil)
        }
    }
    #endif

    private func openLibrary(
        fallback: String, prepare: @escaping @Sendable () throws -> (BackupLibraryAccess, Data?)
    ) async {
        guard libraryRequest == nil else { return }
        let id = UUID()
        libraryRequest = id
        defer { if id == libraryRequest { libraryRequest = nil } }
        do {
            let (opened, bookmark) = try await configurationIO.perform(prepare)
            guard id == libraryRequest, !Task.isCancelled else { return }
            #if os(macOS)
            currentBookmark = bookmark
            folderSettingsError = nil
            #endif
            replaceLibrary(with: opened)
        } catch {
            guard id == libraryRequest, !Task.isCancelled else { return }
            report(error, fallback: fallback)
            #if os(macOS)
            folderSettingsError = notice
            #endif
        }
    }

    func select(items: [SourceItemID], source: any PhotoSource, files: [URL] = []) {
        guard canSend else { return }
        selection = items.isEmpty ? nil : Selection(items: items, source: source, files: files)
        displayedDelivery = nil
        notice = nil
    }

    func beginAddingDevice() {
        guard canAddDevice else { return }
        isPairingAdditionalDevice = true
        notice = nil
    }

    func setPeerSelected(_ id: UUID, selected: Bool) {
        guard canChooseTargets, let index = peers.firstIndex(where: { $0.id == id && $0.isConnected }) else { return }
        peers[index].isSelected = selected
    }

    func removePeer(_ id: UUID) {
        guard canModifyPeers, connections[id] == nil else { return }
        if expiredReviewPeerID == id { dismissReviewExpiry() }
        peers.removeAll { $0.id == id }
        receipts[id] = nil
        if displayedDelivery?.peer == id { displayedDelivery = nil }
    }

    func selectChannel(_ channel: PairingChannel) {
        guard channel != selectedChannel else { return }
        selectedChannel = channel
        // An accepted connection owns its transport. A pending invitation can be withdrawn immediately.
        if isHostingInvitation {
            resetPairing(keepOpen: true)
            notice = nil
        } else if !hasSession {
            notice = nil
        }
    }

    func startPairing(nearby: NearbyPublication? = nil) {
        startPairing(nearby: nearby, webHost: nil)
    }

    #if os(macOS)
    func startWebPairing(using start: @escaping @Sendable () async throws -> LANHost = LANHost.startWeb) {
        guard selectedChannel == .localNetwork else { return }
        startPairing(nearby: nil, webHost: start)
    }
    #endif

    private func startPairing(nearby: NearbyPublication?, webHost: (@Sendable () async throws -> LANHost)?) {
        guard canStartPairing else { return }
        if let pairingGuidance {
            notice = pairingGuidance
            return
        }
        let channel = selectedChannel
        if channel == .bluetooth && nearby == nil { return }
        let publication = channel.storedProfile == nil ? nearby : nil
        resetJoinForm()
        pairingChannel = channel
        isBusy = true
        isHostingInvitation = true
        notice = nil
        releaseNearby = publication?.cancel
        publishesNearby = publication != nil
        let current = UUID()
        operation = current
        task = Task { [self] in
            defer { if operation == current { isBusy = false } }
            guard operation == current, !Task.isCancelled else { return }
            do {
                let route: BackupAccessRoute?
                do {
                    if channel.storedProfile != nil { try await readPreferences() }
                    guard operation == current, !Task.isCancelled else { return }
                    if let guidance = pairingGuidance { throw BackupError.storage(guidance) }
                    route = try savedParameters.route(for: channel)
                } catch {
                    throw BackupError.storage((error as? LocalizedError)?.errorDescription ?? "无法读取此渠道的接入参数。")
                }
                let accessKey = channel == .relay ? savedParameters.relayAccessKey : ""
                let newHost: LANHost
                if let webHost {
                    newHost = try await webHost()
                } else if let route {
                    newHost = try await startHost(route, accessKey, publication != nil)
                } else {
                    newHost = try await LANHost.startBluetooth()
                }
                guard operation == current, !Task.isCancelled else { await newHost.cancel(); return }
                host = newHost
                if let publication {
                    await newHost.allowNearby()
                    try await publication.start(newHost, channel == .bluetooth) { [weak self] message in
                        guard let self, self.operation == current, self.publishesNearby else { return }
                        self.resetPairing(keepOpen: true)
                        self.notice = message
                    }
                    guard operation == current, !Task.isCancelled else { await newHost.cancel(); return }
                }
                let webLink = newHost.webURL?.absoluteString
                webFingerprint = webLink == nil ? nil : Self.displayFingerprint(newHost.invitation)
                ticket = (newHost.invitation, publication == nil ? webLink ?? newHost.invitation.qrPayload : nil)
                let connected = try await newHost.accept()
                guard operation == current, !Task.isCancelled else { await connected.disconnect(); return }
                host = nil
                ticket = nil
                publishesNearby = false
                isHostingInvitation = false
                publication?.accepted()
                setSession(connected, channel: channel)
            } catch {
                guard operation == current, !Task.isCancelled else { return }
                releaseNearby?()
                releaseNearby = nil
                let failedHost = host
                host = nil
                ticket = nil
                webFingerprint = nil
                publishesNearby = false
                isHostingInvitation = false
                if webHost != nil {
                    switch error as? LANError {
                    case .invitationExpired: notice = "网页链接已过期，请重新开启网页传输。"
                    case .networkUnavailable, .timedOut:
                        notice = "网页传输不可用。请连接有局域网 IPv4 地址的 Wi-Fi 或有线网络，并允许访问本地网络。"
                    default: report(error, fallback: "无法开启网页传输，请检查网络后重试。")
                    }
                } else {
                    report(error, fallback: publication == nil ? channel.connectionHelp : "无法开启附近配对，请重试。",
                           nearby: publication != nil)
                }
                pairingChannel = nil
                await failedHost?.cancel()
            }
        }
    }

    func cancelHostingInvitation() {
        guard isHostingInvitation else { return }
        cancelPairing()
    }

    func appDidEnterBackground() {
        guard isHostingInvitation else { return }
        // A published remote code can be shared in another app within the existing invitation lifetime.
        if pairingChannel?.storedProfile != nil, let invitation, invitation.expiresAt > Date() { return }
        cancelHostingInvitation()
        notice = "邀请已取消。返回后可以重新创建配对邀请。"
    }

    func join(_ code: String, using connect: @escaping (LANInvitation) async throws -> LANSession = {
        try await LANSession.connect(invitation: $0)
    }) {
        guard canStartPairing else { return }
        do {
            let invitation = try LANInvitation.forJoin(code.trimmingCharacters(in: .whitespacesAndNewlines))
            let channel = PairingChannel(invitation.accessRoute)
            joinConnection(channel: channel, invitation: invitation, release: nil) {
                try await (connect(invitation), channel)
            }
        } catch {
            resetJoinForm()
            notice = nil
            joinIssue = ((error as? LANError)?.errorDescription ?? "请重新获取配对码。", .replaceCode)
        }
    }

    func joinNearby(channel: PairingChannel, release: @escaping () -> Void,
                    connect: @escaping () async throws -> (LANSession, PairingChannel)) {
        joinConnection(channel: channel, invitation: nil, release: release, connect: connect)
    }

    private func joinConnection(channel: PairingChannel, invitation: LANInvitation?, release: (() -> Void)?,
                                connect: @escaping () async throws -> (LANSession, PairingChannel)) {
        guard canStartPairing else { return }
        resetJoinForm()
        isBusy = true
        notice = nil
        pairingChannel = channel
        releaseNearby = release
        let current = UUID()
        operation = current
        task = Task { [self] in
            defer { if operation == current { isBusy = false } }
            guard operation == current, !Task.isCancelled else { return }
            do {
                let (connected, channel) = try await connect()
                guard operation == current, !Task.isCancelled else { await connected.disconnect(); return }
                setSession(connected, channel: channel)
            } catch {
                guard operation == current, !Task.isCancelled else { return }
                releaseNearby?()
                releaseNearby = nil
                report(error, fallback: channel.connectionHelp, nearby: release != nil)
                let message = notice ?? channel.connectionHelp
                notice = nil
                pairingChannel = nil
                guard let invitation else {
                    joinIssue = (message, .searchNearby)
                    return
                }
                switch error as? LANError {
                case .networkUnavailable, .timedOut, .relayUnavailable, .tailscaleUnavailable, .sessionBusy:
                    let remaining = invitation.expiresAt.timeIntervalSinceNow
                    guard remaining > 0 else {
                        if channel == .localNetwork {
                            joinIssue = ("未能核实邀请，请核对两台设备的系统时间和网络，再让对方生成新码。", .replaceCode)
                        } else {
                            expireJoinCode()
                        }
                        return
                    }
                    pairingCode = invitation.qrPayload
                    joinIssue = (message, .retry)
                    // A retry uses the original ticket and never extends the invitation lifetime.
                    task = Task { [weak self] in
                        try? await Task.sleep(for: .seconds(min(remaining, LANInvitation.lifetime)))
                        guard let self, !Task.isCancelled, operation == current, joinIssue?.recovery == .retry else { return }
                        expireJoinCode()
                    }
                default:
                    joinIssue = (message, .replaceCode)
                }
            }
        }
    }

    private func expireJoinCode() {
        pairingCode = ""
        joinIssue = (LANError.invitationExpired.errorDescription ?? "请重新获取配对码。", .replaceCode)
    }

    func setSession(_ connection: LANSession, channel: PairingChannel = .localNetwork) {
        session = connection
        pairingChannel = channel
        pendingPeerID = reconnectingPeerID ?? UUID()
        monitor?.cancel()
        monitor = Task { [weak self] in
            await connection.waitForDisconnect()
            guard !Task.isCancelled else { return }
            let expired = await connection.reviewExpired
            self?.connectionEnded(connection, reviewExpired: expired)
        }
    }

    func approve(verifiedNearby: Bool = false) {
        guard let connection = session, let peerID = pendingPeerID, let channel = pairingChannel, !isBusy,
              connection.nearbyVerificationCode == nil || verifiedNearby else { return }
        let receiver = BatchLibraryReceiver()
        batchReceiver = receiver
        notice = nil
        isBusy = true
        let current = UUID()
        operation = current
        task = Task { [self, connection] in
            defer { if operation == current { isBusy = false } }
            do {
                try await connection.approve(
                    receiver: receiver,
                    onBatchDecision: { [weak self, weak connection] count in
                        guard let connection else { return .decline }
                        return await self?.confirmIncoming(count, on: connection) ?? .decline
                    },
                    onPhotoProgress: { [weak self, weak connection] update in
                        guard let connection else { return }
                        await self?.updateIncomingPhoto(update, on: connection)
                    },
                    onBatchUpdate: { [weak self, weak connection] update in
                        guard let connection else { return }
                        await self?.updateIncoming(update, on: connection)
                    }
                )
                guard !Task.isCancelled, session === connection else { return }
                connections[peerID] = PeerConnection(session: connection, receiver: receiver,
                                                     releaseNearby: releaseNearby, monitor: monitor)
                if let index = peers.firstIndex(where: { $0.id == peerID }) {
                    peers[index].channel = channel
                    peers[index].isWeb = webFingerprint != nil
                    peers[index].displayID = connection.displayID
                    peers[index].connectionID = UUID()
                    peers[index].declinedIncoming = false
                    peers[index].isConnected = true
                    peers[index].isSelected = true
                    peers[index].message = nil
                } else {
                    peers.append(Peer(id: peerID, name: "设备 \(nextPeerNumber)", channel: channel,
                                      displayID: connection.displayID, isWeb: webFingerprint != nil))
                    nextPeerNumber += 1
                }
                session = nil
                pendingPeerID = nil
                pairingChannel = nil
                webFingerprint = nil
                batchReceiver = nil
                releaseNearby = nil
                monitor = nil
                isPairingAdditionalDevice = false
                reconnectingPeerID = nil
            } catch {
                if !Task.isCancelled && session === connection {
                    report(error, fallback: "无法确认配对。请断开连接并重新配对。")
                }
            }
        }
    }

    private func peerID(for connection: LANSession) -> UUID? {
        if session === connection { return pendingPeerID }
        return connections.first { $0.value.session === connection }?.key
    }

    private func hasTransferSlot(channel: PairingChannel, excluding peerID: UUID? = nil) -> Bool {
        var claimed = activeDeliveries.mapValues { $0.delivery.channel }
        for id in activeReceipts {
            claimed[id] = peers.first { $0.id == id }?.channel ?? pairingChannel
        }
        if let waiting = incomingDecision?.peerID {
            claimed[waiting] = peers.first { $0.id == waiting }?.channel ?? pairingChannel
        }
        if let peerID { claimed[peerID] = nil }
        return claimed.count < 2 && (channel != .bluetooth || !claimed.values.contains(.bluetooth))
    }

    private func confirmIncoming(_ count: Int, on connection: LANSession) async -> LANBatchDecision {
        guard let deadline = await connection.reviewDeadline, let peerID = peerID(for: connection),
              let channel = peers.first(where: { $0.id == peerID })?.channel ?? pairingChannel else { return .decline }
        // A return offer follows the preceding batch acknowledgement on this link.
        guard incomingDecision == nil, !queuedDeliveries.contains(where: { $0.peerID == peerID }),
              hasTransferSlot(channel: channel, excluding: peerID) else { return .busy }
        let id = UUID()
        return await withTaskCancellationHandler {
            guard !Task.isCancelled else { return .decline }
            return await withCheckedContinuation { continuation in
                if let index = peers.firstIndex(where: { $0.id == peerID }) {
                    peers[index].declinedIncoming = false
                }
                incomingDecision = (id, peerID, deadline, continuation)
                incomingCount = count
                if displayedDelivery?.peer == peerID { displayedDelivery = nil }
                notice = nil
            }
        } onCancel: {
            Task { @MainActor in self.resolveIncoming(false, matching: id) }
        }
    }

    func reviewIncoming(_ requestID: UUID) -> Bool {
        guard let pending = incomingDecision, pending.id == requestID, .now < pending.deadline else { return false }
        reviewedRequestID = requestID
        return true
    }

    func respond(to requestID: UUID, accepted: Bool) {
        guard reviewedRequestID == requestID, let pending = incomingDecision,
              pending.id == requestID, .now < pending.deadline else { return }
        resolveIncoming(accepted)
    }

    private func resolveIncoming(_ accepted: Bool, matching id: UUID? = nil) {
        guard let incomingDecision, id == nil || id == incomingDecision.id else { return }
        let peerID = incomingDecision.peerID
        if accepted {
            guard ContinuousClock.now < incomingDecision.deadline else { return }
            let receiver = connections[peerID]?.receiver ?? (peerID == pendingPeerID ? batchReceiver : nil)
            guard let library, let receiver else { return }
            receiver.library = library
            activeReceipts.insert(peerID)
            receipts[peerID] = nil
            lastReceiptPeerID = peerID
        }
        if let index = peers.firstIndex(where: { $0.id == peerID }) {
            peers[index].declinedIncoming = !accepted && id == nil
        }
        self.incomingDecision = nil
        reviewedRequestID = nil
        incomingCount = nil
        incomingDecision.continuation.resume(returning: accepted ? .accept : .decline)
        launchDeliveries()
    }

    private func updateIncoming(_ update: LANBatchUpdate, on connection: LANSession) {
        guard let peerID = peerID(for: connection), activeReceipts.contains(peerID) else { return }
        receipts[peerID] = update
        if update.isFinished {
            receiptPhotos[peerID] = nil
            activeReceipts.remove(peerID)
            (connections[peerID]?.receiver ?? batchReceiver)?.library = nil
            if update.stored > 0 { refreshAfterReceiving() }
            launchDeliveries()
        }
    }

    private func updateIncomingPhoto(_ update: PhotoTransferProgress?, on connection: LANSession) {
        guard let peerID = peerID(for: connection), activeReceipts.contains(peerID) else { return }
        receiptPhotos[peerID] = update
    }

    func send(expectedConnections: [UUID]? = nil, selectionID: UUID? = nil) {
        send(expectedConnections: expectedConnections, selectionID: selectionID, reviewed: false)
    }

    private func send(expectedConnections: [UUID]?, selectionID: UUID?, reviewed: Bool) {
        let targets = selectedPeers
        guard let selection, selectionID == nil || selection.id == selectionID,
              expectedConnections == nil || targets.map(\.connectionID) == expectedConnections else {
            notice = "选片或接收设备已变化。请核对后重新发送。"
            return
        }
        if let sendingBlocker {
            notice = sendingBlocker
            return
        }
        enqueue(targets, selection: selection, reviewed: reviewed)
    }

    func canRetryPeer(_ id: UUID) -> Bool {
        peers.contains { $0.id == id && $0.isConnected && $0.lastSelection != nil } && isAvailable(id)
    }

    func retryPeer(_ shown: Peer) { retryPeer(shown, reviewed: false) }

    private func retryPeer(_ shown: Peer, reviewed: Bool) {
        guard canRetryPeer(shown.id),
              let peer = peers.first(where: { $0.id == shown.id && $0.connectionID == shown.connectionID }),
              peer.lastDeliveryID == shown.lastDeliveryID, let previous = peer.lastSelection else { return }
        if peer.phase == .finished, peer.progress?.failed == 0, !peer.isSelected {
            notice = "请先勾选 \(peer.name)，再重发同一批。"
            return
        }
        enqueue([peer], selection: previous, retry: peer, reviewed: reviewed)
    }

    func reconnectPeer(_ id: UUID) {
        guard canAddDevice, let peer = peers.first(where: { $0.id == id && !$0.isConnected }) else { return }
        if expiredReviewPeerID == id { dismissReviewExpiry() }
        selectChannel(peer.channel)
        reconnectingPeerID = id
        isPairingAdditionalDevice = true
        notice = nil
    }

    private func enqueue(_ targets: [Peer], selection: Selection, retry: Peer? = nil, reviewed: Bool) {
        if !reviewed && selection.needsReview {
            sendReview = SendReview(selection: selection, submission: selection.lastSubmission,
                                    retry: retry, connections: targets.map(\.connectionID))
            return
        }
        let id = UUID()
        selection.lastSubmission = id
        displayedDelivery = targets.count == 1 ? (targets[0].id, id) : nil
        notice = nil
        let targetIDs = Set(targets.map(\.id))
        let shared = BackupRunner.SharedSelection(source: selection.source, recipients: targetIDs, identity: selection.identity)
        for index in peers.indices where targetIDs.contains(peers[index].id) {
            let peerID = peers[index].id
            peers[index].lastSelection = selection
            peers[index].lastDeliveryID = id
            peers[index].lastDeliveryWasWeb = peers[index].isWeb
            peers[index].phase = .queued
            peers[index].progress = BackupProgress(total: selection.items.count)
            peers[index].photoProgress = nil
            peers[index].message = nil
            queuedDeliveries.append(Delivery(id: id, peerID: peerID, channel: peers[index].channel,
                                             items: selection.items, shared: shared))
        }
        launchDeliveries()
    }

    private func launchDeliveries() {
        while let index = queuedDeliveries.firstIndex(where: {
            incomingDecision?.peerID != $0.peerID && !activeReceipts.contains($0.peerID) && hasTransferSlot(channel: $0.channel)
        }) {
            let delivery = queuedDeliveries.remove(at: index)
            let id = delivery.peerID
            guard let connection = connections[id]?.session, let peerIndex = peers.firstIndex(where: { $0.id == id }) else {
                continue
            }
            peers[peerIndex].phase = .awaitingAcceptance
            let worker = Task { [self] in
                await deliver(delivery, on: connection)
                await delivery.shared.withdraw(id)
                guard activeDeliveries[id]?.delivery.id == delivery.id else { return }
                activeDeliveries[id] = nil
                launchDeliveries()
            }
            activeDeliveries[id] = (delivery, worker)
        }
    }

    private func deliver(_ delivery: Delivery, on connection: LANSession) async {
        let peerID = delivery.peerID
        let batchID = delivery.id
        let items = delivery.items
        guard activeDelivery(peerID, on: connection, batchID: batchID) != nil else { return }
        do {
            let accepted = try await connection.beginBatch(count: items.count)
            guard let index = activeDelivery(peerID, on: connection, batchID: batchID) else { return }
            guard accepted else {
                completeDelivery(at: index, phase: .declined, batchID: batchID,
                                 message: "接收端拒绝了本批照片。可以重新发送这一批。")
                return
            }
            peers[index].phase = .sending
            let onPhoto: PhotoProgressObserver = { [weak self] update in
                await self?.updateOutgoingPhoto(update, peerID: peerID, on: connection, batchID: batchID)
            }
            let onCounts: @Sendable (BackupProgress) async -> Void = { [weak self] update in
                await self?.updateOutgoingCounts(update, peerID: peerID, on: connection, batchID: batchID)
            }
            let result = await BackupRunner().run(items: items, selection: delivery.shared, recipient: peerID,
                                                  receiver: connection, onPhotoProgress: onPhoto, onProgress: onCounts)
            guard activeDelivery(peerID, on: connection, batchID: batchID) != nil else { return }
            if result.interrupted {
                disconnectPeer(peerID)
                return
            }
            try await connection.finishBatch(failed: result.failed)
            if let index = activeDelivery(peerID, on: connection, batchID: batchID) {
                completeDelivery(at: index, phase: .finished, batchID: batchID)
            }
        } catch LANError.sessionBusy {
            if let index = activeDelivery(peerID, on: connection, batchID: batchID) {
                completeDelivery(at: index, phase: .failed, batchID: batchID,
                                 message: "对方正在处理其他批次，请稍后重试这一批。")
            }
        } catch {
            guard activeDelivery(peerID, on: connection, batchID: batchID) != nil else { return }
            disconnectPeer(peerID)
        }
    }

    private func activeDelivery(_ peerID: UUID, on connection: LANSession, batchID: UUID) -> Int? {
        guard activeDeliveries[peerID]?.delivery.id == batchID,
              connections[peerID]?.session === connection else { return nil }
        return peers.firstIndex { $0.id == peerID }
    }

    private func completeDelivery(at index: Int, phase: DeliveryPhase, batchID: UUID, message: String? = nil) {
        peers[index].phase = phase
        peers[index].message = message
        peers[index].photoProgress = nil
        if displayedDelivery?.batch == batchID, phase != .finished {
            displayedDelivery = nil
            notice = message
        }
    }

    private func updateOutgoingCounts(_ update: BackupProgress, peerID: UUID, on connection: LANSession, batchID: UUID) {
        let index: Int
        if let active = activeDelivery(peerID, on: connection, batchID: batchID) {
            index = active
        } else {
            // The disconnect monitor can reach the workbench before the sender drains its verified replies.
            guard connections[peerID] == nil,
                  let failed = peers.firstIndex(where: { $0.id == peerID && $0.phase == .failed && !$0.isConnected }),
                  peers[failed].lastDeliveryID == batchID,
                  let previous = peers[failed].progress, update.total == previous.total,
                  update.completed >= previous.completed else { return }
            index = failed
        }
        peers[index].progress = update.displaySnapshot
    }

    private func updateOutgoingPhoto(_ update: PhotoTransferProgress?, peerID: UUID, on connection: LANSession, batchID: UUID) {
        guard let index = activeDelivery(peerID, on: connection, batchID: batchID) else { return }
        peers[index].photoProgress = update
    }

    func cancelPairing() {
        resetPairing(keepOpen: false)
    }

    private func resetPairing(keepOpen: Bool) {
        let previousHost = host
        let previousSession = session
        let previousPeerID = pendingPeerID
        operation = UUID()
        task?.cancel()
        task = nil
        monitor?.cancel()
        monitor = nil
        releaseNearby?()
        releaseNearby = nil
        host = nil
        session = nil
        pendingPeerID = nil
        pairingChannel = nil
        ticket = nil
        webFingerprint = nil
        isBusy = false
        publishesNearby = false
        isHostingInvitation = false
        if !keepOpen {
            isPairingAdditionalDevice = false
            reconnectingPeerID = nil
        }
        let receivingLibrary = clearIncoming(from: previousPeerID)
        batchReceiver?.library = nil
        batchReceiver = nil
        resetJoinForm()
        Task {
            await previousHost?.cancel()
            await previousSession?.disconnect()
            if let receivingLibrary, library === receivingLibrary {
                refreshAfterReceiving()
            }
        }
    }

    private func clearIncoming(from peerID: UUID?) -> BackupLibraryAccess? {
        guard let peerID else { return nil }
        let receivingLibrary = activeReceipts.remove(peerID) == nil ? nil : library
        receiptPhotos[peerID] = nil
        if let pending = incomingDecision, pending.peerID == peerID { resolveIncoming(false, matching: pending.id) }
        return receivingLibrary
    }

    private func connectionEnded(_ connection: LANSession, reviewExpired: Bool) {
        if session === connection {
            cancelPairing()
            notice = "连接已结束。可以重新配对后重试。"
        } else if let peerID = peerID(for: connection) {
            disconnectPeer(peerID, reviewExpired: reviewExpired)
        }
    }

    func disconnectPeer(_ id: UUID, reviewExpired: Bool = false) {
        guard let peer = connections.removeValue(forKey: id),
              let index = peers.firstIndex(where: { $0.id == id }) else { return }
        let receivingLibrary = clearIncoming(from: id)
        peer.monitor?.cancel()
        peer.releaseNearby?()
        peer.receiver.library = nil
        peers[index].isConnected = false
        peers[index].declinedIncoming = false
        peers[index].photoProgress = nil
        let message = reviewExpired
            ? "未在规定时间内确认接收，连接已结束。请重新配对。"
            : "连接已结束。可以重新配对后重试。"
        switch peers[index].phase {
        case .queued, .awaitingAcceptance, .sending:
            peers[index].phase = .failed
            peers[index].message = message
        default:
            peers[index].message = message
        }
        if reviewExpired { expiredReviewPeerID = id }
        if !isReady || reviewExpired { notice = message }
        // The provider may still be waiting on an original after the wire closes.
        if let active = activeDeliveries.removeValue(forKey: id) {
            active.task.cancel()
            Task { await active.delivery.shared.withdraw(id) }
        }
        queuedDeliveries.removeAll { $0.peerID == id }
        launchDeliveries()
        Task {
            await peer.session.disconnect()
            if let receivingLibrary, library === receivingLibrary {
                refreshAfterReceiving()
            }
        }
    }

    func disconnect() {
        sendReview = nil
        cancelPairing()
        for id in Array(connections.keys) { disconnectPeer(id) }
    }

    #if os(macOS)
    func closeWindow() {
        disconnect()
        configurationEpoch = UUID()
        libraryRequest = nil
        changingProfiles.removeAll()
        profileFeedback.removeAll()
        draftBaselines.removeAll()
        currentBookmark = nil
        relayKeyUnavailable = false
        settingsDraft = PairingChannelForm()
        savedParameters = PairingChannelForm()
        selectedChannel = .localNetwork
        replaceLibrary(with: nil)
    }
    #endif

    private func replaceLibrary(with opened: BackupLibraryAccess?) {
        inventoryTask?.cancel()
        inventoryTask = nil
        library = opened
        records = []
        libraryReadError = nil
        loadedRevision = nil
        requestedRevision = nil
        startInventoryRefresh()
    }

    func refresh(force: Bool = true) async {
        await startInventoryRefresh(force: force)?.value
    }

    private func refreshAfterReceiving() {
        guard let repository = library?.repository else { return }
        startInventoryRefresh()
        // Each window checks its own revision. This one may already have refreshed during the batch.
        NotificationCenter.default.post(name: Self.libraryDidChange, object: repository.root)
    }

    @discardableResult
    private func startInventoryRefresh(force: Bool = false) -> Task<Void, Never>? {
        guard let library else { return nil }
        let revision = library.repository.inventoryRevision
        if let inventoryTask, requestedRevision == revision { return inventoryTask }
        if !force, loadedRevision == revision { return nil }
        inventoryTask?.cancel()
        requestedRevision = revision
        let initial = loadedRevision == nil
        let scan = Task { [weak self] in
            do {
                let inventory: BackupInventory
                if force || initial {
                    inventory = try await library.repository.list()
                } else {
                    inventory = try await library.repository.list(reusing: revision)
                }
                guard !Task.isCancelled, let self, self.library === library else { return }
                records = inventory.records
                loadedRevision = revision
                libraryReadError = inventory.unreadableCount > 0
                    ? "已显示 \(records.count) 张，另有 \(inventory.unreadableCount) 张照片无法读取。请检查存储位置后重试。" : nil
            } catch {
                guard !Task.isCancelled, let self, self.library === library else { return }
                libraryReadError = (error as? BackupError)?.errorDescription ?? "无法读取备份库。请检查存储位置和访问权限。"
            }
            self?.inventoryTask = nil
        }
        inventoryTask = scan
        return scan
    }
}

// SQLite and folder preparation can block. This actor serializes a window's I/O off the main actor.
private actor ConfigurationIO {
    func perform<Value: Sendable>(_ operation: @Sendable () throws -> Value) rethrows -> Value {
        try operation()
    }
}

// Bind the receiver to the authorized folder only after this batch is approved.
@MainActor
private final class BatchLibraryReceiver: BackupReceiver {
    var library: BackupLibraryAccess?

    func probe(_ photo: PhotoDescriptor) async throws -> PhotoPresence {
        guard let library else { throw BackupError.storage("请先选择保存位置。") }
        return try await library.probe(photo)
    }

    func commit(_ photo: PhotoDescriptor, body: any PhotoBody) async throws -> PhotoCommit {
        guard let library else { throw BackupError.storage("请先选择保存位置。") }
        return try await library.commit(photo, body: body)
    }
}

// The session may still be finishing a write after its window closes.
// Keep the folder's security scope alive for every outstanding repository operation.
private final class BackupLibraryAccess: BackupReceiver {
    let repository: FileBackupRepository
    private let scopedBase: URL?

    init(base: URL) throws {
        let accessed = base.startAccessingSecurityScopedResource()
        do {
            repository = try FileBackupRepository(root: base.appendingPathComponent("Memolight", isDirectory: true))
        } catch {
            if accessed { base.stopAccessingSecurityScopedResource() }
            throw error
        }
        scopedBase = accessed ? base : nil
    }

    deinit { scopedBase?.stopAccessingSecurityScopedResource() }

    func probe(_ photo: PhotoDescriptor) async throws -> PhotoPresence {
        try await repository.probe(photo)
    }

    func commit(_ photo: PhotoDescriptor, body: any PhotoBody) async throws -> PhotoCommit {
        try await repository.commit(photo, body: body)
    }
}
