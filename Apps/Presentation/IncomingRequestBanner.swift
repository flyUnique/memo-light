import SwiftUI

struct ReviewCountdown: View {
    let deadline: ContinuousClock.Instant

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let remaining = ContinuousClock.now.duration(to: deadline)
            let seconds = max(0, remaining.components.seconds + (remaining.components.attoseconds > 0 ? 1 : 0))
            Text(seconds > 0 ? "剩余 \(seconds) 秒" : "确认已超时")
                .monospacedDigit()
                .foregroundStyle(seconds <= 15 ? BackupPalette.warning : BackupPalette.muted)
        }
    }
}

struct IncomingRequestBanner: View {
    let model: BackupModel
    let action: () -> Void

    var body: some View {
        if model.incomingCount != nil || model.expiredReviewPeer != nil {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { details; Spacer(minLength: 0); button }
                VStack(alignment: .leading, spacing: 6) { details; button }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(BackupPalette.surface)
            .overlay(alignment: .bottom) { Divider() }
            .accessibilityElement(children: .contain)
        }
    }

    @ViewBuilder private var details: some View {
        if let count = model.incomingCount, let deadline = model.incomingDeadline {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(model.incomingPeerLabel ?? "对方设备") 请求发送 \(count) 张").font(.subheadline)
                ReviewCountdown(deadline: deadline).font(.callout)
            }
        } else if let peer = model.expiredReviewPeer {
            Text("\(peer.label) 的接收请求已超时。连接已结束，请重新配对。")
                .font(.callout).foregroundStyle(BackupPalette.warning)
        }
    }

    @ViewBuilder private var button: some View {
        if let request = model.pendingRequestID {
            Button("查看接收请求") {
                if model.reviewIncoming(request) { action() }
            }
            .backupPrimaryAction()
        } else {
            Button("查看设备") {
                if model.pendingRequestID == nil { action() }
            }
            .buttonStyle(.bordered)
        }
    }
}
