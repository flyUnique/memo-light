import SwiftUI

struct BackupBatchView: View {
    let model: BackupModel
    let choosePhotos: () -> Void
    let openLibrary: () -> Void
    #if os(macOS)
    let selectedFiles: [URL]
    #endif

    var body: some View {
        if model.isSender {
            sending
        } else {
            receiving
        }
    }

    private var sending: some View {
        VStack(alignment: .leading, spacing: 13) {
            if model.isAwaitingAcceptance {
                BackupStageTitle("等待接收端确认", icon: "tray.and.arrow.up",
                           detail: "已准备发送 \(model.selectionCount) 张照片。")
                ProgressView()
            } else if let result = model.progress, model.sendPhase == .sending || model.sendPhase == .finished {
                let resultTitle = result.failures.isEmpty ? "备份完成" : "备份有失败"
                BackupStageTitle(model.isRunning ? "正在备份照片" : resultTitle, icon: model.isRunning ? "wifi" : "checkmark",
                           detail: model.direction?.title)
                if model.isRunning { BackupProgressBar(completed: result.completed, total: result.total) }
                BackupCounters(stored: result.stored, skipped: result.skipped, pending: result.pending, failed: result.failures.count)
                ForEach(Array(Set(result.failures)).sorted(), id: \.self) { message in
                    Text(message).font(.caption).foregroundStyle(.secondary)
                }
                if !model.isRunning {
                    Button("重发同一批") { model.send() }.buttonStyle(.borderedProminent)
                    Button("再选一批") { choosePhotos() }.buttonStyle(.bordered)
                }
            } else {
                #if os(macOS)
                BackupStageTitle("选择 Finder 图片", icon: "photo.on.rectangle",
                           detail: model.selectionCount == 0 ? "选择这一批要备份的照片原件。" : "已选 \(model.selectionCount) 张")
                if !selectedFiles.isEmpty { selectedFilePreview }
                #else
                BackupStageTitle("选择照片", icon: "photo.on.rectangle",
                           detail: model.selectionCount == 0 ? "从系统照片中选取原件。" : "已选 \(model.selectionCount) 张")
                #endif
                Button(model.selectionCount == 0 ? "选择照片" : "重新选择") { choosePhotos() }
                    .buttonStyle(.bordered)
                Button(model.sendPhase == .interrupted ? "重试这一批" : "发送到 \(recipientName)") { model.send() }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.selectionCount == 0 || model.isRunning)
            }
            BackupDisconnectButton(model: model)
        }
    }

    private var recipientName: String { model.direction == .macToIPhone ? "iPhone" : "Mac" }

    #if os(macOS)
    private var selectedFilePreview: some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: 8) {
                ForEach(selectedFiles, id: \.self) { file in
                    VStack(alignment: .leading, spacing: 4) {
                        PhotoThumbnail(file: file).frame(width: 88, height: 62)
                        Text(file.lastPathComponent).font(.caption).lineLimit(1).frame(width: 88)
                    }
                }
            }
        }
    }
    #endif

    private var receiving: some View {
        VStack(alignment: .leading, spacing: 13) {
            if let count = model.incomingCount {
                BackupStageTitle("确认接收照片", icon: "folder",
                           detail: "\(model.direction?.title ?? "") · 本批共 \(count) 张照片。")
                HStack {
                    Button("确认接收") { model.decideIncoming(true) }
                        .buttonStyle(.borderedProminent)
                    Button("拒绝本批") {
                        model.decideIncoming(false)
                        model.showNotice("已拒绝本批照片。可以等待发送端重新发送。")
                    }
                        .buttonStyle(.bordered)
                }
            } else if let result = model.incomingProgress {
                let resultTitle = result.failed == 0 ? "备份完成" : "备份有失败"
                BackupStageTitle(result.isFinished ? resultTitle : "正在接收",
                           icon: result.isFinished ? "checkmark" : "wifi", detail: model.direction?.title)
                if !result.isFinished { BackupProgressBar(completed: result.completed, total: result.total) }
                BackupCounters(stored: result.stored, skipped: result.skipped, pending: result.pending, failed: result.failed)
                if result.isFinished {
                    Button("打开备份库", action: openLibrary).buttonStyle(.borderedProminent)
                }
            } else {
                BackupStageTitle(model.direction == .macToIPhone ? "等待 Mac 发送" : "在 iPhone 选照片",
                           icon: "tray.and.arrow.down", detail: "发送端选好照片后，在这里确认接收。")
            }
            BackupDisconnectButton(model: model)
        }
    }

}
