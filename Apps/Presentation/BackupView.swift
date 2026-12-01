import BackupCore
import BackupSources
import SwiftUI
#if os(macOS)
import AppKit
#else
import Photos
import QuickLook
#endif

struct BackupView: View {
    @State private var model = BackupModel()
    @State private var section = WorkspaceSection.work
    #if os(macOS)
    private var direction: BackupDirection { model.direction ?? model.preferredDirection }
    @State private var selectedFiles: [URL] = []
    #else
    @State private var showScanner = false
    @State private var photoPicker: PhotoPickerRequest?
    @State private var preview: URL?

    private struct PhotoPickerRequest: Identifiable {
        let id = UUID()
        let assets: PHFetchResult<PHAsset>
    }
    #endif

    var body: some View {
        layout
            .background(BackupPalette.canvas.ignoresSafeArea())
            .foregroundStyle(BackupPalette.ink)
            .tint(BackupPalette.accent)
            .task { await model.load() }
            .onChange(of: section) { _, selected in
                if selected == .library { Task { await model.refresh() } }
            }
            .onChange(of: model.incomingCount) { _, count in
                if count != nil { section = .work }
            }
        #if os(macOS)
            .onDisappear { model.closeWindow() }
        #else
            .onChange(of: model.isReady) { _, ready in
                if !ready { photoPicker = nil }
            }
            .quickLookPreview($preview)
            .sheet(item: $photoPicker) { request in
                PhotoSelectionView(assets: request.assets) {
                    model.select(items: $0, source: IOSPhotoSource())
                }
            }
            .sheet(isPresented: $showScanner) {
                NavigationStack {
                    PairingScanner { value in
                        showScanner = false
                        model.join(value)
                    } onError: { message in
                        showScanner = false
                        model.showNotice(message)
                    }
                    .navigationTitle("扫描 Mac 上的配对码")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("关闭") { showScanner = false }
                        }
                    }
                }
            }
        #endif
    }

    @ViewBuilder
    private var layout: some View {
        #if os(macOS)
        GeometryReader { geometry in
            let compact = geometry.size.width < 800
            HStack(spacing: 0) {
                WorkspaceSidebar(selection: $section, compact: compact, direction: direction,
                                 libraryCount: model.records.count)
                page(section, compact: compact)
            }
        }
        .frame(minWidth: 640, minHeight: 450)
        #else
        TabView(selection: $section) {
            ForEach(WorkspaceSection.allCases) { destination in
                page(destination, compact: true)
                    .tabItem { Label(destination.title, systemImage: destination.symbol) }
                    .tag(destination)
            }
        }
        #endif
    }

    private func page(_ destination: WorkspaceSection, compact: Bool) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                pageHeader(destination)
                if destination == .work {
                    workspace
                    #if os(macOS)
                    // Before a session starts, the pairing card presents notices alongside its action.
                    if model.hasSession { notice }
                    WorkspaceDirectionPicker(
                        selection: Binding(get: { direction }, set: model.setPreferredDirection),
                        locked: model.isDirectionLocked
                    )
                    storageLocation
                    #else
                    notice
                    #endif
                } else {
                    library
                    notice
                }
            }
            .frame(maxWidth: 960)
            #if os(macOS)
            .padding(.horizontal, compact ? 24 : 32)
            .padding(.top, 24)
            .padding(.bottom, 28)
            #else
            .padding(.horizontal, 18)
            .padding(.vertical, 16)
            #endif
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .background(BackupPalette.canvas)
        .accessibilityIdentifier(destination == .work ? "workspace" : "library")
    }

    private func pageHeader(_ destination: WorkspaceSection) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            #if os(iOS)
            HStack(spacing: 7) {
                MemolightMark(size: 22).accessibilityHidden(true)
                Text("Memolight").font(.subheadline.weight(.semibold))
            }
            .accessibilityElement(children: .combine)
            #endif
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 16) {
                    pageTitle(destination)
                    Spacer(minLength: 0)
                    connectionStatus
                }
                VStack(alignment: .leading, spacing: 8) {
                    pageTitle(destination)
                    connectionStatus
                }
            }
        }
    }

    private func pageTitle(_ destination: WorkspaceSection) -> some View {
        Text(destination.title)
            .font(.largeTitle.bold())
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityAddTraits(.isHeader)
    }

    private var connectionStatus: some View {
        let label: String
        let color: Color
        if model.isReady {
            label = model.activeChannel.map { "设备已配对 · \($0.title)" } ?? "设备已配对"
            color = BackupPalette.success
        } else if model.hasSession {
            label = "等待确认配对"
            color = BackupPalette.warning
        } else if model.invitation != nil {
            label = model.activeChannel == .localNetwork ? "等待扫码" : "等待连接"
            color = BackupPalette.warning
        } else if model.isBusy {
            label = model.activeChannel.map { "正在连接 · \($0.title)" } ?? "正在连接"
            color = BackupPalette.warning
        } else {
            label = "设备未配对"
            color = BackupPalette.muted
        }
        return HStack(spacing: 7) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(label).font(.subheadline.weight(.medium))
        }
        .fixedSize(horizontal: true, vertical: false)
        .foregroundStyle(BackupPalette.ink)
        .padding(.horizontal, 11)
        .padding(.vertical, 6)
        .background(BackupPalette.surface, in: Capsule())
        .overlay { Capsule().strokeBorder(BackupPalette.line, lineWidth: 1) }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var notice: some View {
        if let message = model.notice {
            Label(message, systemImage: "info.circle.fill")
                .font(.callout)
                .foregroundStyle(BackupPalette.ink)
                .fixedSize(horizontal: false, vertical: true)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(BackupPalette.accentSoft, in: RoundedRectangle(cornerRadius: 12))
                .accessibilityIdentifier("backupNotice")
        }
    }

    #if os(macOS)
    private var storageLocation: some View {
        HStack(spacing: 12) {
            Image(systemName: direction == .iphoneToMac ? "folder" : "iphone")
                .font(.title3.weight(.medium))
                .foregroundStyle(BackupPalette.accent)
                .frame(width: 38, height: 38)
                .background(BackupPalette.accentSoft, in: RoundedRectangle(cornerRadius: 11))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("接收位置").font(.caption).foregroundStyle(BackupPalette.muted)
                if direction == .iphoneToMac {
                    Text(model.folder?.path(percentEncoded: false) ?? "尚未选择保存位置")
                        .font(.body.weight(.medium))
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(model.folder?.path(percentEncoded: false) ?? "选择存放照片副本的文件夹")
                } else {
                    Text("iPhone 应用内备份库").font(.body.weight(.medium))
                }
            }
            Spacer(minLength: 6)
            if direction == .iphoneToMac {
                if !model.isBusy && !model.hasSession {
                    Button(model.folder == nil ? "选择文件夹" : "更改文件夹", action: chooseFolder)
                        .controlSize(.regular)
                } else if let folder = model.folder {
                    Button("在 Finder 查看") { NSWorkspace.shared.open(folder) }
                        .controlSize(.regular)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(BackupPalette.surface, in: RoundedRectangle(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(BackupPalette.line)
                .allowsHitTesting(false)
        }
    }
    #endif

    private var workspace: some View {
        VStack(alignment: .leading, spacing: 14) {
            if model.isReady {
                batch
            } else {
                #if os(macOS)
                if !model.hasSession { WorkspaceAccessPicker(model: model) }
                #endif
                pairing
                if !model.hasSession {
                    if let progress = model.progress, model.sendPhase == .interrupted {
                        BackupCounters(stored: progress.stored, skipped: progress.skipped, pending: progress.pending,
                                       failed: progress.failures.count)
                    }
                    if let progress = model.incomingProgress, !progress.isFinished {
                        BackupCounters(stored: progress.stored, skipped: progress.skipped, pending: progress.pending,
                                       failed: progress.failed)
                    }
                }
            }
        }
        .buttonBorderShape(.roundedRectangle(radius: 9))
        #if os(iOS)
        .controlSize(.large)
        #endif
    }

    private var pairing: some View {
        #if os(macOS)
        BackupPairingView(model: model, direction: direction, chooseFolder: chooseFolder)
        #else
        BackupPairingView(model: model, openScanner: { showScanner = true })
        #endif
    }

    private var batch: some View {
        #if os(macOS)
        BackupBatchView(model: model, choosePhotos: choosePhotos, openLibrary: { section = .library },
                        selectedFiles: selectedFiles)
        #else
        BackupBatchView(model: model, choosePhotos: choosePhotos, openLibrary: { section = .library })
        #endif
    }

    private var library: some View {
        #if os(macOS)
        BackupLibraryView(model: model, chooseFolder: chooseFolder)
        #else
        BackupLibraryView(model: model, previewPhoto: { preview = $0 })
        #endif
    }

    private func choosePhotos() {
        #if os(macOS)
        let picker = NSOpenPanel()
        picker.canChooseDirectories = false
        picker.allowsMultipleSelection = true
        if picker.runModal() == .OK, model.isReady, model.isSender, !model.isRunning {
            selectedFiles = picker.urls
            let source = FilePhotoSource(files: selectedFiles)
            model.select(items: source.itemIDs, source: source)
        }
        #else
        Task {
            let authorization = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            guard model.isReady, model.isSender, !model.isRunning else { return }
            guard authorization == .authorized || authorization == .limited else {
                model.showNotice("请在设置中允许 Memolight 读取照片。")
                return
            }
            photoPicker = PhotoPickerRequest(assets: IOSPhotoSource.selectableAssets())
        }
        #endif
    }

    #if os(macOS)
    private func chooseFolder() {
        let picker = NSOpenPanel()
        picker.canChooseDirectories = true
        picker.canChooseFiles = false
        picker.canCreateDirectories = true
        if picker.runModal() == .OK, let location = picker.url {
            model.useBackupFolder(location)
        }
    }
    #endif
}
