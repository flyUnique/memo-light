import BackupCore
import BackupLAN
import BackupStorage
import Foundation
import Observation

@MainActor
@Observable
final class BackupModel {
    enum SendPhase { case selecting, awaitingAcceptance, sending, finished, interrupted }

    private(set) var progress: BackupProgress?
    private(set) var incomingProgress: LANBatchUpdate?
    private(set) var outgoingPhotoProgress: PhotoTransferProgress?
    private(set) var incomingPhotoProgress: PhotoTransferProgress?
    private(set) var incomingCount: Int?
    private(set) var sendPhase = SendPhase.selecting
    var isAwaitingAcceptance: Bool { sendPhase == .awaitingAcceptance }
    var isRunning: Bool { isAwaitingAcceptance || sendPhase == .sending }
    private(set) var records: [BackupRecord] = []
    private(set) var libraryReadError: String?
    private var inventoryTask: Task<Void, Never>?
    var isLoadingLibrary: Bool { inventoryTask != nil }
    private(set) var notice: String?
    var pairingCode = ""
    private(set) var invitation: LANInvitation?
    private(set) var activeChannel: PairingChannel?
    private(set) var isReceivingBatch = false
    var canSend: Bool { isReady && !isRunning && incomingCount == nil && !isReceivingBatch }
    private(set) var isReady = false
    private(set) var isBusy = false
    var folder: URL? { library?.repository.root }
    private var itemIDs: [SourceItemID] = []
    var selectionCount: Int { itemIDs.count }
    private var source: (any PhotoSource)?
    #if os(macOS)
    private var connectionInProgress: Bool { isBusy || hasSession || invitation != nil }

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
    private(set) var folderSettingsError: String?
    private(set) var relayKeyUnavailable = false
    private var draftBaselines: [SavedConnectionSettings.Profile: LocalConfiguration] = [:]
    private var currentBookmark: Data?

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

