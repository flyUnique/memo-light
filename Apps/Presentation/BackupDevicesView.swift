import BackupLAN
import SwiftUI

struct BackupDevicesView: View {
    let model: BackupModel
    let showsPairing: Bool
    let openLibrary: () -> Void
    @State private var managedRequestID: UUID?
    @FocusState private var recoveryFocus: UUID?
    @AccessibilityFocusState private var recoveryAccessibilityFocus: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    heading
                    Spacer(minLength: 0)
                    addDevice
                }
                VStack(alignment: .leading, spacing: 8) {
                    heading
                    addDevice
                }
            }
            if model.canModifyPeers && !model.canAddDevice {
                Text("已达到连接上限。断开一台设备后可继续添加。")
                    .font(.callout)
                    .foregroundStyle(BackupPalette.muted)
            }
            ForEach(model.peers, id: \.id) { peer in
                Divider()
                row(for: peer).id(peer.id)
            }
        }
        .backupPanel()
    }

    private var heading: some View {
        BackupStageTitle(model.isReady ? "已配对设备" : "已断开连接", icon: "link")
    }

    @ViewBuilder private var addDevice: some View {
        if !showsPairing {
            Button(action: model.beginAddingDevice) {
                Label(model.isReady ? "添加设备" : "连接其他设备", systemImage: "plus")
            }
            .buttonStyle(.bordered)
            .disabled(!model.canAddDevice)
        }
    }

    private func row(for peer: BackupModel.Peer) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    deviceSummary(for: peer).fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 0)
                    HStack(spacing: 8) { connectionActions(for: peer) }.fixedSize()
                }
                .frame(maxWidth: 740, alignment: .leading)
                VStack(alignment: .leading, spacing: 8) {
                    deviceSummary(for: peer)
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) { connectionActions(for: peer) }
                            .fixedSize(horizontal: true, vertical: false)
                        VStack(alignment: .leading, spacing: 8) { connectionActions(for: peer) }
                    }
                }
            }
            if model.isAwaitingReview(from: peer.id) {
                if let requestID = model.pendingRequestID, managedRequestID == requestID {
                    Text("若只想拒绝本批，请查看接收请求。断开后需重新配对。")
                        .font(.callout).foregroundStyle(BackupPalette.muted)
                    disconnectButton("取消等待并断开", peer: peer, requestID: requestID)
                }
            } else if peer.isConnected && (isTransferring(peer) || isWaiting(peer)) {
                Text(peer.isWeb ? "断开后仍可在当前网页下载照片。继续传输需重新配对。" : "断开后已保存的照片会保留，继续时需重新配对。")
                    .font(.callout).foregroundStyle(BackupPalette.muted)
            }
            if let message = peer.message {
                Text(message).font(.callout).foregroundStyle(BackupPalette.muted)
            }
            if model.singleRecipientProgressID != peer.id || !peer.isConnected, let progress = peer.progress {
                if peer.phase == .sending {
                    CurrentPhotoProgress(progress: peer.photoProgress, receiving: false,
                                         batchHasPendingPhotos: progress.pending > 0, web: peer.lastDeliveryWasWeb)
                    BackupProgressBar(completed: progress.total - progress.pending, total: progress.total)
                }
                if peer.phase == .finished || peer.phase == .failed || peer.phase == .declined,
                   let previous = peer.lastSelection {
                    SelectionPreview(selection: previous, failedIndices: progress.failedIndices, previous: true)
                        .id(previous.id)
                }
                if !peer.lastDeliveryWasWeb || peer.phase != .declined {
                    BackupCounters(stored: progress.stored, skipped: progress.skipped,
                                   pending: progress.pending, failed: progress.failed, web: peer.lastDeliveryWasWeb,
                                   running: peer.phase == .sending)
                }
                ForEach(progress.failureMessages.sorted(), id: \.self) { message in
                    Label(message, systemImage: "exclamationmark.circle")
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if peer.isConnected, model.singleRecipientProgressID != peer.id, let previous = peer.lastSelection,
               canRetry(peer) || peer.phase == .finished {
                let retry = canRetry(peer)
                let title = retry ? "重试这一批" : "重发同一批"
                Button(title) { model.retryPeer(peer) }
                    .buttonStyle(.bordered)
                    .disabled(!model.canRetryPeer(peer.id) || (!retry && !peer.isSelected))
                    .accessibilityLabel("\(title) · \(peer.label) · \(previous.items.count) 张")
                if !retry && !peer.isSelected {
                    Text("请先勾选 \(peer.name)，再重发同一批。").font(.callout)
                }
            }
            if peer.declinedIncoming {
                Text("本批已拒绝 · 连接保留").font(.subheadline.weight(.semibold))
            }
            if let receipt = model.incomingResult(for: peer.id) {
                let running = model.isReceiving(from: peer.id)
                if !running || model.shownIncomingPeerID != peer.id {
                    receivingResult(receipt, peer: peer, running: running)
                }
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func receivingResult(_ receipt: LANBatchUpdate, peer: BackupModel.Peer, running: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            let outcome = BatchOutcome.title(total: receipt.total, skipped: receipt.skipped, failed: receipt.failed,
                                             pending: receipt.pending, acknowledged: receipt.isFinished)
            let title = running ? "正在接收照片" : "上次接收 · \(outcome)"
            Text(title).font(.subheadline.weight(.semibold))
            if running {
                CurrentPhotoProgress(progress: model.incomingPhoto(for: peer.id), receiving: true,
                                     batchHasPendingPhotos: receipt.pending > 0)
                BackupProgressBar(completed: receipt.completed, total: receipt.total)
            }
            BackupCounters(stored: receipt.stored, skipped: receipt.skipped,
                           pending: receipt.pending, failed: receipt.failed)
            ForEach(receipt.failureMessages.sorted(), id: \.self) { message in
                Label(message, systemImage: "exclamationmark.circle").font(.callout)
            }
            if !running && receipt.stored + receipt.skipped > 0 {
                Text("照片保存在光影拾记备份库。").font(.callout).foregroundStyle(BackupPalette.muted)
                Button("打开备份库", action: openLibrary).buttonStyle(.bordered)
            }
        }
    }

    private func deviceSummary(for peer: BackupModel.Peer) -> some View {
        let isChecked = peer.isConnected && peer.isSelected
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                model.setPeerSelected(peer.id, selected: !peer.isSelected)
            } label: {
                Label {
                    Text(peer.label).font(.subheadline.weight(.semibold))
                } icon: {
                    Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                        .foregroundStyle(BackupPalette.accent)
                }
                .frame(minHeight: rowControlHeight, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!peer.isConnected || !model.canChooseTargets)
            .accessibilityLabel(peer.label)
            .accessibilityHint("选择此设备接收照片")
            .accessibilityAddTraits(isChecked ? .isSelected : [])

            Text(status(for: peer))
                .font(.callout)
                .foregroundStyle(peer.phase == .failed || peer.phase == .declined ? BackupPalette.warning : BackupPalette.muted)
        }
    }

    private var rowControlHeight: CGFloat {
        #if os(iOS)
        44
        #else
        26
        #endif
    }

    @ViewBuilder private func connectionActions(for peer: BackupModel.Peer) -> some View {
        if model.isAwaitingReview(from: peer.id), let requestID = model.pendingRequestID {
            let label = managedRequestID == requestID ? "收起操作" : "管理连接"
            Button(label) {
                guard model.pendingRequestID == requestID else { return }
                managedRequestID = managedRequestID == requestID ? nil : requestID
            }
            .buttonStyle(.bordered)
            .accessibilityLabel("\(label) · \(peer.label)")
        } else if peer.isConnected {
            let label = isWaiting(peer) ? "取消等待并断开" : (isTransferring(peer) ? "中止并断开" : "断开连接")
            disconnectButton(label, peer: peer)
        } else {
            Group {
                if !model.isReady && model.peers.count == 1 {
                    Button("重新配对") { model.reconnectPeer(peer.id) }.backupPrimaryAction()
                } else {
                    Button("重新配对") { model.reconnectPeer(peer.id) }.buttonStyle(.bordered)
                }
            }
            .disabled(!model.canAddDevice)
            .focused($recoveryFocus, equals: peer.id)
            .accessibilityFocused($recoveryAccessibilityFocus, equals: peer.id)
            .accessibilityLabel("重新配对 \(peer.label)")
            Button("移除设备") { model.removePeer(peer.id) }
                .buttonStyle(.bordered)
                .disabled(!model.canModifyPeers)
                .accessibilityLabel("移除 \(peer.name)")
        }
    }

    private func canRetry(_ peer: BackupModel.Peer) -> Bool {
        peer.phase == .failed || peer.phase == .declined || (peer.progress?.failed ?? 0) > 0
    }

    private func isTransferring(_ peer: BackupModel.Peer) -> Bool {
        peer.phase == .sending || model.isReceiving(from: peer.id)
    }

    private func disconnectButton(_ label: String, peer: BackupModel.Peer, requestID: UUID? = nil) -> some View {
        Button(label) {
            if let requestID, requestID != model.pendingRequestID { return }
            model.disconnectPeer(peer.id)
            recoveryFocus = peer.id
            recoveryAccessibilityFocus = peer.id
        }
        .buttonStyle(.bordered)
        .accessibilityLabel("\(label) · \(peer.label)")
    }

    private func isWaiting(_ peer: BackupModel.Peer) -> Bool {
        peer.phase == .queued || peer.phase == .awaitingAcceptance
    }

    private func status(for peer: BackupModel.Peer) -> String {
        if model.isAwaitingReview(from: peer.id) { return "待确认接收" }
        if model.isReceiving(from: peer.id) { return "正在接收照片" }
        let finished = peer.outgoingOutcome.map { "上次发送 · " + $0 } ?? "本批未完成"
        if !peer.isConnected {
            switch peer.phase {
            case .finished, .failed: return "\(finished) · 已断开连接"
            default: return "已断开连接"
            }
        }
        return switch peer.phase {
        case .idle: "已连接"
        case .queued: "等待发送"
        case .awaitingAcceptance: "等待接收端确认"
        case .sending: "正在发送照片"
        case .finished: finished
        case .declined: "对方已拒绝本批"
        case .failed: "本批未完成"
        }
    }
}
