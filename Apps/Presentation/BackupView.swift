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
    @State private var expiryNavigation: UUID?
    @State private var visibleRequestID: UUID?
    private enum ScrollTarget { case incoming }
    #if os(macOS)
    @Environment(\.controlActiveState) private var windowActivity
    @State private var filePanel: NSOpenPanel?
    #else
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.verticalSizeClass) private var heightClass
    @State private var workspaceSize = CGSize.zero
    private struct ScanRequest: Identifiable { let id = UUID() }
    @State private var scannerRequest: ScanRequest?
    @State private var nearbyTag = NearbyNFCTag()
    @State private var tagTask: Task<Void, Never>?
    @State private var tagFeedback: String?
    @State private var photoPicker: PhotoPickerRequest?
    @State private var photoDraft = IndexSet()
    @State private var accessRefresh: Task<Void, Never>?
    @State private var interruptedPicker: PhotoPickerRequest?
    @State private var isOpeningPicker = false
    @State private var photoAccessDenied = false
    @State private var preview: URL?

    private struct PhotoPickerRequest: Identifiable {
        let id = UUID()
        let assets: PHFetchResult<PHAsset>
        let limited: Bool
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
            .alert("核对上次选片", isPresented: .constant(model.sendReview != nil), presenting: model.sendReview) { review in
                Button("取消", role: .cancel) { model.sendReview = nil }
                Button("确认发送") { model.confirmSend(review) }
            } message: { review in
                Text("上次有照片未能读取。请确认选片未变，或重新选择照片。共 \(review.selection.items.count) 张。")
            }
            .task(id: model.pendingRequestID) {
                guard let deadline = model.incomingDeadline, let count = model.incomingCount else { return }
                AccessibilityNotification.Announcement("\(model.incomingPeerLabel ?? "对方设备") 请求发送 \(count) 张照片，请查看接收请求。").post()
                do {
                    try await Task.sleep(until: deadline.advanced(by: .seconds(-15)), clock: .continuous)
                    try Task.checkCancellation()
                    AccessibilityNotification.Announcement("接收确认还剩 15 秒。").post()
                } catch {}
            }
            .onChange(of: model.expiredReviewPeerID) { _, peerID in
                guard peerID != nil, let peer = model.expiredReviewPeer else { return }
                AccessibilityNotification.Announcement("\(peer.name) 的接收请求已超时。请重新配对。").post()
            }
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
                scannerRequest = nil
                tagTask?.cancel()
                tagFeedback = nil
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
                    scannerRequest = nil
                    nearbySearch = nil
                    tagTask?.cancel()
                } else if phase == .active {
                    if section == .library { Task { await model.refresh() } }
                    if photoAccessDenied || photoPicker != nil { refreshPhotoAccess() }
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
                    assets: request.assets, selected: $photoDraft, limited: request.limited, model: model,
                    viewIncoming: {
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
            .sheet(item: $scannerRequest) { request in
                NavigationStack {
                    PairingScanner { value in
                        guard scannerRequest?.id == request.id else { return }
                        scannerRequest = nil
                        guard canStartJoining else { return }
                        model.join(value)
                    } onError: { message in
                        guard scannerRequest?.id == request.id else { return }
                        scannerRequest = nil
                        guard canStartJoining else { return }
                        showsManualPairing = true
                        model.showNotice(message)
                    }
                    .navigationTitle("扫描配对码")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("取消") { scannerRequest = nil }
                        }
                        ToolbarItem(placement: .bottomBar) {
                            Button("使用配对码连接") {
                                scannerRequest = nil
                                showsManualPairing = true
                            }
                        }
                    }
                    .safeAreaInset(edge: .top) {
                        IncomingRequestBanner(model: model) {
                            scannerRequest = nil
                            openIncomingRequest()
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
                IncomingRequestBanner(model: model, action: openIncomingRequest)
                UserGuideView(session: guideSession)
            }
            .accessibilityIdentifier(destination.identifier)
        case .work:
            scrollingPage(destination, compact: compact) {
                #if os(macOS)
                WorkspaceSummary(model: model)
                #endif
                workspace(compact: compact)
                if !showsPairing || model.hasPendingPeer { notice }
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
            .scrollBounceBehavior(.always, axes: .vertical)
            .safeAreaInset(edge: .top, spacing: 0) {
                if destination != .work || visibleRequestID != model.pendingRequestID || model.pendingRequestID == nil {
                    IncomingRequestBanner(model: model, action: openIncomingRequest)
                }
            }
            .onChange(of: incomingNavigation, initial: true) {
                guard destination == .work else { return }
                if model.reviewedRequestID != nil {
                    scroll.scrollTo(ScrollTarget.incoming, anchor: .top)
                } else if let id = expiryNavigation, id == model.expiredReviewPeerID {
                    scroll.scrollTo(id, anchor: .top)
                    model.dismissReviewExpiry()
                }
                expiryNavigation = nil
            }
        }
        .id(destination)
        .background(BackupPalette.canvas)
        .accessibilityIdentifier(destination.identifier)
    }

    private func pageHeader(_ destination: WorkspaceSection, compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            #if os(iOS)
            if compact && heightClass != .compact && !typeSize.isAccessibilitySize {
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
        if destination != .settings && (destination != .work || model.joiningChannel == nil) {
            connectionStatus
        }
    }

    private func openIncomingRequest() {
        expiryNavigation = model.incomingCount == nil ? model.expiredReviewPeerID : nil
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
            label = model.activeChannelTitle.map { "等待确认配对 · \($0)" } ?? "等待确认配对"
            color = BackupPalette.warning
        } else if let waiting = model.invitationStatus {
            label = waiting
            color = BackupPalette.warning
        } else if model.isHostingInvitation {
            label = "正在创建邀请"
            color = BackupPalette.warning
        } else if model.isBusy {
            label = model.activeChannelTitle.map { "正在连接 · \($0)" } ?? "正在连接"
            color = BackupPalette.warning
        } else if let first = connected.first {
            label = connected.count == 1 ? "设备已配对 · \(first.channelTitle)" : "已配对 \(connected.count) 台设备"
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
        model.peers.isEmpty || model.isPairingAdditionalDevice || model.hasPendingPeer
    }

    private func workspace(compact: Bool) -> some View {
        let requestID = model.reviewedRequestID
        let showsIncoming = requestID != nil || (model.pendingRequestID == nil && model.isReceivingBatch)
        return VStack(alignment: .leading, spacing: 14) {
            if showsIncoming {
                batch(incomingOnly: true)
                    .id(ScrollTarget.incoming)
                    .onGeometryChange(for: UUID?.self) { geometry in
                        let frame = geometry.frame(in: .scrollView)
                        let viewport = geometry.bounds(of: .scrollView)?.height ?? 0
                        return frame.maxY >= 80 && frame.minY < viewport * 0.55 ? requestID : nil
                    } action: { visibleRequestID = $0 }
                    .onDisappear { visibleRequestID = nil }
            }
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
            model: model, makeNearbyPublication: makeNearbyPublication, openIncomingRequest: openIncomingRequest,
            showsManualEntry: $showsManualPairing, openNearby: { nearbySearch = NearbySearch() }
        )
        #else
        BackupPairingView(
            model: model, makeNearbyPublication: makeNearbyPublication, compact: compact,
            showsManualEntry: $showsManualPairing,
            openNearby: { nearbySearch = NearbySearch() },
            openScanner: { scannerRequest = ScanRequest() },
            readTag: { useTag(write: false) }, writeTag: { useTag(write: true) },
            tagAvailable: NearbyNFCTag.isAvailable, tagBusy: tagTask != nil,
            tagFeedback: tagFeedback, cancelTag: { tagTask?.cancel() }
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
                if let failure = nearbyScanner.failure {
                    Text(failure.localizedDescription)
                    Button("重新查找") { nearbyScanner.start() }
                } else if nearbyScanner.devices.isEmpty {
                    ProgressView("正在查找附近设备…")
                    Text("请在另一台设备的「邀请对方」中点「开启附近配对」或「开始蓝牙配对」。")
                }
                ForEach(nearbyScanner.devices) { device in
                    let channel = device.hint.isBluetooth ? PairingChannel.bluetooth : .localNetwork
                    Button("设备 \(device.hint.displayID) · \(channel.title)") { chooseNearby(device.id, channel: channel, from: search) }
                }
                if nearbyScanner.status == .idle && !nearbyScanner.devices.isEmpty {
                    Button("重新查找") { nearbyScanner.start() }
                }
            }
            .safeAreaInset(edge: .top) {
                IncomingRequestBanner(model: model) {
                    nearbySearch = nil
                    openIncomingRequest()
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

    private func chooseNearby(_ id: UUID, channel: PairingChannel, from search: NearbySearch) {
        guard canStartJoining, nearbySearch === search else { return }
        let scanner = search.scanner
        search.isJoining = true
        model.joinNearby(channel: channel, release: scanner.cancel) {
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
        tagFeedback = nil
        tagTask = Task {
            defer { tagTask = nil }
            do {
                if write {
                    try await nearbyTag.write()
                    tagFeedback = "NFC 标签已准备好。用手机读取它即可进入附近配对。"
                } else {
                    try await nearbyTag.read()
                    if !Task.isCancelled && canStartJoining { nearbySearch = NearbySearch() }
                }
            } catch is CancellationError {
                // Dismissing the system sheet returns to the pairing page.
            } catch {
                if !Task.isCancelled {
                    tagFeedback = (error as? LocalizedError)?.errorDescription ?? "无法读写 NFC 标签，请重试。"
                }
            }
        }
    }
    #endif

    private func batch(incomingOnly: Bool) -> some View {
        #if os(macOS)
        BackupBatchView(model: model, choosePhotos: choosePhotos, incomingOnly: incomingOnly,
                        chooseFolder: chooseFolder)
        #else
        BackupBatchView(model: model, choosePhotos: choosePhotos, incomingOnly: incomingOnly, photoAccessDenied: photoAccessDenied)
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
            let source = FilePhotoSource(files: files)
            model.select(items: source.itemIDs, source: source, files: files)
        }
        #else
        guard !isOpeningPicker else { return }
        isOpeningPicker = true
        Task {
            defer { isOpeningPicker = false }
            let authorization = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            guard model.canSend else { return }
            photoAccessDenied = authorization != .authorized && authorization != .limited
            guard !photoAccessDenied else { return }
            if let interruptedPicker {
                let refreshed = await IOSPhotoSource.refresh(interruptedPicker.assets, selection: photoDraft)
                guard model.canSend else { return }
                self.interruptedPicker = nil
                photoDraft = refreshed.selection
                photoPicker = PhotoPickerRequest(assets: refreshed.assets, limited: authorization == .limited)
            } else {
                let assets = await IOSPhotoSource.selectableAssets()
                guard model.canSend else { return }
                photoDraft.removeAll()
                photoPicker = PhotoPickerRequest(assets: assets, limited: authorization == .limited)
            }
        }
        #endif
    }

    #if os(iOS)
    private func refreshPhotoAccess() {
        accessRefresh?.cancel()
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        photoAccessDenied = status != .authorized && status != .limited
        guard !photoAccessDenied else {
            photoPicker = nil
            return
        }
        guard let request = photoPicker, request.limited || status == .limited else { return }
        accessRefresh = Task {
            let assets = await IOSPhotoSource.selectableAssets()
            while !Task.isCancelled, photoPicker?.id == request.id {
                let selected = photoDraft
                let mapped = await IOSPhotoSource.remap(selected, from: request.assets, to: assets)
                guard !Task.isCancelled, photoPicker?.id == request.id else { return }
                if photoDraft != selected { continue }
                photoDraft = mapped
                photoPicker = PhotoPickerRequest(assets: assets, limited: status == .limited)
                return
            }
        }
    }
    #endif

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
