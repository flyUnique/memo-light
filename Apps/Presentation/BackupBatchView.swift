import SwiftUI

struct BackupBatchView: View {
    let model: BackupModel
    let choosePhotos: () -> Void
    let openLibrary: () -> Void
    #if os(macOS)
    let selectedFiles: [URL]
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 19) {
            if model.isSender { sending } else { receiving }
            Divider()
            BackupDisconnectButton(model: model)
        }
        .backupPanel()
    }

    private var recipientName: String { model.direction == .macToIPhone ? "iPhone" : "Mac" }
    private var senderName: String { model.direction == .macToIPhone ? "Mac" : "iPhone" }

    @ViewBuilder private var sending: some View {
        if model.isAwaitingAcceptance {
            BackupStageTitle("等待接收端确认", icon: "tray.and.arrow.up",
                             detail: "已提交 \(model.selectionCount) 张照片，请在 \(recipientName) 上确认接收。")
            ProgressView().controlSize(.small).accessibilityLabel("等待确认")
        } else if let result = model.progress, model.sendPhase == .sending || model.sendPhase == .finished {
            resultSummary(
                running: model.isRunning, stored: result.stored, skipped: result.skipped,
                failed: result.failures.count, pending: result.pending, total: result.total
            )
            ForEach(Array(Set(result.failures)).sorted(), id: \.self) { message in
                Label(message, systemImage: "exclamationmark.circle")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !model.isRunning {
                if result.failures.isEmpty {
                    BatchActions(primary: "再选一批", action: choosePhotos, secondary: "重发同一批", alternative: model.send)
                } else {
                    BatchActions(primary: "重发同一批", action: model.send, secondary: "再选一批", alternative: choosePhotos)
                }
            }
        } else {
            let selection = model.selectionCount
            BackupStageTitle(
                selection == 0 ? "选择要备份的照片" : "已选 \(selection) 张照片",
                icon: "photo.on.rectangle.angled",
                detail: selection == 0 ? "从本机选择 JPEG、HEIC 或 PNG 静态原件。"
                    : "发送后，请在 \(recipientName) 确认接收。"
            )
            #if os(macOS)
            if selection > 0 { selectedFilePreview }
            #endif
            if selection == 0 {
                Button(action: choosePhotos) { Label("选择照片", systemImage: "plus") }
                    .backupPrimaryAction()
            } else {
                BatchActions(primary: model.sendPhase == .interrupted ? "重试这一批" : "发送到 \(recipientName)",
                             action: model.send, secondary: "重新选择", alternative: choosePhotos)
            }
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
                             detail: "这批照片来自 \(senderName)，接收后将保存到本机备份库。")
            BatchActions(primary: "确认接收", action: { model.decideIncoming(true) },
                         secondary: "拒绝本批", alternative: {
                model.decideIncoming(false)
                model.showNotice("已拒绝本批照片。可以等待发送端重新发送。")
            })
        } else if let result = model.incomingProgress {
            resultSummary(
                running: !result.isFinished, stored: result.stored, skipped: result.skipped,
                failed: result.failed, pending: result.pending, total: result.total
            )
            if result.isFinished {
                Button(action: openLibrary) { Label("打开备份库", systemImage: "photo.stack") }
                    .backupPrimaryAction()
            }
        } else {
            BackupStageTitle("等待 \(senderName) 发送", icon: "tray.and.arrow.down",
                             detail: "在 \(senderName) 选好照片并发送，接收请求会出现在这里。")
        }
    }

    @ViewBuilder private func resultSummary(
        running: Bool, stored: Int, skipped: Int, failed: Int, pending: Int, total: Int
    ) -> some View {
        let title = running ? (model.isSender ? "正在发送照片" : "正在接收照片") : (failed > 0 ? "部分照片备份失败" : "备份完成")
        let icon = running ? "arrow.left.arrow.right" : (failed > 0 ? "exclamationmark.triangle" : "checkmark.circle")
        let detail = !running && total > 0 && skipped == total ? "接收端已有这批照片的完整副本。" : model.direction?.title
        BackupStageTitle(title, icon: icon, detail: detail)
        if running { BackupProgressBar(completed: total - pending, total: total) }
        BackupCounters(stored: stored, skipped: skipped, pending: pending, failed: failed)
    }
}

private struct BatchActions: View {
    let primary: String
    let action: () -> Void
    let secondary: String
    let alternative: () -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { buttons }
            VStack(alignment: .leading, spacing: 8) { buttons }
        }
    }

    @ViewBuilder private var buttons: some View {
        Button(primary, action: action).backupPrimaryAction()
        Button(secondary, action: alternative).buttonStyle(.bordered)
    }
}
