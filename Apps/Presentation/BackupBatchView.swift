import BackupCore
import SwiftUI

struct BackupBatchView: View {
    let model: BackupModel
    let choosePhotos: () -> Void
    let openLibrary: () -> Void
    #if os(macOS)
    let selectedFiles: [URL]
    let chooseFolder: () -> Void
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 19) {
            if model.incomingCount != nil || model.isReceivingBatch {
                receiving
            } else {
                if let result = model.incomingProgress {
                    if result.isFinished {
                        resultSummary(running: false, receiving: true, stored: result.stored, skipped: result.skipped,
                                      failed: result.failed, pending: result.pending, total: result.total)
                        Button(action: openLibrary) { Label("打开备份库", systemImage: "photo.stack") }
                            .buttonStyle(.bordered)
                    } else {
                        BackupStageTitle("接收已中断", icon: "exclamationmark.circle",
                                         detail: "已保存的照片可在备份库中查看。")
                        BackupCounters(stored: result.stored, skipped: result.skipped,
                                       pending: result.pending, failed: result.failed)
                    }
                    if model.isReady { Divider() }
                }
                if model.isReady { sending }
            }
        }
        .backupPanel()
    }

    #if os(macOS)
    private let peerName = "手机"
    private let sendTitle = "发送到手机"
    #else
    private let peerName = "对方设备"
    private let sendTitle = "发送照片"
    #endif

    private var sendsToMultipleDevices: Bool { model.peers.count > 1 }

    private var senderName: String {
        (sendsToMultipleDevices ? model.incomingPeerName : nil) ?? peerName
    }

    @ViewBuilder private var sending: some View {
        if sendsToMultipleDevices {
            selection
        } else if model.isAwaitingAcceptance {
            BackupStageTitle("等待接收端确认", icon: "tray.and.arrow.up",
                             detail: "已提交 \(model.selectionCount) 张照片，请在 \(peerName) 上确认接收。")
            ProgressView().controlSize(.small).accessibilityLabel("等待确认")
        } else if let result = model.progress, model.sendPhase == .sending || model.sendPhase == .finished {
            resultSummary(
                running: model.isRunning, receiving: false, stored: result.stored, skipped: result.skipped,
                failed: result.failures.count, pending: result.pending, total: result.total
            )
            ForEach(result.failureMessages.sorted(), id: \.self) { message in
                Label(message, systemImage: "exclamationmark.circle")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !model.isRunning {
                if result.failures.isEmpty {
                    BatchActions(primary: "继续选择照片", action: choosePhotos, secondary: "重发同一批",
                                 alternative: model.send, primaryEnabled: model.canSend, secondaryEnabled: model.canSendToSelection)
                } else {
                    BatchActions(primary: "重发同一批", action: model.send, secondary: "继续选择照片",
                                 alternative: choosePhotos, primaryEnabled: model.canSendToSelection, secondaryEnabled: model.canSend)
                }
            }
        } else {
            selection
        }
    }

    @ViewBuilder private var selection: some View {
        let count = model.selectionCount
        let selectedPeers = model.peers.filter { $0.isConnected && $0.isSelected }.count
        let detail = if selectedPeers == 0 {
            "请勾选接收设备。"
        } else if sendsToMultipleDevices {
            "已选 \(selectedPeers) 台接收设备。发送后请在每台设备上确认接收。"
        } else if count == 0 {
            "可以发送给 \(peerName)，也可以接收对方发送的照片。"
        } else {
            "发送后，请在 \(peerName) 确认接收。"
        }
        BackupStageTitle(
            count == 0 ? "选择要备份的照片" : "已选 \(count) 张照片",
            icon: "photo.on.rectangle.angled", detail: detail
        )
        #if os(macOS)
        if count > 0 { selectedFilePreview }
        #endif
        if count == 0 {
            Button(action: choosePhotos) { Label("选择照片", systemImage: "plus") }
                .backupPrimaryAction()
                .disabled(!model.canSend)
        } else {
            let actionTitle = sendsToMultipleDevices ? "发送照片" : (model.sendPhase == .interrupted ? "重试这一批" : sendTitle)
            BatchActions(primary: actionTitle, action: model.send, secondary: "重新选择", alternative: choosePhotos,
                         primaryEnabled: model.canSendToSelection, secondaryEnabled: model.canSend)
        }
    }

    #if os(macOS)
    private var selectedFilePreview: some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: 10) {
                ForEach(selectedFiles, id: \.self) { file in
                    VStack(alignment: .leading, spacing: 6) {
                        PhotoThumbnail(file: file).frame(width: 106, height: 74)
                        Text(verbatim: file.lastPathComponent)
                            .font(.caption)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(width: 106, alignment: .leading)
                    }
                    .accessibilityElement(children: .combine)
                    .help(file.lastPathComponent)
                }
            }
        }
    }
    #endif

    @ViewBuilder private var receiving: some View {
        if let count = model.incomingCount {
            BackupStageTitle("确认接收 \(count) 张照片", icon: "tray.and.arrow.down",
                             detail: model.folder == nil ? "先准备本机保存位置，再确认接收来自 \(senderName) 的照片。"
                                 : "这批照片来自 \(senderName)，接收后将保存到本机备份库。")
            if model.folder != nil {
                BatchActions(primary: "确认接收", action: { model.decideIncoming(true) },
                             secondary: "拒绝本批", alternative: decline)
            } else {
                #if os(macOS)
                BatchActions(primary: "选择保存位置", action: chooseFolder, secondary: "拒绝本批", alternative: decline)
                #else
                BatchActions(primary: "重试打开备份库", action: { Task { await model.load() } },
                             secondary: "拒绝本批", alternative: decline)
                #endif
            }
        } else if let result = model.incomingProgress {
            resultSummary(running: true, receiving: true, stored: result.stored, skipped: result.skipped,
                          failed: result.failed, pending: result.pending, total: result.total)
        } else {
            ProgressView("正在接收照片")
        }
    }

    private func decline() {
        model.decideIncoming(false)
        model.showNotice("已拒绝本批照片。设备仍已配对。")
    }

    @ViewBuilder private func resultSummary(
        running: Bool, receiving: Bool, stored: Int, skipped: Int, failed: Int, pending: Int, total: Int
    ) -> some View {
        let title = if running { receiving ? "正在接收照片" : "正在发送照片" }
                    else if failed == total && total > 0 { "本批照片备份失败" }
                    else if failed > 0 { "部分照片备份失败" }
                    else { "备份完成" }
        let icon = running ? "arrow.left.arrow.right" : (failed > 0 ? "exclamationmark.triangle" : "checkmark.circle")
        let detail = !running && total > 0 && skipped == total ? "接收端已有这批照片的完整副本。" : (receiving ? "来自 \(senderName)" : "发送给 \(peerName)")
        BackupStageTitle(title, icon: icon, detail: detail)
        if running {
            CurrentPhotoProgress(
                progress: receiving ? model.incomingPhotoProgress : model.outgoingPhotoProgress,
                receiving: receiving, batchHasPendingPhotos: pending > 0
            )
            BackupProgressBar(completed: total - pending, total: total)
        }
        BackupCounters(stored: stored, skipped: skipped, pending: pending, failed: failed)
    }
}

