import BackupStorage
import SwiftUI
#if os(macOS)
import AppKit
#endif

struct BackupLibraryView: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let model: BackupModel
    @State private var openTask: Task<Void, Never>?
    @State private var feedback: (item: UUID, text: String)?
    #if os(macOS)
    let chooseFolder: () -> Void
    #else
    let previewPhoto: (URL) -> Void
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            if let message = model.libraryReadError {
                VStack(alignment: .leading, spacing: 12) {
                    Label(message, systemImage: "exclamationmark.triangle")
                    reload
                }
                .backupPanel()
            }
            if model.records.isEmpty && model.isLoadingLibrary && model.libraryReadError == nil {
                ProgressView("正在读取备份库…")
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity)
                    .backupPanel()
            } else if model.records.isEmpty && model.libraryReadError == nil {
                emptyLibrary
            } else if !model.records.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Text("已备份的照片")
                        .font(.title3.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text(model.records.count, format: .number)
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("已备份 \(model.records.count) 张照片")

                LazyVGrid(columns: columns, alignment: .leading, spacing: 18) {
                    ForEach(model.records) { record in photoTile(record) }
                }
            }
            if model.folder != nil && model.libraryReadError == nil { reload }
            #if os(macOS)
            if let folder = model.folder { storageLocation(folder) }
            #endif
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onReceive(NotificationCenter.default.publisher(for: BackupModel.libraryDidChange)) { change in
            guard let folder = change.object as? URL, folder == model.folder else { return }
            Task { await model.refresh(force: false) }
        }
        .onDisappear { openTask?.cancel() }
        .onChange(of: model.folder) { openTask?.cancel() }
    }

    private var reload: some View {
        Button(model.isLoadingLibrary ? "正在读取…" : "重新读取") {
            feedback = nil
            Task { await model.refresh() }
        }
        .buttonStyle(.bordered)
        .disabled(model.isLoadingLibrary)
    }

    private var columns: [GridItem] {
        #if os(macOS)
        [GridItem(.adaptive(minimum: 160), spacing: 14, alignment: .topLeading)]
        #else
        typeSize.isAccessibilitySize ? [GridItem(.flexible())] : [GridItem(.adaptive(minimum: 122), spacing: 12)]
        #endif
    }

    private var emptyLibrary: some View {
        VStack(spacing: 15) {
            emptyPrints
            VStack(spacing: 7) {
                Text(emptyTitle)
                    .font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(emptyDetail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if model.folder == nil {
                #if os(macOS)
                if let message = model.folderSettingsError {
                    Text(message).font(.callout).foregroundStyle(BackupPalette.warning)
                }
                if model.canChooseFolder {
                    Button("选择保存位置", action: chooseFolder).backupPrimaryAction()
                }
                #else
                Button("重试打开备份库") { Task { await model.load() } }.backupPrimaryAction()
                #endif
            }
        }
        .multilineTextAlignment(.center)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity)
        .backupPanel()
    }

    private var emptyPrints: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8)
                .fill(BackupPalette.accentSoft)
                .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(BackupPalette.line) }
                .rotationEffect(.degrees(-13))
                .offset(x: -10, y: -3)
            Image(systemName: "mountain.2")
                .font(.system(size: 25, weight: .light))
                .foregroundStyle(BackupPalette.accent)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(BackupPalette.accentSoft, in: RoundedRectangle(cornerRadius: 4))
                .padding(5)
                .padding(.bottom, 5)
                .background(BackupPalette.surface, in: RoundedRectangle(cornerRadius: 8))
                .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(BackupPalette.line) }
                .rotationEffect(.degrees(7))
                .offset(x: 7, y: 4)
        }
        .frame(width: 76, height: 62)
        .padding(12)
        .accessibilityHidden(true)
    }

    private var emptyTitle: String {
        guard model.folder == nil else { return "还没有备份的照片" }
        #if os(macOS)
        return model.canChooseFolder ? "先选一个保存位置" : "首次接收时选择保存位置"
        #else
        return "暂时无法打开备份库"
        #endif
    }

    private var emptyDetail: String {
        #if os(macOS)
        return model.folder == nil ? "选定文件夹后，Mac 会在其中创建备份库，保存收到的照片原件。"
            : "收到的照片会出现在这里。"
        #else
        return model.folder == nil ? "请检查设备存储空间，再试一次。" : "收到的照片会出现在这里，可预览或通过系统分享导出。"
        #endif
    }

    private func photoTile(_ record: BackupRecord) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                open(record)
            } label: {
                Rectangle().fill(Color.clear)
                    .aspectRatio(4.0 / 3.0, contentMode: .fit)
                    .overlay {
                        PhotoThumbnail(file: record.fileURL, expectedRevision: record.fileRevision, contentMode: .fit)
                            .id(record.thumbnailID)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("预览照片 \(record.photo.displayName)")
            HStack(spacing: 4) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: record.photo.displayName)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(record.photo.byteCount, format: .byteCount(style: .file))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                #if os(iOS)
                Spacer(minLength: 0)
                ShareLink(item: record.fileURL) {
                    Image(systemName: "square.and.arrow.up")
                        .frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel("分享 \(record.photo.displayName)")
                #endif
            }
            .padding(.top, 6)
            if let feedback, feedback.item == record.thumbnailID {
                Text(feedback.text).font(.callout).foregroundStyle(BackupPalette.warning)
                Button("重试") { open(record) }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("重试打开 \(record.photo.displayName)")
            }
        }
    }

    private func open(_ record: BackupRecord) {
        feedback = nil
        openTask?.cancel()
        openTask = Task {
            let available = await FileThumbnailLoader.shared.isCurrent(record)
            guard !Task.isCancelled, model.records.contains(where: { $0.thumbnailID == record.thumbnailID }) else { return }
            let opened: Bool
            #if os(macOS)
            opened = available && NSWorkspace.shared.open(record.fileURL)
            #else
            if available { previewPhoto(record.fileURL) }
            opened = available
            #endif
            if !opened {
                let message = available ? "无法打开照片。请检查预览应用后重试。" : "原件不可用或已变化。请重新读取备份库。"
                feedback = (record.thumbnailID, message)
                AccessibilityNotification.Announcement(message).post()
            }
        }
    }

    #if os(macOS)
    private func storageLocation(_ folder: URL) -> some View {
        VStack(alignment: .leading, spacing: 13) {
            Label("保存位置", systemImage: "folder")
                .font(.headline)
            Text(verbatim: folder.path(percentEncoded: false))
                .font(.callout)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                FinderButton(folder: folder)
                if !model.hasSession && !model.isBusy {
                    Button("更改保存位置", action: chooseFolder)
                        .buttonStyle(.link)
                }
            }
        }
        .backupPanel()
    }
    #endif
}

#if os(macOS)
struct FinderButton: View {
    let folder: URL
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(failed ? "重试在 Finder 查看" : "在 Finder 查看") {
                failed = !NSWorkspace.shared.open(folder)
                if failed { AccessibilityNotification.Announcement(errorMessage).post() }
            }
            .buttonStyle(.bordered)
            if failed { Text(errorMessage).font(.callout).foregroundStyle(BackupPalette.warning) }
        }
        .onChange(of: folder) { failed = false }
    }

    private var errorMessage: String { "无法打开文件夹，请检查目录权限和存储位置。" }
}
#endif
