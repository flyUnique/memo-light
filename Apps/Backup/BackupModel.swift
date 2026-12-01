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
    private(set) var incomingCount: Int?
    private(set) var sendPhase = SendPhase.selecting
    var isAwaitingAcceptance: Bool { sendPhase == .awaitingAcceptance }
    var isRunning: Bool { isAwaitingAcceptance || sendPhase == .sending }
    private(set) var records: [BackupRecord] = []
    private(set) var notice: String?
    var pairingCode = ""
    private(set) var invitation: LANInvitation?
    private(set) var activeChannel: PairingChannel?
    private(set) var direction: BackupDirection?
    private(set) var isSender = false
    private(set) var isReady = false
    private(set) var isBusy = false
    var folder: URL? { library?.repository.root }
    private var itemIDs: [SourceItemID] = []
    var selectionCount: Int { itemIDs.count }
    private var source: (any PhotoSource)?
    #if os(macOS)
    var preferredDirection: BackupDirection { channelForm.direction }
    var isDirectionLocked: Bool { isBusy || hasSession || invitation != nil }

    private(set) var channelForm = PairingChannelForm()
    var settingsDraft = PairingChannelForm() {
        didSet { if oldValue != settingsDraft { settingsFeedback = nil } }
    }
    private(set) var settingsFeedback: String?
    private(set) var folderSettingsError: String?
    private(set) var relayKeyUnavailable = false
    private var draftBaseline: LocalConfiguration?
    private var currentBookmark: Data?
    var hasSettingsChanges: Bool {
        settingsDraft != (draftBaseline.map(PairingChannelForm.init) ?? PairingChannelForm())
    }
    var inactiveProfileGuidance: String? {
        guard let baseline = draftBaseline, settingsDraft.guidance == nil else { return nil }
        do {
            _ = try settingsDraft.settings(updating: baseline.connectionSettings)
            return nil
        } catch {
            return (error as? LocalizedError)?.errorDescription
        }
    }

    private var host: LANHost?
    private let legacyPreferences: UserDefaults
    private let storeOverride: LocalConfigurationStore?
    private var configurationStore: LocalConfigurationStore {
        get throws { try storeOverride ?? .applicationStore() }
    }

    init(configurationStore: LocalConfigurationStore? = nil, legacyPreferences: UserDefaults = .standard) {
        storeOverride = configurationStore
        self.legacyPreferences = legacyPreferences
    }
    #endif
    private var session: LANSession?
    private var library: BackupLibraryAccess?
    private var task: Task<Void, Never>?
    private var monitor: Task<Void, Never>?
    private var operation = UUID()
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
        catch { report(error, fallback: "无法读取本机设置，请重新打开设置。") }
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

    // During an active session, its channel, direction and authorized library remain fixed.
    private func readPreferences(discardDraft: Bool = false) throws {
        let legacy = legacyPreferences.data(forKey: "backupFolder")
        let configuration = try configurationStore.configuration(importingLegacyBookmark: legacy)
        if legacy != nil { legacyPreferences.removeObject(forKey: "backupFolder") }
        guard !isDirectionLocked else { return }

        let keepDraft = hasSettingsChanges && !discardDraft
        channelForm = PairingChannelForm(configuration)
        relayKeyUnavailable = configuration.relayKeyUnavailable
        if !keepDraft {
            draftBaseline = configuration
            settingsDraft = channelForm
        }
        if let bookmark = configuration.folderBookmark, library == nil || currentBookmark != bookmark {
            do {
                try restoreFolder(bookmark)
                folderSettingsError = nil
            } catch {
                library = nil
                records = []
                currentBookmark = nil
                report(error, fallback: "无法打开已保存的接收位置，请重新选择文件夹。")
                folderSettingsError = notice
            }
        }
    }

    func openSettings(discardDraft: Bool = false) {
        guard !isDirectionLocked else { return }
        do {
            try readPreferences(discardDraft: discardDraft)
            settingsFeedback = nil
        } catch {
            settingsFeedback = (error as? BackupError)?.errorDescription ?? "无法读取本机设置，请重试。"
        }
    }

    func saveSettings() {
        guard !isDirectionLocked else { return }
        do {
            guard let baseline = draftBaseline else {
                throw BackupError.storage("无法读取本机配置，请重新打开设置。")
            }
            let settings = try settingsDraft.settings(updating: baseline.connectionSettings)
            try configurationStore.setBackupPreferences(connectionSettings: settings,
                                                        preferredDirection: settingsDraft.direction, replacing: baseline)
            try readPreferences(discardDraft: true)
            settingsFeedback = "设置已保存。"
            notice = nil
        } catch {
            settingsFeedback = (error as? LocalizedError)?.errorDescription ?? "无法保存本机设置，请重试。"
        }
    }

    func useBackupFolder(_ base: URL) {
        guard !isBusy, !isReady, !hasSession || !isSender else { return }
        do {
            try setFolder(base)
            folderSettingsError = nil
            Task { await refresh() }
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
        library = opened
        records = []
        notice = nil
    }

    func select(items: [SourceItemID], source: any PhotoSource) {
        guard isSender, isReady, !isRunning else { return }
        self.source = source
        itemIDs = items
        progress = nil
        sendPhase = .selecting
        notice = nil
    }

    #if os(macOS)
    func startPairing() {
        guard !isDirectionLocked else { return }
        let route: BackupAccessRoute
        let previous = channelForm
        let previousBookmark = currentBookmark
        do {
            try readPreferences()
            guard previous == channelForm, previousBookmark == currentBookmark else {
                notice = "设置已更新，请核对工作台后再生成配对码。"
                return
            }
            route = try channelForm.route()
        } catch {
            report(error, fallback: channelForm.guidance ?? "请在设置中检查接入渠道。")
            return
        }
        let direction = preferredDirection
        let accessKey = channelForm.relayAccessKey
        let channel = PairingChannel(route)
        activeChannel = channel
        isBusy = true
        notice = nil
        let current = UUID()
        operation = current
        task = Task {
            defer { if operation == current { isBusy = false } }
            guard operation == current, !Task.isCancelled else { return }
            do {
                let newHost = try await LANHost.start(direction: direction, route: route, relayAccessKey: accessKey)
                guard !Task.isCancelled else { await newHost.cancel(); return }
                host = newHost
                invitation = newHost.invitation
                self.direction = direction
                let connected = try await newHost.accept()
                guard !Task.isCancelled else { await connected.disconnect(); return }
                host = nil
                invitation = nil
                setSession(connected, channel: channel)
            } catch {
                guard operation == current, !Task.isCancelled else { return }
                report(error, fallback: channel.connectionHelp)
                self.direction = nil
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
                guard !Task.isCancelled else { await connected.disconnect(); return }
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
        direction = connection.direction
        isSender = connection.isSender
        isReady = false
        incomingProgress = nil
        if !connection.isSender || sendPhase != .interrupted {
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
        if !isSender && library == nil {
            #if os(macOS)
            notice = "请先选择一个本地备份文件夹。"
            return
            #else
            do { try openAppLibrary() }
            catch {
                report(error, fallback: "无法准备备份库。请检查设备存储空间后重试。")
                return
            }
            #endif
        }
        let local = isSender ? nil : library
        notice = nil
        isBusy = true
        let current = UUID()
        operation = current
        task = Task { [self, connection] in
            defer { if operation == current { isBusy = false } }
            do {
                if let local {
                    try await connection.approve(
                        receiver: local,
                        onBatchOffer: { [weak self, weak connection] count in
                            guard let connection else { return false }
                            return await self?.confirmIncoming(count, on: connection) ?? false
                        },
                        onBatchUpdate: { [weak self, weak connection] update in
                            guard let connection else { return }
                            await self?.updateIncoming(update, on: connection)
                        }
                    )
                } else {
                    try await connection.approve()
                }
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
                incomingDecision = (id, continuation)
                incomingCount = count
                incomingProgress = nil
                notice = nil
            }
        } onCancel: {
            Task { @MainActor in self.decideIncoming(false, matching: id) }
        }
    }

    func decideIncoming(_ accepted: Bool, matching id: UUID? = nil) {
        guard let incomingDecision, id == nil || id == incomingDecision.id else { return }
        self.incomingDecision = nil
        incomingCount = nil
        incomingDecision.continuation.resume(returning: accepted)
    }

    private func updateIncoming(_ update: LANBatchUpdate, on connection: LANSession) {
        guard session === connection else { return }
        incomingProgress = update
        if update.isFinished { Task { await refresh() } }
    }

    func send() {
        guard !isRunning, isReady, isSender, let connection = session, let source, !itemIDs.isEmpty else { return }
        let items = itemIDs
        progress = BackupProgress(total: items.count)
        sendPhase = .awaitingAcceptance
        notice = nil
        task = Task {
            do {
                let accepted = try await connection.beginBatch(count: items.count)
                guard session === connection else { return }
                guard accepted else {
                    progress = nil
                    sendPhase = .selecting
                    notice = "接收端拒绝了本批照片。可以重新发送这一批。"
                    return
                }
                sendPhase = .sending
                let result = await BackupRunner().run(items: items, source: source, receiver: connection) { [weak self] update in
                    await self?.setProgress(update, on: connection)
                }
                guard session === connection else { return }
                if result.interrupted {
                    disconnect()
                    return
                }
                try await connection.finishBatch(failed: result.failures.count)
                if session === connection { sendPhase = .finished }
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

    func disconnect() {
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
        direction = nil
        activeChannel = nil
        pairingCode = ""
        notice = previousSession == nil ? nil : "连接已结束。可以重新配对后重试。"
        Task {
            #if os(macOS)
            await previousHost?.cancel()
            #endif
            if let previousSession {
                await previousSession.disconnect()
                await refresh()
            }
        }
    }

    #if os(macOS)
    func closeWindow() {
        disconnect()
        draftBaseline = nil
        currentBookmark = nil
        relayKeyUnavailable = false
        settingsDraft = PairingChannelForm()
        channelForm = PairingChannelForm()
        library = nil
        records = []
    }
    #endif

    func refresh() async {
        guard let library else { return }
        do {
            let inventory = try await library.repository.list()
            guard self.library === library else { return }
            records = inventory.records
            if inventory.unreadableCount > 0 {
                notice = "备份库中有 \(inventory.unreadableCount) 张照片无法读取。其他照片仍可查看。"
            }
        } catch {
            guard self.library === library else { return }
            report(error, fallback: "无法读取备份库。请检查存储位置和访问权限。")
        }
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