struct CurrentPhotoProgress: View {
    let progress: PhotoTransferProgress?
    let receiving: Bool
    let batchHasPendingPhotos: Bool

    private var stage: String {
        switch progress {
        case .preparing: "正在准备原件"
        case .hashing: "正在校验原件"
        case .checkingExisting: "正在检查已有备份"
        case .waitingForOriginal: "等待发送端传送原件"
        case .transferring: receiving ? "正在接收原件" : "正在发送原件"
        case .finalizing: receiving ? "正在校验并保存" : "等待接收端保存"
        case nil:
            if !batchHasPendingPhotos { "等待批次完成" }
            else { receiving ? "等待发送端传送原件" : "正在准备原件" }
        }
    }

    private var byteCounts: (transferred: Int64, total: Int64)? {
        switch progress {
        case let .transferring(bytes, total): (bytes, total)
        case let .finalizing(total): (total, total)
        default: nil
        }
    }

    var body: some View {
        let counts = byteCounts
        let bytes = counts.map {
            "\($0.transferred.formatted(.byteCount(style: .file))) / \($0.total.formatted(.byteCount(style: .file)))"
        }
        VStack(alignment: .leading, spacing: 6) {
            Text(stage).font(.subheadline.weight(.semibold))
            Text(bytes ?? " ")
                .font(.callout.monospacedDigit())
                .foregroundStyle(BackupPalette.muted)
            ProgressView(value: Double(counts?.transferred ?? 0), total: Double(counts?.total ?? 1))
                .tint(BackupPalette.accent)
                .opacity(bytes == nil ? 0 : 1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(BackupPalette.canvas, in: RoundedRectangle(cornerRadius: 11))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("当前照片：\(stage)")
        .accessibilityValue(bytes ?? "")
        .accessibilityIdentifier("currentPhotoProgress")
    }
}

private struct BatchActions: View {
    let primary: String
    let action: () -> Void
    let secondary: String
    let alternative: () -> Void
    var primaryEnabled = true
    var secondaryEnabled = true

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { buttons }
            VStack(alignment: .leading, spacing: 8) { buttons }
        }
    }

    @ViewBuilder private var buttons: some View {
        Button(primary, action: action).backupPrimaryAction().disabled(!primaryEnabled)
        Button(secondary, action: alternative).buttonStyle(.bordered).disabled(!secondaryEnabled)
    }
}
