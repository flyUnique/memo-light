import SwiftUI
#if os(macOS)
import AppKit
#endif

struct BackupLibraryView: View {
    let model: BackupModel
    #if os(macOS)
    let chooseFolder: () -> Void
    #else
    let previewPhoto: (URL) -> Void
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            #if os(macOS)
            BackupStageTitle("Mac 备份库", icon: "folder", detail: model.folder?.path ?? "还没有选择保存位置。")
            HStack {
                if let folder = model.folder {
                    Button("在 Finder 查看") { NSWorkspace.shared.open(folder) }
                }
                if !model.hasSession && !model.isBusy {
                    Button(model.folder == nil ? "选择保存位置" : "更改保存位置") { chooseFolder() }
                }
            }
            .buttonStyle(.bordered)
            #else
            BackupStageTitle("iPhone 备份库", icon: "folder", detail: "照片存储在应用内，可查看或通过系统分享导出。")
            #endif

            if model.folder == nil {
                #if os(iOS)
                Button("重试打开备份库") { Task { await model.load() } }
                    .buttonStyle(.borderedProminent)
                #endif
            } else if model.records.isEmpty {
                Text("备份完成的照片会出现在这里。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 95)
                    .background(BackupPalette.softGreen, in: RoundedRectangle(cornerRadius: 6))
            } else {
                Text("已备份 \(model.records.count) 张照片")
                    .font(.callout)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 115), spacing: 8)], spacing: 9) {
                    ForEach(model.records) { record in
                        VStack(alignment: .leading, spacing: 6) {
                            Button {
                                #if os(macOS)
                                NSWorkspace.shared.open(record.fileURL)
                                #else
                                previewPhoto(record.fileURL)
                                #endif
                            } label: {
                                PhotoThumbnail(file: record.fileURL).frame(height: 88)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("查看 \(record.photo.displayName)")

                            HStack {
                                Text(record.photo.displayName)
                                    .font(.caption)
                                    .lineLimit(1)
                                #if os(iOS)
                                Spacer(minLength: 0)
                                ShareLink(item: record.fileURL) {
                                    Image(systemName: "square.and.arrow.up")
                                }
                                .accessibilityLabel("分享 \(record.photo.displayName)")
                                #endif
                            }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
