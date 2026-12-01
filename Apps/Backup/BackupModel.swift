import BackupCore
import BackupLAN
import BackupStorage
import Foundation
import Observation

@MainActor
@Observable
final class BackupModel {
    private(set) var progress: BackupProgress?
    private(set) var incomingProgress: LANBatchUpdate?
    private(set) var incomingCount: Int?
    private(set) var isAwaitingAcceptance = false
    private(set) var records: [BackupRecord] = []
    private(set) var notice: String?
    var pairingCode = ""
    private(set) var invitation: LANInvitation?
    private(set) var direction: BackupDirection?
    private(set) var isSender = false
    private(set) var isReady = false
    private(set) var isBusy = false
    private(set) var isRunning = false
    private(set) var folder: URL?
    private var itemIDs: [SourceItemID] = []
    var selectionCount: Int { itemIDs.count }
    private var source: (any PhotoSource)?
    #if os(macOS)
    private var host: LANHost?
    #endif
    private var session: LANSession?
    private var repository: FileBackupRepository?
    private var task: Task<Void, Never>?
    private var monitor: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var scopedFolder: URL?
    private var operation = UUID()
    private var incomingDecision: (id: UUID, continuation: CheckedContinuation<Bool, Never>)?

    var hasSession: Bool { session != nil }

    func showNotice(_ message: String) {
        notice = message
    }

    private func report(_ error: any Error, fallback: String) {
        if let failure = error as? LANError {
            notice = failure.errorDescription ?? fallback
        } else if let failure = error as? BackupError {
            notice = failure.errorDescription ?? fallback
        } else {
            notice = fallback
        }
    }

    func load() async {
        #if os(macOS)
        guard let bookmark = UserDefaults.standard.data(forKey: "backupFolder") else { return }
        do {
            var stale = false
            let url = try URL(
                resolvingBookmarkData: bookmark, options: .withSecurityScope,
                relativeTo: nil, bookmarkDataIsStale: &stale
            )
            try setFolder(url, saveBookmark: stale)
        } catch {
            notice = "无法打开上次的备份位置，请重新选择文件夹。"
        }
        #else
        do {
            let base = try FileManager.default.url(
                for: .applicationSupportDirectory, in: .userDomainMask,
                appropriateFor: nil, create: true
            )
            try setFolder(base)
        } catch {
            report(error, fallback: "无法准备备份库。请检查设备存储空间后重试。")
        }
        #endif
        await refresh()
    }

    #if os(macOS)
    func useBackupFolder(_ base: URL) {
        do {
            try setFolder(base)
            Task { await refresh() }
        } catch {
            report(error, fallback: "无法打开选定的备份位置。请检查目录权限和剩余空间。")
        }
    }
    #endif

    private func setFolder(_ base: URL, saveBookmark: Bool = true) throws {
        let accessed = base.startAccessingSecurityScopedResource()
        let location = base.appendingPathComponent("Memolight", isDirectory: true)
        do {
            let newRepository = try FileBackupRepository(root: location)
            #if os(macOS)
            if saveBookmark {
                let bookmark = try base.bookmarkData(options: .withSecurityScope)
                UserDefaults.standard.set(bookmark, forKey: "backupFolder")
            }
            #endif
            scopedFolder?.stopAccessingSecurityScopedResource()
            scopedFolder = accessed ? base : nil
            folder = location
            repository = newRepository
            records = []
        } catch {
            if accessed { base.stopAccessingSecurityScopedResource() }
            throw error
        }
    }

    func select(items: [SourceItemID], source: any PhotoSource) {
        self.source = source
        itemIDs = items
        progress = nil
    }

