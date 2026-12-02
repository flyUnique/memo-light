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
    @State private var guideSession = UserGuideSession()
    #if os(macOS)
    @Environment(\.controlActiveState) private var windowActivity
    @State private var selectedFiles: [URL] = []
    @State private var filePanel: NSOpenPanel?
    #else
    @State private var showScanner = false
    @State private var photoPicker: PhotoPickerRequest?
    @State private var photoDraft = IndexSet()
    @State private var interruptedPicker: PhotoPickerRequest?
    @State private var isOpeningPicker = false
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
                #if os(macOS)
                if selected == .settings { model.refreshSavedParameters() }
                #endif
            }
        #if os(macOS)
            .focusedSceneValue(\.workspaceDestination, $section)
            .onChange(of: windowActivity) { _, activity in
                if activity == .key { model.refreshSavedParameters() }
            }
            .onChange(of: model.incomingCount) { _, count in
                guard count != nil, let filePanel, !filePanel.canChooseDirectories else { return }
                // Only URLs authorized by a completed Open panel belong to the outgoing batch.
                filePanel.cancel(nil)
                model.showNotice("收到接收请求，处理后可继续选择照片。")
            }
            .onChange(of: model.hasSession) { _, connected in
                if !connected { filePanel?.cancel(nil) }
            }
            .onDisappear {
                filePanel?.cancel(nil)
                model.closeWindow()
            }
        #else
            .onChange(of: model.incomingCount) { _, count in
                guard count != nil else { return }
                if let request = photoPicker {
                    // Selection indexes belong to this exact Photos fetch result.
                    interruptedPicker = photoDraft.isEmpty ? nil : request
                    photoPicker = nil
                    if interruptedPicker != nil { model.showNotice("已暂存选片，处理接收请求后可继续选择。") }
                }
                preview = nil
                section = .work
            }
            .onChange(of: model.isReady) { _, ready in
                if !ready {
                    photoPicker = nil
                    interruptedPicker = nil
                    photoDraft.removeAll()
                }
            }
            .quickLookPreview($preview)
            .sheet(item: $photoPicker) { request in
                PhotoSelectionView(assets: request.assets, selected: $photoDraft) {
                    guard photoPicker?.id == request.id, model.canSend else { return }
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
                WorkspaceSidebar(selection: $section, compact: compact,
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

    @ViewBuilder
    private func page(_ destination: WorkspaceSection, compact: Bool) -> some View {
        switch destination {
        case .guide:
            VStack(spacing: 0) {
                #if os(macOS)
                if model.incomingCount != nil {
                    incomingRequestButton
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .padding()
                }
                #endif
                UserGuideView(session: guideSession)
            }
            .accessibilityIdentifier(destination.identifier)
        case .work:
            scrollingPage(destination, compact: compact) {
                #if os(macOS)
                WorkspaceSummary(model: model)
                #endif
                workspace
                #if os(macOS)
                if model.hasSession { notice }
                #else
                notice
                #endif
            }
        case .library:
            scrollingPage(destination, compact: compact) {
                library
                notice
            }
        #if os(macOS)
        case .settings:
            scrollingPage(destination, compact: compact) {
                WorkspaceSettingsView(model: model, chooseFolder: chooseFolder)
            }
        #endif
        }
    }

    private func scrollingPage<Content: View>(
        _ destination: WorkspaceSection, compact: Bool, @ViewBuilder content: () -> Content
    ) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                pageHeader(destination)
                content()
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
        .id(destination)
        .background(BackupPalette.canvas)
        .accessibilityIdentifier(destination.identifier)
    }

    private func pageHeader(_ destination: WorkspaceSection) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            #if os(iOS)
            HStack(spacing: 7) {
                MemolightMark(size: 22).accessibilityHidden(true)
                Text("光影拾记").font(.subheadline.weight(.semibold))
            }
            .accessibilityElement(children: .combine)
            #endif
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 16) {
                    pageTitle(destination)
                    Spacer(minLength: 0)
                    headerAccessory(destination)
                }
                VStack(alignment: .leading, spacing: 8) {
                    pageTitle(destination)
                    headerAccessory(destination)
                }
            }
        }
    }

    @ViewBuilder
    private func headerAccessory(_ destination: WorkspaceSection) -> some View {
        #if os(macOS)
        if destination != .work, model.incomingCount != nil {
            incomingRequestButton
        } else if destination != .settings {
            connectionStatus
        }
        #else
        connectionStatus
        #endif
    }

    #if os(macOS)
    private var incomingRequestButton: some View {
        Button("查看接收请求") { section = .work }.backupPrimaryAction()
    }
    #endif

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
            label = model.activeChannel.map { "等待确认配对 · \($0.title)" } ?? "等待确认配对"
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

    private var workspace: some View {
        VStack(alignment: .leading, spacing: 14) {
            if model.isReady {
                batch
            } else {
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
        BackupPairingView(model: model)
        #else
        BackupPairingView(model: model, openScanner: { showScanner = true })
        #endif
    }

    private var batch: some View {
        #if os(macOS)
        BackupBatchView(model: model, choosePhotos: choosePhotos, openLibrary: { section = .library },
                        selectedFiles: selectedFiles, chooseFolder: chooseFolder)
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
        presentPanel(choosingFolder: false) { files in
            guard model.canSend else { return }
            selectedFiles = files
            let source = FilePhotoSource(files: files)
            model.select(items: source.itemIDs, source: source)
        }
        #else
        guard !isOpeningPicker else { return }
        isOpeningPicker = true
        Task {
            defer { isOpeningPicker = false }
            let authorization = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            guard model.canSend else { return }
            guard authorization == .authorized || authorization == .limited else {
                model.showNotice("请在设置中允许「光影拾记」读取照片。")
                return
            }
            if let interruptedPicker {
                photoPicker = interruptedPicker
                self.interruptedPicker = nil
            } else {
                let assets = await IOSPhotoSource.selectableAssets()
                guard model.canSend else { return }
                photoDraft.removeAll()
                photoPicker = PhotoPickerRequest(assets: assets)
            }
        }
        #endif
    }

    #if os(macOS)
    private func chooseFolder() {
        presentPanel(choosingFolder: true) { files in
            if let location = files.first { model.useBackupFolder(location) }
        }
    }

    private func presentPanel(choosingFolder: Bool, selection: @escaping ([URL]) -> Void) {
        guard filePanel == nil, let window = NSApp.keyWindow else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = choosingFolder
        panel.canCreateDirectories = choosingFolder
        panel.canChooseFiles = !choosingFolder
        panel.allowsMultipleSelection = !choosingFolder
        filePanel = panel
        panel.beginSheetModal(for: window) { response in
            filePanel = nil
            if response == .OK { selection(panel.urls) }
        }
    }
    #endif
}
