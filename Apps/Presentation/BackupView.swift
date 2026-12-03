import BackupLAN
import BackupSources
import Network
import SwiftUI
#if os(macOS)
import AppKit
import UniformTypeIdentifiers
#else
import Photos
import QuickLook
import UIKit
#endif

struct BackupView: View {
    @State private var model = BackupModel()
    @State private var section = WorkspaceSection.work
    @State private var guideSession = UserGuideSession()
    @State private var nearbySearch: NearbySearch?
    @State private var showsManualPairing = false
    @State private var incomingNavigation = 0
    #if os(macOS)
    @Environment(\.controlActiveState) private var windowActivity
    @State private var selectedFiles: [URL] = []
    @State private var filePanel: NSOpenPanel?
    #else
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.verticalSizeClass) private var heightClass
    @State private var workspaceSize = CGSize.zero
    @State private var showScanner = false
    @State private var nearbyTag = NearbyNFCTag()
    @State private var tagTask: Task<Void, Never>?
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

    @MainActor private final class NearbySearch: Identifiable {
        nonisolated let id = UUID()
        let scanner = NearbyBluetoothScanner()
        var isJoining = false
    }

    var body: some View {
        layout
            .background(BackupPalette.canvas.ignoresSafeArea())
            .foregroundStyle(BackupPalette.ink)
            .tint(BackupPalette.accent)
            .task { await model.load() }
            .onChange(of: section) { _, selected in
                if selected == .library { Task { await model.refresh(force: false) } }
                if selected == .settings { Task { await model.refreshSavedParameters() } }
            }
            .sheet(item: $nearbySearch) { search in
                nearbyDevices(for: search)
                    .onDisappear { if !search.isJoining { search.scanner.cancel() } }
            }
            .onChange(of: showsPairing) { _, visible in
                guard !visible else { return }
                nearbySearch = nil
                showsManualPairing = false
                #if os(iOS)
                showScanner = false
                tagTask?.cancel()
                #endif
            }
        #if os(macOS)
            .focusedSceneValue(\.workspaceDestination, $section)
            .onChange(of: windowActivity) { _, activity in
                if activity == .key {
                    Task {
                        await model.refreshSavedParameters()
                        if section == .library { await model.refresh() }
                    }
                }
            }
            .onChange(of: model.incomingCount) { _, count in
                guard count != nil, let filePanel, !filePanel.canChooseDirectories else { return }
                // Only URLs authorized by a completed Open panel belong to the outgoing batch.
                filePanel.cancel(nil)
                model.showNotice("收到接收请求，处理后可继续选择照片。")
            }
            .onChange(of: model.isReady) { _, connected in
                if !connected, let filePanel, !filePanel.canChooseDirectories { filePanel.cancel(nil) }
            }
            .onDisappear {
                filePanel?.cancel(nil)
                model.closeWindow()
            }
        #else
            .onChange(of: scenePhase) { _, phase in
                if phase == .background {
                    model.appDidEnterBackground()
                    nearbySearch = nil
                    tagTask?.cancel()
                } else if phase == .active && section == .library {
                    Task { await model.refresh() }
                }
            }
            .onChange(of: model.isReady) { _, ready in
                if !ready, let request = photoPicker {
                    interruptedPicker = photoDraft.isEmpty ? nil : request
                    photoPicker = nil
                }
            }
            .quickLookPreview($preview)
            .onDisappear { tagTask?.cancel() }
            .sheet(item: $photoPicker) { request in
                PhotoSelectionView(
                    assets: request.assets, selected: $photoDraft,
                    viewIncoming: model.incomingCount == nil ? nil : {
                        interruptedPicker = request
                        photoPicker = nil
                        openIncomingRequest()
                    }
                ) {
                    guard photoPicker?.id == request.id, model.canSend else { return false }
                    model.select(items: $0, source: IOSPhotoSource())
                    return true
                }
            }
            .sheet(isPresented: $showScanner) {
                NavigationStack {
                    PairingScanner { value in
                        guard showScanner, canStartJoining else { return }
                        showScanner = false
                        model.join(value)
                    } onError: { message in
                        guard showScanner, canStartJoining else { return }
                        showScanner = false
                        showsManualPairing = true
                        model.showNotice(message)
                    }
                    .navigationTitle("扫描配对码")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("关闭") { showScanner = false }
                        }
                        if model.incomingCount != nil {
                            ToolbarItem(placement: .primaryAction) {
                                Button("查看接收请求") {
                                    showScanner = false
                                    openIncomingRequest()
                                }
                            }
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
        let wide = UIDevice.current.userInterfaceIdiom == .pad
            && workspaceSize.width >= 840 && workspaceSize.width > workspaceSize.height
            && !typeSize.isAccessibilitySize
        HStack(spacing: 0) {
            if wide { MobileWorkspaceSidebar(selection: $section) }
            TabView(selection: $section) {
                ForEach(WorkspaceSection.allCases) { destination in
                    page(destination, compact: !wide)
                        .tabItem { Label(destination.title, systemImage: destination.symbol) }
                        .tag(destination)
                        .toolbar(wide ? .hidden : .automatic, for: .tabBar)
                }
            }
            // Keep the platform's bottom tabs in narrow iPad windows.
            .environment(\.horizontalSizeClass, .compact)
        }
        .background {
            Color.clear
                .onGeometryChange(for: CGSize.self, of: \.size) { workspaceSize = $0 }
                .ignoresSafeArea(.keyboard)
        }
        #endif
    }

    @ViewBuilder
    private func page(_ destination: WorkspaceSection, compact: Bool) -> some View {
        switch destination {
        case .guide:
            VStack(spacing: 0) {
                if model.incomingCount != nil {
                    incomingRequestButton
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .padding()
                }
                UserGuideView(session: guideSession)
            }
            .accessibilityIdentifier(destination.identifier)
        case .work:
            scrollingPage(destination, compact: compact) {
                #if os(macOS)
                WorkspaceSummary(model: model)
                #endif
                workspace(compact: compact)
                #if os(macOS)
                if !showsPairing || model.hasPendingPeer { notice }
                #else
                notice
                #endif
            }
        case .library:
            scrollingPage(destination, compact: compact) {
                library
                notice
            }
        case .settings:
            scrollingPage(destination, compact: compact) {
                #if os(macOS)
                WorkspaceSettingsView(model: model, chooseFolder: chooseFolder)
                #else
                WorkspaceSettingsView(model: model)
                #endif
            }
        }
    }

    private func scrollingPage<Content: View>(
        _ destination: WorkspaceSection, compact: Bool, @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    pageHeader(destination, compact: compact).id(destination)
                    content()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                #if os(macOS)
                .padding(.horizontal, compact ? 24 : 32)
                .padding(.top, 24)
                .padding(.bottom, 28)
                #else
                .padding(.horizontal, compact ? 18 : 24)
                .padding(.vertical, 16)
                #endif
            }
            .onChange(of: incomingNavigation) {
                if destination == .work { scroll.scrollTo(destination, anchor: .top) }
            }
            .onAppear {
                if destination == .work && model.incomingCount != nil {
                    scroll.scrollTo(destination, anchor: .top)
                }
            }
        }
        .id(destination)
        .background(BackupPalette.canvas)
        .accessibilityIdentifier(destination.identifier)
    }

    private func pageHeader(_ destination: WorkspaceSection, compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            #if os(iOS)
            if compact && heightClass != .compact {
                HStack(spacing: 7) {
                    MemolightMark(size: 22).accessibilityHidden(true)
                    Text("光影拾记").font(.subheadline.weight(.semibold))
                }
                .accessibilityElement(children: .combine)
            }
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
        if destination != .work, model.incomingCount != nil {
            incomingRequestButton
        } else if destination != .settings {
            connectionStatus
        }
    }

    private var incomingRequestButton: some View {
        Button("查看接收请求", action: openIncomingRequest).backupPrimaryAction()
    }

    private func openIncomingRequest() {
        section = .work
        incomingNavigation += 1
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
        let connected = model.peers.filter(\.isConnected)
        if model.hasPendingPeer {
            label = model.activeChannel.map { "等待确认配对 · \($0.title)" } ?? "等待确认配对"
            color = BackupPalette.warning
        } else if let waiting = model.invitationStatus {
            label = waiting
            color = BackupPalette.warning
        } else if model.isHostingInvitation {
            label = "正在创建邀请"
            color = BackupPalette.warning
        } else if model.isBusy {
            label = model.activeChannel.map { "正在连接 · \($0.title)" } ?? "正在连接"
            color = BackupPalette.warning
        } else if let first = connected.first {
            label = connected.count == 1 ? "设备已配对 · \(first.channel.title)" : "已配对 \(connected.count) 台设备"
            color = BackupPalette.success
        } else {
            label = "设备未配对"
            color = BackupPalette.muted
        }
        return HStack(spacing: 7) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(label).font(.subheadline.weight(.medium))
        }
        #if os(macOS)
        .fixedSize(horizontal: true, vertical: false)
        #else
        .fixedSize(horizontal: !typeSize.isAccessibilitySize, vertical: true)
        #endif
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

    private var showsPairing: Bool {
        !model.isReady || model.isPairingAdditionalDevice || model.hasPendingPeer
    }

    private func workspace(compact: Bool) -> some View {
        let showsIncoming = model.incomingCount != nil || model.isReceivingBatch
        return VStack(alignment: .leading, spacing: 14) {
            if showsIncoming { batch(incomingOnly: true) }
            if showsPairing { pairing(compact: compact) }
            if !model.peers.isEmpty {
                BackupDevicesView(model: model, showsPairing: showsPairing, openLibrary: { section = .library })
            }
            if model.isReady { batch(incomingOnly: false) }
        }
        .buttonBorderShape(.roundedRectangle(radius: 9))
        #if os(iOS)
        .controlSize(.large)
        #endif
    }

    private func pairing(compact: Bool) -> some View {
        #if os(macOS)
        BackupPairingView(
            model: model, makeNearbyPublication: makeNearbyPublication,
            showsManualEntry: $showsManualPairing, openNearby: { nearbySearch = NearbySearch() }
        )
        #else
        BackupPairingView(
            model: model, makeNearbyPublication: makeNearbyPublication, compact: compact,
            showsManualEntry: $showsManualPairing,
            openNearby: { nearbySearch = NearbySearch() },
            openScanner: { showScanner = true },
            readTag: { useTag(write: false) }, writeTag: { useTag(write: true) },
            tagAvailable: NearbyNFCTag.isAvailable, tagBusy: tagTask != nil
        )
        #endif
    }

    private func makeNearbyPublication() -> BackupModel.NearbyPublication {
        let nearbyPublisher = NearbyBluetoothPublisher()
        return .init(
            start: { [nearbyPublisher] host, bluetooth, unavailable in
                let endpoint = bluetooth ? await host.bluetoothEndpoint : nil
                do {
                    try await nearbyPublisher.start(
                        endpoint: endpoint, authorizeBridge: { await host.authorizeBluetoothBridge(from: $0) },
                        offer: { host.nearbyOffer(psm: $0) }
                    ) {
                        unavailable($0.message)
                    }
                } catch let error as NearbyBluetoothError {
                    throw BackupModel.NearbyPairingFailure(message: error.message)
                }
            },
            accepted: nearbyPublisher.stopAdvertising,
            cancel: nearbyPublisher.cancel
        )
    }

    private var canStartJoining: Bool {
        showsPairing && model.canStartPairing
    }

    private func nearbyDevices(for search: NearbySearch) -> some View {
        let nearbyScanner = search.scanner
        return NavigationStack {
            List {
                if model.incomingCount != nil {
                    Button("查看接收请求") {
                        nearbySearch = nil
                        openIncomingRequest()
                    }
                }
                if let failure = nearbyScanner.failure {
                    Text(failure.localizedDescription)
                    Button("重新查找") { nearbyScanner.start() }
                } else if nearbyScanner.devices.isEmpty {
                    ProgressView("正在查找附近设备…")
                    Text("在另一台设备上开启附近配对或蓝牙配对。")
                }
                ForEach(nearbyScanner.devices) { device in
                    let channel = device.hint.isBluetooth ? PairingChannel.bluetooth : .localNetwork
                    Button("设备 \(device.hint.displayID) · \(channel.title)") { chooseNearby(device.id, from: search) }
                }
                if nearbyScanner.status == .idle && !nearbyScanner.devices.isEmpty {
                    Button("重新查找") { nearbyScanner.start() }
                }
            }
            .navigationTitle("查找附近设备")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #else
            .frame(minWidth: 420, minHeight: 320)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { nearbySearch = nil }
                }
            }
            .task { nearbyScanner.start() }
        }
    }

    private func chooseNearby(_ id: UUID, from search: NearbySearch) {
        guard canStartJoining, nearbySearch === search else { return }
        let scanner = search.scanner
        search.isJoining = true
        model.joinNearby(release: scanner.cancel) {
            do {
                let offer = try await scanner.select(id)
                if let psm = offer.bluetoothPSM {
                    let endpoint = try await scanner.openL2CAP(psm)
                    let session = try await LANSession.connect(nearby: offer, loopback: endpoint)
                    return (session, .bluetooth)
                }
                scanner.cancel()
                let session = try await LANSession.connect(nearby: offer)
                return (session, .localNetwork)
            } catch let error as NearbyBluetoothError {
                throw BackupModel.NearbyPairingFailure(message: error.message)
            }
        }
        nearbySearch = nil
    }

    #if os(iOS)
    private func useTag(write: Bool) {
        guard tagTask == nil, canStartJoining else { return }
        tagTask = Task {
            defer { tagTask = nil }
            do {
                if write {
                    try await nearbyTag.write()
                    model.showNotice("NFC 标签已准备好。用手机读取它即可进入附近配对。")
                } else {
                    try await nearbyTag.read()
                    if !Task.isCancelled && canStartJoining { nearbySearch = NearbySearch() }
                }
            } catch is CancellationError {
                // Dismissing the system sheet returns to the pairing page.
            } catch {
                model.showNotice((error as? LocalizedError)?.errorDescription ?? "无法读写 NFC 标签，请重试。")
            }
        }
    }
    #endif

    private func batch(incomingOnly: Bool) -> some View {
        #if os(macOS)
        BackupBatchView(model: model, choosePhotos: choosePhotos, incomingOnly: incomingOnly,
                        selectedFiles: selectedFiles, chooseFolder: chooseFolder)
        #else
        BackupBatchView(model: model, choosePhotos: choosePhotos, incomingOnly: incomingOnly)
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
            if let location = files.first { Task { await model.useBackupFolder(location) } }
        }
    }

    private func presentPanel(choosingFolder: Bool, selection: @escaping ([URL]) -> Void) {
        guard filePanel == nil, let window = NSApp.keyWindow else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = choosingFolder
        panel.canCreateDirectories = choosingFolder
        panel.canChooseFiles = !choosingFolder
        panel.allowsMultipleSelection = !choosingFolder
        if !choosingFolder { panel.allowedContentTypes = [.jpeg, .heic, .png] }
        filePanel = panel
        panel.beginSheetModal(for: window) { response in
            filePanel = nil
            if response == .OK { selection(panel.urls) }
        }
    }
    #endif
}
