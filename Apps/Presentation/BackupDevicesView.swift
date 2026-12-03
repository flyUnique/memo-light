import SwiftUI

struct BackupDevicesView: View {
    let model: BackupModel
    let showsPairing: Bool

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
                row(for: peer)
            }
        }
        .backupPanel()
    }

    private var heading: some View {
        BackupStageTitle("已配对设备", icon: "link")
    }

    @ViewBuilder private var addDevice: some View {
        if !showsPairing {
            Button(action: model.beginAddingDevice) {
                Label("添加设备", systemImage: "plus")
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
                VStack(alignment: .leading, spacing: 8) {
                    deviceSummary(for: peer)
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) { connectionActions(for: peer) }
                        VStack(alignment: .leading, spacing: 8) { connectionActions(for: peer) }
                    }
                }
            }
            if let message = peer.message {
                Text(message).font(.callout).foregroundStyle(BackupPalette.muted)
            }
            if model.singleRecipientProgressID != peer.id || !peer.isConnected, let progress = peer.progress {
                if peer.phase == .sending {
                    CurrentPhotoProgress(progress: peer.photoProgress, receiving: false,
                                         batchHasPendingPhotos: progress.pending > 0)
                    BackupProgressBar(completed: progress.total - progress.pending, total: progress.total)
                }
                BackupCounters(stored: progress.stored, skipped: progress.skipped,
                               pending: progress.pending, failed: progress.failures.count)
                ForEach(progress.failureMessages.sorted(), id: \.self) { message in
                    Label(message, systemImage: "exclamationmark.circle")
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if peer.isConnected && model.singleRecipientProgressID != peer.id && canRetry(peer) {
                Button("重试这一批") { model.retryPeer(peer.id) }
                    .buttonStyle(.bordered)
                    .disabled(!model.canSend)
                    .accessibilityLabel("重试 \(peer.name) 的这一批")
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func deviceSummary(for peer: BackupModel.Peer) -> some View {
        let isChecked = peer.isConnected && peer.isSelected
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                model.setPeerSelected(peer.id, selected: !peer.isSelected)
            } label: {
                Label {
                    Text("\(peer.name) · \(peer.channel.title)").font(.subheadline.weight(.semibold))
                } icon: {
                    Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                        .foregroundStyle(BackupPalette.accent)
                }
                .frame(minHeight: rowControlHeight, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!peer.isConnected || !model.canModifyPeers)
            .accessibilityLabel("\(peer.name)，\(peer.channel.title)")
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
        if peer.isConnected {
            let label = isTransferring(peer) ? "中止并断开" : "断开连接"
            Button(label) { model.disconnectPeer(peer.id) }
                .buttonStyle(.bordered)
                .accessibilityLabel("\(label) · \(peer.name)")
        } else {
            Button("重新配对") { model.retryPeer(peer.id) }
                .buttonStyle(.bordered)
                .disabled(!model.canAddDevice)
                .accessibilityLabel("重新配对 \(peer.name)")
            Button("移除设备") { model.removePeer(peer.id) }
                .buttonStyle(.bordered)
                .disabled(!model.canModifyPeers)
                .accessibilityLabel("移除 \(peer.name)")
        }
    }

    private func canRetry(_ peer: BackupModel.Peer) -> Bool {
        peer.phase == .failed || peer.phase == .declined || (peer.progress?.failures.isEmpty == false)
    }

    private func isTransferring(_ peer: BackupModel.Peer) -> Bool {
        peer.phase == .awaitingAcceptance || peer.phase == .sending
            || (model.isReceivingBatch && (model.peers.count == 1 || model.incomingPeerName == peer.name))
    }

    private func status(for peer: BackupModel.Peer) -> String {
        let finished = peer.progress?.failures.isEmpty == false ? "部分照片备份失败" : "备份完成"
        if !peer.isConnected {
            switch peer.phase {
            case .finished: return "\(finished) · 已断开连接"
            case .failed: return "备份中断 · 已断开连接"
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
        case .failed: "本批照片备份失败"
        }
    }
}
