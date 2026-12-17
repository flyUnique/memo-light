import BackupCore
import SwiftUI

struct BackupBatchView: View {
    let model: BackupModel
    let choosePhotos: () -> Void
    let incomingOnly: Bool
    #if os(macOS)
    let chooseFolder: () -> Void
    #else
    let photoAccessDenied: Bool
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 19) {
            if incomingOnly {
                receiving
            } else {
                sending
                #if os(iOS)
                if photoAccessDenied {
                    Text("没有照片访问权限。请在系统设置中允许光影拾记读取要发送的照片。")
                    PhotoAccessSettings()
                }
                #endif
            }
        }
        .backupPanel()
    }

    private var senderName: String { model.incomingPeerLabel ?? "对方设备" }

    @ViewBuilder private var sending: some View {
        if model.peers.count == 1, let peer = model.peers.first, let previous = peer.lastSelection,
           previous.id == model.selection?.id, peer.phase == .awaitingAcceptance {
            BackupStageTitle("等待接收端确认", icon: "tray.and.arrow.up",
                             detail: "已提交 \(previous.items.count) 张照片，请在 \(peer.label) 上确认接收。")
            ProgressView().controlSize(.small).accessibilityLabel("等待确认")
        } else if let id = model.singleRecipientProgressID, let peer = model.peers.first,
                  let previous = peer.lastSelection, let result = peer.progress {
            resultSummary(
                running: peer.phase == .sending, receiving: false, stored: result.stored, skipped: result.skipped,
                failed: result.failed, pending: result.pending, total: result.total, web: peer.lastDeliveryWasWeb
            )
            ForEach(result.failureMessages.sorted(), id: \.self) { message in
                Label(message, systemImage: "exclamationmark.circle")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if peer.phase == .finished {
                SelectionPreview(selection: previous, failedIndices: result.failedIndices, previous: true).id(previous.id)
                let repeatBatch = { model.retryPeer(peer) }
                if result.failed == 0 {
                    if !peer.isSelected {
                        Text("请勾选 \(peer.name)，再重发同一批。").font(.callout)
                    }
                    BatchActions(primary: "继续选择照片", action: choosePhotos, secondary: "重发同一批",
                                 alternative: repeatBatch, primaryEnabled: model.canSend,
                                 secondaryEnabled: peer.isSelected && model.canRetryPeer(id))
                } else {
                    BatchActions(primary: "重试这一批", action: repeatBatch, secondary: "继续选择照片",
                                 alternative: choosePhotos, primaryEnabled: model.canRetryPeer(id),
                                 secondaryEnabled: model.canSend)
                }
            }
        } else {
            selection
        }
    }

    @ViewBuilder private var selection: some View {
        let targets = model.selectedPeers
        let includesWeb = targets.contains(where: \.isWeb)
        let count = model.selectionCount
        BackupStageTitle(
            count == 0 ? (includesWeb ? "选择要发送的照片" : "选择要备份的照片")
                       : "已选 \(count) 张 · 发给 \(targets.count) 台设备",
            icon: "photo.on.rectangle.angled",
            detail: count == 0 ? "支持 JPEG、HEIC、PNG 静态原件。接收端将逐批确认。" : nil
        )
        if let selection = model.selection {
            SelectionPreview(selection: selection).id(selection.id)
        }
        if !targets.isEmpty {
            let names = targets.map { $0.shortLabel(in: model.peers) }.joined(separator: "、")
            Text(count == 0 ? "已选 \(targets.count) 台设备 · \(names)" : "发送给 \(names)")
                .font(.callout.monospacedDigit())
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel("发送给 " + targets.map(\.label).joined(separator: "、"))
        }
        if let blocker = model.sendingBlocker {
            Text(blocker).font(.callout).foregroundStyle(BackupPalette.warning)
        }
        if includesWeb {
            Text("网页最多暂存 500 张，共 128 MiB。请在刷新或关闭网页前下载保存。")
                .font(.callout).foregroundStyle(BackupPalette.muted)
            if count > 500 {
                Text("本批可能超出网页暂存上限。请分批发送，或取消勾选网页设备。")
                    .font(.callout).foregroundStyle(BackupPalette.warning)
            }
        }
        if let selection = model.selection {
            BatchActions(primary: "发送照片", action: {
                model.send(expectedConnections: targets.map(\.connectionID), selectionID: selection.id)
            }, secondary: "重新选择", alternative: choosePhotos,
                         primaryEnabled: model.canSendToSelection, secondaryEnabled: model.canSend)
        } else {
            Button(action: choosePhotos) { Label("选择照片", systemImage: "plus") }
                .backupPrimaryAction()
                .disabled(!model.canSend)
        }
    }

    @ViewBuilder private var receiving: some View {
        if let count = model.incomingCount, let deadline = model.incomingDeadline, let request = model.reviewedRequestID {
            let decline = { model.respond(to: request, accepted: false) }
            BackupStageTitle("确认接收 \(count) 张照片", icon: "tray.and.arrow.down",
                             detail: model.folder == nil ? "先准备本机保存位置，再确认接收来自 \(senderName) 的照片。"
                                 : "这批照片来自 \(senderName)，接收后将保存到本机备份库。")
            ReviewCountdown(deadline: deadline)
            Text("拒绝本批会保留连接。超时后需重新配对。").font(.callout)
            if model.folder != nil {
                BatchActions(primary: "确认接收", action: { model.respond(to: request, accepted: true) },
                             secondary: "拒绝本批", alternative: decline)
            } else {
                #if os(macOS)
                if let message = model.folderSettingsError {
                    Text(message).font(.callout).foregroundStyle(BackupPalette.warning)
                }
                BatchActions(primary: "选择保存位置", action: chooseFolder, secondary: "拒绝本批",
                             alternative: decline, primaryEnabled: model.canChooseFolder)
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

    @ViewBuilder private func resultSummary(
        running: Bool, receiving: Bool, stored: Int, skipped: Int, failed: Int, pending: Int, total: Int, web: Bool = false
    ) -> some View {
        let title = if running { receiving ? "正在接收照片" : "正在发送照片" }
                    else { BatchOutcome.title(total: total, skipped: skipped, failed: failed, pending: pending, web: web) }
        let icon = running ? "arrow.left.arrow.right" : (failed > 0 ? "exclamationmark.triangle" : "checkmark.circle")
        let detail = receiving ? "来自 \(senderName)" : "发送给 \(model.peers.first?.label ?? "对方设备")"
        BackupStageTitle(title, icon: icon, detail: detail)
        if running {
            CurrentPhotoProgress(
                progress: receiving ? model.incomingPhotoProgress : model.outgoingPhotoProgress,
                receiving: receiving, batchHasPendingPhotos: pending > 0, web: web
            )
            BackupProgressBar(completed: total - pending, total: total)
        }
        BackupCounters(stored: stored, skipped: skipped, pending: pending, failed: failed, web: web, running: running)
    }
}

struct CurrentPhotoProgress: View {
    let progress: PhotoTransferProgress?
    let receiving: Bool
    let batchHasPendingPhotos: Bool
    var web = false

    private var stage: String {
        switch progress {
        case .preparing: "正在准备原件"
        case .hashing: "正在校验原件"
        case .checkingExisting: web ? "正在检查网页已接收的照片" : "正在检查已有备份"
        case .waitingForOriginal: "等待发送端传送原件"
        case .transferring: receiving ? "正在接收原件" : "正在发送原件"
        case .finalizing: web ? "等待网页校验" : (receiving ? "正在校验并保存" : "等待接收端保存")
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
