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
    private enum Section { case work, library }

    @State private var model = BackupModel()
    @State private var section = Section.work
    #if os(macOS)
    @State private var direction = BackupDirection.iphoneToMac
    @State private var selectedFiles: [URL] = []
    #else
    @State private var showScanner = false
    @State private var showPhotos = false
    @State private var assets: PHFetchResult<PHAsset>?
    @State private var preview: URL?
    #endif

    var body: some View {
        layout
            .background(BackupPalette.paper.ignoresSafeArea())
            .foregroundStyle(BackupPalette.ink)
            .tint(BackupPalette.accent)
            .preferredColorScheme(.light)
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
                if !ready { showPhotos = false }
            }
            .quickLookPreview($preview)
            .sheet(isPresented: $showPhotos) {
                if let assets {
                    PhotoSelectionView(assets: assets) {
                        model.select(items: $0, source: IOSPhotoSource())
                    }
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

    private var layout: some View {
        #if os(macOS)
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                brand
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Label("Mac", systemImage: "desktopcomputer")
                            .font(.headline)
                        Text(role)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        navigation
                    }
                    .padding(14)
                    Divider()
                    if section == .work {
                        directionControls
                        Divider()
                        workspace
                            .padding(22)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        library
                            .padding(22)
                    }
                }
                .background(BackupPalette.surface)
                .overlay { Rectangle().strokeBorder(BackupPalette.line, lineWidth: 1).allowsHitTesting(false) }
                notice
            }
            .frame(maxWidth: 830)
            .padding(26)
            .frame(maxWidth: .infinity)
        }
        #else
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                brand
                if section == .work {
                    workspace
                        .padding(18)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(BackupPalette.softGreen, in: RoundedRectangle(cornerRadius: 13))
                } else {
                    library
                }
                notice
            }
            .padding(18)
            .frame(maxWidth: 600)
            .frame(maxWidth: .infinity)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                Divider()
                navigation
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
            }
            .background(BackupPalette.surface)
        }
        #endif
    }

    private var brand: some View {
        HStack(spacing: 10) {
            Image(systemName: "viewfinder")
                .overlay { Image(systemName: "sparkle").font(.caption2) }
                .foregroundStyle(.white)
                .frame(width: 33, height: 33)
                .background(BackupPalette.accent, in: RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                Text("Memolight").font(.headline)
                Text("光影拾记").font(.caption).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            Spacer()
            Label(model.isReady ? "设备已配对" : (model.hasSession ? "确认配对" : "设备未配对"),
                  systemImage: model.isReady ? "wifi" : "circle.dotted")
                .font(.caption)
                .foregroundStyle(BackupPalette.olive)
        }
    }

    private var navigation: some View {
        HStack(spacing: 5) {
            #if os(macOS)
            navigationButton(.work, title: "工作台", icon: "link")
            #else
            navigationButton(.work, title: "备份", icon: "link")
                .frame(maxWidth: .infinity)
            #endif
            navigationButton(.library, title: "备份库", icon: "folder", count: model.records.count)
                #if os(iOS)
                .frame(maxWidth: .infinity)
                #endif
        }
    }

    private func navigationButton(_ target: Section, title: String, icon: String, count: Int? = nil) -> some View {
        Button {
            section = target
        } label: {
            HStack(spacing: 5) {
                Label(title, systemImage: icon)
                if let count { Text(count, format: .number).monospacedDigit() }
            }
            .font(.subheadline.weight(.medium))
            .padding(.horizontal, 10)
            #if os(iOS)
            .frame(maxWidth: .infinity, minHeight: 44)
            #else
            .frame(minHeight: 29)
            #endif
            .background(section == target ? BackupPalette.softGreen : .clear, in: RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .foregroundStyle(BackupPalette.olive)
        .accessibilityAddTraits(section == target ? .isSelected : [])
    }

    private var notice: some View {
        Group {
            if let message = model.notice {
                Label(message, systemImage: "info.circle")
                    .font(.callout)
                    .foregroundStyle(BackupPalette.olive)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("backupNotice")
            }
        }
    }

    #if os(macOS)
    private var role: String { direction == .macToIPhone ? "发送端" : "接收端" }

    private var step: Int {
        if !model.isReady { return 1 }
        if model.isRunning || model.incomingCount != nil || model.incomingProgress != nil
            || (model.isSender && model.progress != nil) { return 3 }
        return 2
    }

    private var directionControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("备份方向").font(.caption.weight(.semibold))
                ForEach(BackupDirection.allCases, id: \.self) { option in
                    Button(option.title) { direction = option }
                        .buttonStyle(.bordered)
                        .tint(direction == option ? BackupPalette.accent : BackupPalette.olive)
                        .accessibilityAddTraits(direction == option ? .isSelected : [])
                }
            }
            .disabled(model.isBusy || model.hasSession || model.invitation != nil)
            HStack(spacing: 14) {
                ForEach(Array(["配对", "选照片", "备份"].enumerated()), id: \.offset) { index, label in
                    Label(label, systemImage: index + 1 < step ? "checkmark.circle.fill" : "\(index + 1).circle")
                        .font(.caption.weight(index + 1 == step ? .semibold : .regular))
                        .foregroundStyle(index + 1 == step ? BackupPalette.accent : BackupPalette.olive)
                }
            }
            .accessibilityLabel("第 \(step) 步，\(["配对", "选照片", "备份"][step - 1])")
        }
        .padding(14)
    }
    #endif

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
        .buttonBorderShape(.roundedRectangle(radius: 5))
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
            let options = PHFetchOptions()
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            options.predicate = NSPredicate(
                format: "(mediaSubtypes & %d) == 0", PHAssetMediaSubtype.photoLive.rawValue
            )
            assets = PHAsset.fetchAssets(with: .image, options: options)
            showPhotos = true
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