    func settingsValidationMessage(for channel: PairingChannel) -> String? {
        guard let profile = channel.storedProfile, hasDraftChanges(for: profile), let baseline = draftBaselines[profile] else { return nil }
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
        case .localNetwork: return nil
        case .tailscale: return "尚未配置 Tailscale 地址。"
        case .relay: return relayKeyUnavailable ? "无法读取已保存的中继访问密钥。" : "尚未配置公网中继参数。"
        }
    }

    private var host: LANHost?
    private let legacyPreferences: UserDefaults
    private let storeOverride: LocalConfigurationStore?
    private let startHost: @Sendable (BackupAccessRoute, String) async throws -> LANHost
    private var configurationStore: LocalConfigurationStore {
        get throws { try storeOverride ?? .applicationStore() }
    }

    init(configurationStore: LocalConfigurationStore? = nil, legacyPreferences: UserDefaults = .standard,
         startHost: @escaping @Sendable (BackupAccessRoute, String) async throws -> LANHost = LANHost.start) {
        storeOverride = configurationStore
        self.legacyPreferences = legacyPreferences
        self.startHost = startHost
    }
    #endif
    private var session: LANSession?
    private var batchReceiver: BatchLibraryReceiver?
    private var library: BackupLibraryAccess?
    private var task: Task<Void, Never>?
    private var monitor: Task<Void, Never>?
    private var operation = UUID()
    private var latestBatchID: UUID?
    private var incomingDecision: (id: UUID, continuation: CheckedContinuation<Bool, Never>)?

    var hasSession: Bool { session != nil }

    func showNotice(_ message: String) {
        notice = message
    }

    private func report(_ error: any Error, fallback: String) {
        if let failure = error as? LANError {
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
        #if os(macOS)
        do { try readPreferences() }
        catch { report(error, fallback: "无法读取本机设置，请重试。") }
        #else
        if library == nil {
            do { try openAppLibrary() }
            catch { report(error, fallback: "无法准备备份库。请检查设备存储空间后重试。") }
        }
        #endif
        await refresh()
    }

    #if os(macOS)
    private func restoreFolder(_ bookmark: Data) throws {
        var stale = false
        let url = try URL(
            resolvingBookmarkData: bookmark, options: .withSecurityScope,
            relativeTo: nil, bookmarkDataIsStale: &stale
        )
        try setFolder(url, saveBookmark: stale)
        if !stale { currentBookmark = bookmark }
    }

    private func readPreferences(discarding discardedProfile: SavedConnectionSettings.Profile? = nil) throws {
        let legacy = legacyPreferences.data(forKey: "backupFolder")
        let configuration = try configurationStore.configuration(importingLegacyBookmark: legacy)
        if legacy != nil { legacyPreferences.removeObject(forKey: "backupFolder") }
        savedParameters = PairingChannelForm(configuration)
        relayKeyUnavailable = configuration.relayKeyUnavailable
        for profile in SavedConnectionSettings.Profile.allCases {
            // A dirty draft keeps its original snapshot so a concurrent edit stays detectable.
            if profile == discardedProfile || draftBaselines[profile] == nil || !hasDraftChanges(for: profile) {
                draftBaselines[profile] = configuration
                settingsDraft.replace(profile, with: savedParameters)
            }
        }
        // Receive authorization stays with the current session until it ends.
        guard !connectionInProgress else { return }
        if let bookmark = configuration.folderBookmark, library == nil || currentBookmark != bookmark {
            do {
                try restoreFolder(bookmark)
                folderSettingsError = nil
            } catch {
                replaceLibrary(with: nil)
                currentBookmark = nil
                report(error, fallback: "无法打开已保存的接收位置，请重新选择文件夹。")
                folderSettingsError = notice
            }
        }
    }

    func refreshSavedParameters() {
        do {
            try readPreferences()
        } catch {
            let message = (error as? BackupError)?.errorDescription ?? "无法读取本机设置，请重试。"
            for profile in SavedConnectionSettings.Profile.allCases { profileFeedback[profile] = message }
        }
    }

    func discardSettings(for channel: PairingChannel) {
        guard let profile = channel.storedProfile else { return }
        do {
            try readPreferences(discarding: profile)
            profileFeedback[profile] = nil
        } catch {
            profileFeedback[profile] = (error as? LocalizedError)?.errorDescription ?? "无法读取本机设置，请重试。"
        }
    }

    func saveSettings(for channel: PairingChannel) {
        guard let profile = channel.storedProfile else { return }
        do {
            guard let baseline = draftBaselines[profile] else {
                throw BackupError.storage("无法读取本机配置，请重新打开设置。")
            }
            let settings = try settingsDraft.settings(for: profile, updating: baseline.connectionSettings)
            try configurationStore.setBackupPreferences(connectionSettings: settings, for: profile, replacing: baseline)
            try readPreferences(discarding: profile)
            profileFeedback[profile] = "已保存。"
        } catch {
            profileFeedback[profile] = (error as? LocalizedError)?.errorDescription ?? "无法保存本机设置，请重试。"
        }
    }

    var canChooseFolder: Bool { !connectionInProgress || (incomingCount != nil && library == nil) }

    func useBackupFolder(_ base: URL) {
        guard canChooseFolder else { return }
        do {
            try setFolder(base)
            folderSettingsError = nil
        } catch {
            report(error, fallback: "无法打开选定的备份位置。请检查目录权限和剩余空间。")
            folderSettingsError = notice
        }
    }
    #else
    private func openAppLibrary() throws {
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )
        try setFolder(base)
    }
    #endif

    private func setFolder(_ base: URL, saveBookmark: Bool = true) throws {
        let opened = try BackupLibraryAccess(base: base)
        #if os(macOS)
        if saveBookmark {
            let bookmark = try base.bookmarkData(options: .withSecurityScope)
            try configurationStore.setFolderBookmark(bookmark)
            currentBookmark = bookmark
        }
        #endif
        replaceLibrary(with: opened)
        notice = nil
    }

    func select(items: [SourceItemID], source: any PhotoSource) {
        guard canSend else { return }
        if incomingProgress?.isFinished == true { incomingProgress = nil }
        self.source = source
        itemIDs = items
        progress = nil
        sendPhase = .selecting
        notice = nil
    }

    #if os(macOS)
    func selectChannel(_ channel: PairingChannel) {
        guard channel != selectedChannel else { return }
        selectedChannel = channel
        // An accepted connection owns its transport. A pending invitation can be withdrawn immediately.
        if !hasSession {
            if connectionInProgress { disconnect() }
            notice = nil
        }
        do { try readPreferences() }
        catch { report(error, fallback: "无法读取本机设置，请重试。") }
    }

    func startPairing() {
        guard !connectionInProgress else { return }
        let channel = selectedChannel
        let route: BackupAccessRoute
        do {
            try readPreferences()
            if let pairingGuidance {
                notice = pairingGuidance
                return
            }
            route = try savedParameters.route(for: channel)
        } catch {
            report(error, fallback: "无法读取此渠道的接入参数。")
            return
        }
        let accessKey = channel == .relay ? savedParameters.relayAccessKey : ""
        activeChannel = channel
        isBusy = true
        notice = nil
        let current = UUID()
        operation = current
        task = Task {
            defer { if operation == current { isBusy = false } }
            guard operation == current, !Task.isCancelled else { return }
            do {
                let newHost = try await startHost(route, accessKey)
                guard operation == current, !Task.isCancelled else { await newHost.cancel(); return }
                host = newHost
                invitation = newHost.invitation
                let connected = try await newHost.accept()
                guard operation == current, !Task.isCancelled else { await connected.disconnect(); return }
                host = nil
                invitation = nil
                setSession(connected, channel: channel)
            } catch {
                guard operation == current, !Task.isCancelled else { return }
                report(error, fallback: channel.connectionHelp)
                activeChannel = nil
                host = nil
                invitation = nil
            }
        }
    }
    #endif

    func join(_ code: String) {
        guard !isBusy, !hasSession else { return }
        isBusy = true
        notice = nil
        let current = UUID()
        operation = current
        task = Task {
            defer { if operation == current { isBusy = false } }
            guard operation == current, !Task.isCancelled else { return }
            do {
                let invitation = try LANInvitation(qrPayload: code.trimmingCharacters(in: .whitespacesAndNewlines))
                let channel = PairingChannel(invitation.accessRoute)
                activeChannel = channel
                let connected = try await LANSession.connect(invitation: invitation)
                guard operation == current, !Task.isCancelled else { await connected.disconnect(); return }
                setSession(connected, channel: channel)
                pairingCode = ""
            } catch {
                guard operation == current, !Task.isCancelled else { return }
                report(error, fallback: activeChannel?.connectionHelp ?? "无法连接 Mac，请重新获取配对码。")
                activeChannel = nil
            }
        }
    }

    func setSession(_ connection: LANSession, channel: PairingChannel = .localNetwork) {
        session = connection
        activeChannel = channel
        isReady = false
        incomingProgress = nil
        incomingPhotoProgress = nil
        outgoingPhotoProgress = nil
        if sendPhase != .interrupted {
            progress = nil
            sendPhase = .selecting
        }
        monitor?.cancel()
        monitor = Task { [weak self] in
            await connection.waitForDisconnect()
            guard !Task.isCancelled, let self, self.session === connection else { return }
            self.disconnect()
        }
    }

    func approve() {
        guard let connection = session, !isBusy, !isReady else { return }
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
                    onBatchOffer: { [weak self, weak connection] count in
                        guard let connection else { return false }
                        return await self?.confirmIncoming(count, on: connection) ?? false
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
                isReady = true
            } catch {
                if !Task.isCancelled && session === connection {
                    report(error, fallback: "无法确认配对。请断开连接并重新配对。")
                }
            }
        }
    }

    private func confirmIncoming(_ count: Int, on connection: LANSession) async -> Bool {
        guard session === connection, incomingDecision == nil else { return false }
        let id = UUID()
        return await withTaskCancellationHandler {
            guard !Task.isCancelled else { return false }
            return await withCheckedContinuation { continuation in
                latestBatchID = id
                incomingDecision = (id, continuation)
                incomingCount = count
                incomingProgress = nil
                if sendPhase == .finished {
                    progress = nil
                    sendPhase = .selecting
                }
                notice = nil
            }
        } onCancel: {
            Task { @MainActor in self.decideIncoming(false, matching: id) }
        }
    }

    func decideIncoming(_ accepted: Bool, matching id: UUID? = nil) {
        guard let incomingDecision, id == nil || id == incomingDecision.id else { return }
        if accepted {
            guard let library, let batchReceiver else { return }
            batchReceiver.library = library
            isReceivingBatch = true
        }
        self.incomingDecision = nil
        incomingCount = nil
        incomingDecision.continuation.resume(returning: accepted)
    }

    private func updateIncoming(_ update: LANBatchUpdate, on connection: LANSession) {
        guard session === connection else { return }
        incomingProgress = update
        if update.isFinished {
            incomingPhotoProgress = nil
            isReceivingBatch = false
            batchReceiver?.library = nil
            if update.stored > 0 { startInventoryRefresh(afterWrite: true) }
        }
    }

    private func updateIncomingPhoto(_ update: PhotoTransferProgress?, on connection: LANSession) {
        guard session === connection, isReceivingBatch else { return }
        incomingPhotoProgress = update
    }

    func send() {
        guard canSend, let connection = session, let source, !itemIDs.isEmpty else { return }
        let items = itemIDs
        let id = UUID()
        latestBatchID = id
        incomingProgress = nil
        progress = BackupProgress(total: items.count)
        outgoingPhotoProgress = nil
        sendPhase = .awaitingAcceptance
        notice = nil
        task = Task { [self] in
            do {
                let accepted = try await connection.beginBatch(count: items.count)
                guard session === connection else { return }
                guard accepted else {
                    progress = nil
                    sendPhase = .selecting
                    if latestBatchID == id { notice = "接收端拒绝了本批照片。可以重新发送这一批。" }
                    return
                }
                sendPhase = .sending
                let result = await BackupRunner().run(
                    items: items, source: source, receiver: connection, onPhotoProgress: { [weak self] update in
                        await self?.updateOutgoingPhoto(update, on: connection, batchID: id)
                    }
                ) { [weak self] update in
                    await self?.setProgress(update, on: connection)
                }
                guard session === connection else { return }
                if result.interrupted {
                    disconnect()
                    return
                }
                try await connection.finishBatch(failed: result.failures.count)
                guard session === connection else { return }
                // The peer may have offered the next batch immediately after acknowledging this one.
                if latestBatchID == id {
                    sendPhase = .finished
                } else {
                    progress = nil
                    sendPhase = .selecting
                }
            } catch LANError.sessionBusy where isAwaitingAcceptance {
                guard session === connection else { return }
                progress = nil
                sendPhase = .selecting
                if latestBatchID == id { notice = "对方正在发起备份，请稍后重试这一批。" }
            } catch {
                guard session === connection else { return }
                disconnect()
                report(error, fallback: "无法完成这批备份。请检查连接后重试。")
            }
        }
    }

    private func setProgress(_ update: BackupProgress, on connection: LANSession) {
        if session === connection { progress = update }
    }

    private func updateOutgoingPhoto(_ update: PhotoTransferProgress?, on connection: LANSession, batchID: UUID) {
        guard session === connection, latestBatchID == batchID, sendPhase == .sending else { return }
        outgoingPhotoProgress = update
    }

    func disconnect() {
        let receivingLibrary = isReceivingBatch ? library : nil
        operation = UUID()
        task?.cancel()
        task = nil
        monitor?.cancel()
        monitor = nil
        decideIncoming(false)
        if isRunning { sendPhase = .interrupted }
        #if os(macOS)
        let previousHost = host
        host = nil
        #endif
        let previousSession = session
        session = nil
        invitation = nil
        isReady = false
        isBusy = false
        isReceivingBatch = false
        incomingPhotoProgress = nil
        outgoingPhotoProgress = nil
        latestBatchID = nil
        batchReceiver?.library = nil
        batchReceiver = nil
        activeChannel = nil
        pairingCode = ""
        notice = previousSession == nil ? nil : "连接已结束。可以重新配对后重试。"
        Task {
            #if os(macOS)
            await previousHost?.cancel()
            #endif
            if let previousSession {
                await previousSession.disconnect()
                if let receivingLibrary, library === receivingLibrary {
                    startInventoryRefresh(afterWrite: true)
                }
            }
        }
    }

    #if os(macOS)
    func closeWindow() {
        disconnect()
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
        startInventoryRefresh()
    }

    func refresh() async {
        await startInventoryRefresh()?.value
    }

    @discardableResult
    private func startInventoryRefresh(afterWrite: Bool = false) -> Task<Void, Never>? {
        guard let library else { return nil }
        if let inventoryTask {
            if !afterWrite { return inventoryTask }
            // The running scan may already have passed the newly committed files.
            inventoryTask.cancel()
        }
        let scan = Task { [weak self] in
            do {
                let inventory = try await library.repository.list()
                guard !Task.isCancelled, let self, self.library === library else { return }
                records = inventory.records
                libraryReadError = inventory.unreadableCount > 0
                    ? "备份库中有 \(inventory.unreadableCount) 张照片无法读取。请检查存储位置后重试。" : nil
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