    #if os(macOS)
    func startPairing(_ direction: BackupDirection) {
        guard !isBusy, !hasSession else { return }
        isBusy = true
        notice = nil
        let current = UUID()
        operation = current
        task = Task {
            defer { if operation == current { isBusy = false } }
            do {
                let newHost = try await LANHost.start(direction: direction)
                guard !Task.isCancelled else { await newHost.cancel(); return }
                host = newHost
                invitation = newHost.invitation
                self.direction = direction
                let connected = try await newHost.accept()
                guard !Task.isCancelled else { await connected.disconnect(); return }
                host = nil
                invitation = nil
                setSession(connected)
            } catch {
                guard operation == current, !Task.isCancelled else { return }
                report(error, fallback: "无法生成配对码。请检查局域网和本地网络权限后重试。")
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
            do {
                let invitation = try LANInvitation(qrPayload: code.trimmingCharacters(in: .whitespacesAndNewlines))
                let connected = try await LANSession.connect(invitation: invitation)
                guard !Task.isCancelled else { await connected.disconnect(); return }
                setSession(connected)
                pairingCode = ""
            } catch {
                if !Task.isCancelled {
                    report(error, fallback: "无法连接 Mac。请检查局域网和本地网络权限后重试。")
                }
            }
        }
    }

    private func setSession(_ connection: LANSession) {
        session = connection
        direction = connection.direction
        isSender = connection.isSender
        isReady = false
        incomingProgress = nil
        monitor?.cancel()
        monitor = Task {
            await connection.waitForDisconnect()
            guard !Task.isCancelled, session === connection else { return }
            session = nil
            isReady = false
            decideIncoming(false)
            notice = "连接已结束。可以重新配对后重试。"
        }
    }

    func approve() {
        guard let connection = session, !isBusy else { return }
        if !isSender && repository == nil {
            notice = "请先选择一个本地备份文件夹。"
            return
        }
        let local: (any BackupReceiver)? = isSender ? nil : repository.map { library in
            ObservedReceiver(library: library) { [weak self] in await self?.scheduleRefresh() }
        }
        notice = nil
        isBusy = true
        let current = UUID()
        operation = current
        task = Task {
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
        if update.isFinished { scheduleRefresh() }
    }

    func send() {
        guard !isRunning, isReady, isSender, let connection = session, let source, !itemIDs.isEmpty else { return }
        isRunning = true
        isAwaitingAcceptance = true
        notice = nil
        let items = itemIDs
        task = Task {
            defer {
                isAwaitingAcceptance = false
                isRunning = false
            }
            do {
                let accepted = try await connection.beginBatch(count: items.count)
                isAwaitingAcceptance = false
                guard accepted else {
                    notice = "接收端取消了本次备份。可以重新发送这一批。"
                    return
                }
                progress = nil
                let result = await BackupRunner().run(items: items, source: source, receiver: connection) { [weak self] update in
                    await self?.setProgress(update)
                }
                progress = result
                if !result.interrupted { try await connection.finishBatch(failed: result.failures.count) }
            } catch {
                if !Task.isCancelled {
                    report(error, fallback: "无法完成这批备份。请检查连接后重试。")
                }
            }
        }
    }

    private func setProgress(_ update: BackupProgress) { progress = update }

    func disconnect() {
        operation = UUID()
        task?.cancel()
        monitor?.cancel()
        decideIncoming(false)
        #if os(macOS)
        let previousHost = host
        host = nil
        #endif
        let previousSession = session
        session = nil
        invitation = nil
        isReady = false
        isBusy = false
        if !isRunning { direction = nil }
        Task {
            #if os(macOS)
            await previousHost?.cancel()
            #endif
            await previousSession?.disconnect()
            await refresh()
        }
    }

    private func scheduleRefresh() {
        refreshTask?.cancel()
        refreshTask = Task {
            do { try await Task.sleep(for: .milliseconds(180)) }
            catch { return }
            await refresh()
        }
    }

    func refresh() async {
        guard let repository else { return }
        do {
            let inventory = try await repository.list()
            guard self.repository === repository else { return }
            records = inventory.records
            if inventory.unreadableCount > 0 {
                notice = "备份库中有 \(inventory.unreadableCount) 张照片无法读取。其他照片仍可查看。"
            }
        } catch {
            report(error, fallback: "无法读取备份库。请检查存储位置和访问权限。")
        }
    }
}

private struct ObservedReceiver: BackupReceiver {
    let library: FileBackupRepository
    let onStored: @Sendable () async -> Void

    func probe(_ photo: PhotoDescriptor) async throws -> PhotoPresence {
        try await library.probe(photo)
    }

    func commit(_ photo: PhotoDescriptor, body: any PhotoBody) async throws -> PhotoCommit {
        let result = try await library.commit(photo, body: body)
        if result == .stored { await onStored() }
        return result
    }
}
