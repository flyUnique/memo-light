import SwiftUI
#if os(macOS)
import AppKit

/// Both faces share the taller natural height at the current window width and text size.
private struct PairingCardLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let natural = ProposedViewSize(width: proposal.width, height: nil)
        return subviews.reduce(.zero) { size, view in
            let measured = view.sizeThatFits(natural)
            return CGSize(width: max(size.width, measured.width), height: max(size.height, measured.height))
        }
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for view in subviews {
            view.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
        }
    }
}

private extension View {
    func pairingFace(visible: Bool) -> some View {
        opacity(visible ? 1 : 0)
            .disabled(!visible)
            .allowsHitTesting(visible)
            .accessibilityHidden(!visible)
    }
}
#else
import UIKit
import UniformTypeIdentifiers
#endif

struct BackupPairingView: View {
    @Bindable var model: BackupModel
    let makeNearbyPublication: () -> BackupModel.NearbyPublication
    @State private var copiedAt: Date?
    @State private var renderedCode: PairingCodeImage.Rendered?
    #if os(macOS)
    @State private var copyFailed = false
    let openIncomingRequest: () -> Void
    #else
    let compact: Bool
    #endif
    @Binding var showsManualEntry: Bool
    let openNearby: () -> Void
    #if os(iOS)
    let openScanner: () -> Void
    let readTag: () -> Void
    let writeTag: () -> Void
    let tagAvailable: Bool
    let tagBusy: Bool
    let tagFeedback: String?
    let cancelTag: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .subheadline) private var pairingIconWidth: CGFloat = 22
    @State private var showsCreator = false
    #endif
    @FocusState private var editingCode: Bool

    @State private var useMiniProgram = false

    private var displayedPayload: String? {
        if useMiniProgram, let code = model.miniProgramPayload { return code }
        return model.invitationPayload
    }

    var body: some View {
        pairingStage
            #if os(macOS)
            .sheet(isPresented: $showsManualEntry) { macManualPairing }
            .onChange(of: model.hasPendingPeer) { _, pending in
                if pending { showsManualEntry = false }
            }
            #endif
            .task(id: copiedAt) {
                guard copiedAt != nil else { return }
                try? await Task.sleep(for: .seconds(2))
                if !Task.isCancelled { copiedAt = nil }
            }
            .onChange(of: model.invitationPayload) { useMiniProgram = false }
            .onChange(of: displayedPayload) {
                copiedAt = nil
                #if os(macOS)
                copyFailed = false
                #endif
            }
            .task(id: displayedPayload) {
                guard let payload = displayedPayload else {
                    renderedCode = nil
                    return
                }
                let result = await PairingCodeImage.render(payload)
                if !Task.isCancelled { renderedCode = result }
            }
    }

    @ViewBuilder private var pairingStage: some View {
        if model.hasPendingPeer {
            approval
        } else {
            #if os(macOS)
            macPairing
            #else
            if model.joiningChannel != nil || model.joinIssue != nil {
                joinStatus.backupPanel()
            } else if showsCreator || model.isHostingInvitation {
                phoneCreator
            } else {
                phonePairing
            }
            #endif
        }
    }

    private var additionalPairingTitle: String? {
        if let name = model.reconnectingPeerName { return "重新配对 \(name)" }
        if !model.isReady && !model.peers.isEmpty { return "连接其他设备" }
        return model.isPairingAdditionalDevice ? "添加设备" : nil
    }

    private var replacementInstructions: String? {
        model.reconnectingPeerName.map { "请和原来的「\($0)」配对。确认后沿用该行的选片和结果，不会自动发送。" }
    }

    private func roleTitle(_ role: String) -> String {
        additionalPairingTitle.map { "\($0) · \(role)" } ?? role
    }

    private var joinStatus: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let channel = model.joiningChannel {
                ProgressView("正在连接 · \(channel.title)")
                Button("取消连接", action: model.cancelPairing).buttonStyle(.bordered)
                    .keyboardShortcut(.cancelAction)
            } else if let issue = model.joinIssue {
                BackupStageTitle("无法连接设备", icon: "exclamationmark.circle", detail: issue.message)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { recoveryActions(issue.recovery) }
                    VStack(alignment: .leading, spacing: 8) { recoveryActions(issue.recovery) }
                }
                .buttonStyle(.bordered)
            }
        }
    }

    @ViewBuilder private func recoveryActions(_ recovery: BackupModel.JoinRecovery) -> some View {
        switch recovery {
        case .retry:
            Button("重试连接", action: connectUsingCode).backupPrimaryAction().disabled(!canConnect)
        case .replaceCode:
            Button("换个配对码") {
                model.resetJoinForm()
                showsManualEntry = true
            }
            .backupPrimaryAction()
        case .searchNearby:
            Button("重新查找") {
                model.resetJoinForm()
                openNearby()
            }
            .backupPrimaryAction()
            .disabled(!model.canStartPairing)
        }
        Button("返回连接设备", action: model.resetJoinForm)
    }

    #if os(macOS)
    private var macPairing: some View {
        let waiting = model.invitation != nil
        let instructions: String
        if let guidance = model.pairingGuidance {
            instructions = "\(guidance)请在侧栏「设置」（齿轮图标）中保存连接参数。"
        } else if let replacementInstructions {
            instructions = replacementInstructions
        } else {
            instructions = switch model.selectedChannel {
            case .localNetwork: "加入同一 Wi-Fi 后，用客户端或微信小程序扫码。Apple 设备也可通过附近 Wi-Fi 直连。"
            case .tailscale: "两台设备连接同一 Tailscale 网络后，在另一台设备上扫描或粘贴配对码。"
            case .relay: "通过中继服务器连接两台设备。在另一台设备上扫描或粘贴配对码。"
            case .bluetooth: "开启两端蓝牙并让设备靠近。在另一台设备上查找附近设备后，在两端核对校验码。"
            }
        }
        return VStack(alignment: .leading, spacing: 14) {
            PairingCardLayout {
                MemolightHero(
                    title: roleTitle("邀请对方"),
                    detail: model.notice ?? instructions,
                    fillsAvailableHeight: true
                ) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) { startActions }
                        VStack(alignment: .leading, spacing: 8) { startActions }
                    }
                }
                .pairingFace(visible: !waiting)

                invitationPanel
                    .pairingFace(visible: waiting && !model.publishesNearby)

                nearbyWaiting
                    .frame(maxHeight: .infinity)
                    .backupPanel()
                    .pairingFace(visible: waiting && model.publishesNearby)
            }
            if (model.joiningChannel != nil || model.joinIssue != nil) && !showsManualEntry {
                joinStatus.backupPanel()
            } else {
                joinPairingPanel
            }
        }
    }

    @ViewBuilder private var startActions: some View {
        if model.selectedChannel == .bluetooth {
            Button { model.startPairing(nearby: makeNearbyPublication()) } label: {
                Label("开始蓝牙配对", systemImage: "antenna.radiowaves.left.and.right")
            }
            .disabled(!model.canStartPairing)
        } else {
            Button { model.startPairing() } label: {
                Label("生成配对码", systemImage: "qrcode")
            }
            .disabled(!model.canStartPairing || model.pairingGuidance != nil)
            if model.selectedChannel == .localNetwork {
                Button("开启附近配对") { model.startPairing(nearby: makeNearbyPublication()) }
                    .heroSecondaryAction()
                    .disabled(!model.canStartPairing)
                Button("开启网页传输") { model.startWebPairing() }
                    .heroSecondaryAction()
                    .disabled(!model.canStartPairing)
                    .accessibilityIdentifier("startWebTransfer")
                    .help("生成临时链接，让同一局域网中的设备通过浏览器收发照片。")
            }
        }
        Button("取消配对", action: model.cancelPairing)
            .heroSecondaryAction()
            .pairingFace(visible: model.joiningChannel == nil && (model.isPairingAdditionalDevice || model.isBusy))
    }

    private var joinPairingPanel: some View {
        let title = BackupStageTitle("加入对方", icon: "link")
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                title.fixedSize()
                Spacer(minLength: 0)
                HStack(spacing: 8) { joinActions }.fixedSize()
            }
            VStack(alignment: .leading, spacing: 10) {
                title
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { joinActions }
                    VStack(alignment: .leading, spacing: 8) { joinActions }
                }
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
        .disabled(!model.canStartPairing)
        .backupPanel()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("joinPairingPanel")
    }

    @ViewBuilder private var joinActions: some View {
        Button {
            showsManualEntry = true
        } label: {
            Label("使用配对码连接", systemImage: "keyboard")
        }
        Button(action: openNearby) {
            Label("查找附近设备", systemImage: "antenna.radiowaves.left.and.right")
        }
    }

    private var macManualPairing: some View {
        VStack(alignment: .leading, spacing: 14) {
            BackupStageTitle("使用配对码连接", icon: "keyboard", detail: "粘贴另一台设备发出的配对码。")
            if model.joiningChannel != nil {
                joinStatus
            } else {
                if let issue = model.joinIssue {
                    Text(issue.message).foregroundStyle(BackupPalette.warning)
                }
                manualCodeForm
            }
            if model.incomingCount != nil || model.expiredReviewPeerID != nil {
                IncomingRequestBanner(model: model) {
                    if model.isBusy { model.cancelPairing() }
                    showsManualEntry = false
                    openIncomingRequest()
                }
            }
            if !model.isBusy {
                Button("关闭") {
                    model.resetJoinForm()
                    showsManualEntry = false
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
        .frame(width: 408)
        .interactiveDismissDisabled(model.isBusy)
        .task { editingCode = true }
    }

    private var invitationPanel: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 26) {
                invitationControls
                    .frame(minWidth: 280, idealWidth: 320, maxWidth: .infinity, alignment: .leading)
                ticket
            }
            VStack(alignment: .leading, spacing: 18) {
                invitationControls
                ticket.frame(maxWidth: .infinity)
            }
        }
        .frame(maxHeight: .infinity)
        .backupPanel()
    }

    // Reserve the larger set of instructions, but share the QR image and its live countdown.
    private var invitationControls: some View {
        let web = model.webFingerprint != nil
        return ZStack(alignment: .leading) {
            invitationControls(web: false).pairingFace(visible: !web)
            if model.selectedChannel == .localNetwork {
                invitationControls(web: true).pairingFace(visible: web)
            }
        }
    }

    private func invitationControls(web: Bool) -> some View {
        let title = (model.activeChannel ?? model.selectedChannel) == .localNetwork ? "等待扫码" : "等待连接"
        return BackupStageTitle(
            web ? "等待浏览器连接" : title, icon: web ? "globe" : "qrcode.viewfinder",
            detail: web ? "仅限同一局域网。用相机扫码或分享链接，供一台设备在浏览器中打开。"
                        : useMiniProgram ? "在微信小程序「光影拾记」中扫码，然后在两台设备上确认配对。"
                        : "在另一台设备上扫描或粘贴配对码，然后在两台设备上确认配对。"
        ) {
            if web {
                Text("设备 \(model.invitation?.nearbyDisplayID ?? "000000") · 局域网 · 网页")
                    .font(.subheadline.monospacedDigit().weight(.semibold))
                certificateFingerprint
            } else if model.miniProgramPayload != nil {
                Picker("扫码方式", selection: $useMiniProgram) {
                    Text("客户端").tag(false)
                    Text("微信小程序").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 252)
                .padding(.top, 6)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { invitationActions(web: web) }
                VStack(alignment: .leading, spacing: 8) { invitationActions(web: web) }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .padding(.top, 11)
            if let feedback = invitationFeedback {
                Text(feedback)
                    .font(.callout)
                    .foregroundStyle(BackupPalette.warning)
            }
        }
    }

    private var certificateFingerprint: some View {
        // Keep the web face's natural height stable even before a link has been created.
        let fingerprint = model.webFingerprint ?? "00000000 00000000 00000000 00000000 00000000 00000000 00000000 00000000"
        return VStack(alignment: .leading, spacing: 4) {
            Text("连接前请核对浏览器证书详情中的 SHA-256 指纹。无法核对或不一致时，请取消配对。")
                .font(.callout).foregroundStyle(BackupPalette.muted)
            Text(verbatim: fingerprint)
                .font(.system(.callout, design: .monospaced).weight(.medium))
                .textSelection(.enabled)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var invitationFeedback: String? {
        guard model.invitation != nil else { return nil }
        return copyFailed ? "复制失败，请重试或扫码。" : model.notice
    }

    @ViewBuilder private func invitationActions(web: Bool) -> some View {
        let title = web ? "复制链接" : "复制配对码"
        Button(action: copyInvitation) {
            ZStack {
                Label(title, systemImage: "doc.on.doc")
                    .opacity(copiedAt == nil ? 1 : 0)
                if copiedAt != nil {
                    Label("已复制", systemImage: "checkmark")
                }
            }
            .labelStyle(.titleAndIcon)
            .font(.body.weight(.semibold))
            .foregroundStyle(.white)
            .frame(minHeight: 20)
        }
        .tint(BackupPalette.actionFill)
        .accessibilityIdentifier(web ? "copyWebLink" : "copyPairingCode")
        .accessibilityLabel(copiedAt == nil ? title : "已复制")
        .help(web ? "只把一次性链接发给要连接的设备。" : "复制后，可在另一台设备上打开「使用配对码连接」并粘贴。")

        Button(action: model.cancelPairing) {
            Text("取消配对")
                .font(.body.weight(.medium))
                .foregroundStyle(BackupPalette.ink)
                .frame(minHeight: 20)
        }
        .tint(BackupPalette.canvas)
        .overlay {
            RoundedRectangle(cornerRadius: 9).strokeBorder(BackupPalette.line)
                .allowsHitTesting(false)
        }
    }

    #else
    private var phonePairing: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 0) {
                MemolightHero(
                    title: roleTitle("加入对方"),
                    detail: replacementInstructions ?? "配对后双方都能发送照片。",
                    prefersHorizontalArt: !compact
                ) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) { scanActions }
                        VStack(alignment: .leading, spacing: 8) { scanActions }
                    }
                }
                pairingAlternatives
                    .padding(.horizontal, 22)
                    .padding(.vertical, 12)
            }
            .background(BackupPalette.surface, in: RoundedRectangle(cornerRadius: 20))
            .overlay { RoundedRectangle(cornerRadius: 20).strokeBorder(BackupPalette.line, lineWidth: 0.75).allowsHitTesting(false) }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { creatorEntry }.fixedSize()
                VStack(alignment: .leading, spacing: 12) { creatorEntry }
            }
            .backupPanel()
        }
    }

    @ViewBuilder private var creatorEntry: some View {
        BackupStageTitle("邀请对方", icon: "qrcode")
        Button("创建配对邀请") {
            editingCode = false
            showsCreator = true
        }
        .buttonStyle(.bordered)
        .disabled(!model.canStartPairing || tagBusy)
    }

    @ViewBuilder private var scanActions: some View {
        Button {
            editingCode = false
            openScanner()
        } label: {
            if typeSize.isAccessibilitySize {
                Text("扫描配对码")
            } else {
                Label("扫描配对码", systemImage: "qrcode.viewfinder")
            }
        }
        .disabled(!model.canStartPairing || tagBusy)
        if model.isPairingAdditionalDevice {
            Button("取消配对", action: model.cancelPairing).heroSecondaryAction()
        }
    }

    private var pairingAlternatives: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let message = model.notice {
                Text(message).font(.callout).foregroundStyle(BackupPalette.warning)
            }
            manualPairing.disabled(tagBusy || !model.canStartPairing)
            Divider()
            Button(action: openNearby) {
                pairingRow("查找附近设备", icon: "antenna.radiowaves.left.and.right", accessory: "chevron.forward")
            }
            .disabled(tagBusy || !model.canStartPairing)
            if tagAvailable {
                Divider()
                if tagBusy {
                    ProgressView("等待 NFC 标签…")
                    Button("取消", action: cancelTag).buttonStyle(.bordered)
                } else {
                    Menu {
                        Button("读取 NFC 标签", action: readTag)
                        Button("写入 NFC 标签", action: writeTag)
                    } label: {
                        pairingRow("NFC 标签", icon: "wave.3.right", accessory: "ellipsis")
                    }
                    .disabled(!model.canStartPairing)
                    if let tagFeedback { Text(tagFeedback).font(.callout) }
                }
            }
        }
        .buttonStyle(.plain)
    }

    private var manualPairing: some View {
        DisclosureGroup(isExpanded: $showsManualEntry) {
            manualCodeForm.padding(.vertical, 8)
        } label: {
            pairingRow("使用配对码连接", icon: "keyboard")
        }
    }

    private func pairingRow(_ title: String, icon: String, accessory: String? = nil) -> some View {
        HStack(spacing: 10) {
            Label {
                Text(title).multilineTextAlignment(.leading)
            } icon: {
                Image(systemName: icon).frame(width: pairingIconWidth)
            }
            .font(.subheadline.weight(.medium))
            Spacer(minLength: 0)
            if let accessory {
                Image(systemName: accessory)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(BackupPalette.muted)
                    .accessibilityHidden(true)
            }
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }

    private var phoneCreator: some View {
        VStack(alignment: .leading, spacing: 14) {
            if model.invitation != nil {
                if model.publishesNearby {
                    nearbyWaiting.backupPanel()
                } else {
                    phoneTicket
                }
            } else if model.isHostingInvitation {
                VStack(alignment: .leading, spacing: 12) {
                    ProgressView("正在创建邀请…")
                    Button("取消配对", action: model.cancelPairing).buttonStyle(.bordered)
                }
                .backupPanel()
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { phoneCreatorNavigation }
                    VStack(alignment: .leading, spacing: 8) { phoneCreatorNavigation }
                }

                VStack(alignment: .leading, spacing: 12) {
                    BackupStageTitle("邀请对方", icon: "qrcode", detail: phoneCreatorInstructions)
                    if let message = model.notice {
                        Text(message).font(.callout).foregroundStyle(BackupPalette.warning)
                    }
                    Picker("接入渠道", selection: Binding(get: { model.selectedChannel }, set: model.selectChannel)) {
                        ForEach(PairingChannel.allCases, id: \.self) { channel in
                            Text(channel.title).tag(channel)
                        }
                    }
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("accessChannel")

                    if let guidance = model.pairingGuidance {
                        Text("\(guidance)请在「设置」中保存连接参数。")
                            .font(.callout).foregroundStyle(BackupPalette.warning)
                    }

                    if model.selectedChannel == .bluetooth {
                        Button("开始蓝牙配对") { model.startPairing(nearby: makeNearbyPublication()) }
                            .backupPrimaryAction()
                            .disabled(!model.canStartPairing)
                    } else {
                        Button("生成配对码") { model.startPairing() }
                            .backupPrimaryAction()
                            .disabled(!model.canStartPairing || model.pairingGuidance != nil)
                        if model.selectedChannel == .localNetwork {
                            Button("开启附近配对") { model.startPairing(nearby: makeNearbyPublication()) }
                                .buttonStyle(.bordered)
                                .disabled(!model.canStartPairing)
                        }
                    }
                }
                .backupPanel()
            }
        }
    }

    @ViewBuilder private var phoneCreatorNavigation: some View {
        Button {
            showsCreator = false
        } label: {
            Label("返回连接设备", systemImage: "chevron.left")
        }
        .buttonStyle(.bordered)
        if model.isPairingAdditionalDevice {
            Button("取消配对", action: model.cancelPairing).buttonStyle(.bordered)
        }
    }

    private var phoneTicket: some View {
        let layout = compact ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
                             : AnyLayout(HStackLayout(alignment: .top, spacing: 14))
        return layout {
            VStack(alignment: .leading, spacing: 14) {
                BackupStageTitle(model.invitationStatus ?? "等待连接", icon: "qrcode.viewfinder",
                                 detail: "在另一台设备上扫描或粘贴配对码，然后在两端确认配对。")
                if compact { ticket.frame(maxWidth: .infinity) }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { phoneTicketActions }
                    VStack(alignment: .leading, spacing: 8) { phoneTicketActions }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if !compact { ticket.frame(maxWidth: .infinity) }
        }
        .backupPanel()
    }

    private var phoneCreatorInstructions: String {
        switch model.selectedChannel {
        case .localNetwork: "两台设备可加入同一 Wi-Fi，Apple 设备也可直连。附近配对使用蓝牙发现，通过局域网传输。"
        case .tailscale: "两台设备需加入同一 Tailscale 网络。"
        case .relay: "两台设备通过配置的公网中继连接。"
        case .bluetooth: "开启两台设备的蓝牙并让它们靠近。"
        }
    }

    @ViewBuilder private var phoneTicketActions: some View {
        Button(action: copyInvitation) {
            ZStack {
                Label("复制配对码", systemImage: "doc.on.doc").opacity(copiedAt == nil ? 1 : 0)
                if copiedAt != nil { Label("已复制", systemImage: "checkmark") }
            }
        }
        .backupPrimaryAction()
        .accessibilityLabel(copiedAt == nil ? "复制配对码" : "已复制")
        .accessibilityIdentifier("copyPairingCode")
        Button("取消配对", action: model.cancelPairing).buttonStyle(.bordered)
    }

    #endif

    private var manualCodeForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField(
                "配对码", text: $model.pairingCode,
                prompt: Text("粘贴配对码").foregroundStyle(BackupPalette.muted)
            )
            .textFieldStyle(.roundedBorder)
            .autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            .submitLabel(.go)
            #endif
            .focused($editingCode)
            .onSubmit { connectUsingCode() }
            .disabled(model.isBusy)
            .accessibilityIdentifier("pairingCode")
            Button(model.joinIssue?.recovery == .retry ? "重试连接" : "连接设备", action: connectUsingCode)
                .backupPrimaryAction()
                .disabled(!canConnect)
        }
    }

    private var canConnect: Bool {
        model.canStartPairing && !model.pairingCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func connectUsingCode() {
        guard canConnect else { return }
        editingCode = false
        model.join(model.pairingCode)
    }

    private var nearbyWaiting: some View {
        let invitationID = model.invitation?.nearbyDisplayID ?? "000000"
        let channel = model.activeChannel ?? model.selectedChannel
        return BackupStageTitle(
            "等待附近设备", icon: "antenna.radiowaves.left.and.right",
            detail: "请在另一台设备点「查找附近设备」，选择设备 \(invitationID)，再核对两端校验码。"
        ) {
            Text("设备 \(invitationID) · \(channel.title)")
                .font(.subheadline.monospacedDigit().weight(.semibold))
            if model.publishesNearby, let expiry = model.invitation?.expiresAt {
                HStack {
                    Text("有效期")
                    Text(expiry, style: .timer).monospacedDigit()
                }
                .font(.caption)
                .foregroundStyle(BackupPalette.muted)
            }
            Button("取消配对", action: model.cancelPairing).buttonStyle(.bordered)
        }
    }

    private func copyInvitation() {
        guard let invitation = model.invitation, invitation.expiresAt > Date(),
              let payload = displayedPayload else { return }
        #if os(macOS)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        copyFailed = !pasteboard.setString(payload, forType: .string)
        if copyFailed {
            copiedAt = nil
            AccessibilityNotification.Announcement("复制失败，请重试或扫码。").post()
            return
        }
        #else
        UIPasteboard.general.setItems(
            [[UTType.plainText.identifier: payload]],
            options: [.localOnly: true, .expirationDate: invitation.expiresAt]
        )
        #endif
        copiedAt = Date()
        AccessibilityNotification.Announcement(model.webFingerprint == nil ? "已复制配对码" : "已复制链接").post()
    }

    private var ticket: some View {
        let payload = displayedPayload
        return VStack(spacing: 10) {
            PairingCodeImage(rendered: renderedCode?.payload == payload ? renderedCode : nil,
                             isWaitingForImage: payload != nil)
            HStack(spacing: 5) {
                Image(systemName: "timer").accessibilityHidden(true)
                Text("有效期")
                if let expiration = model.invitation?.expiresAt, payload != nil {
                    Text(expiration, style: .timer)
                } else {
                    Text(verbatim: "0:00")
                }
            }
            .monospacedDigit().fixedSize()
            .font(.caption)
            .foregroundStyle(.secondary)
            .accessibilityElement(children: .combine)
        }
    }

    private var approval: some View {
        VStack(alignment: .leading, spacing: 18) {
            BackupStageTitle(
                "确认配对", icon: "link",
                detail: replacementInstructions ?? "两端确认后，都可以选择照片发送。"
            )
            if let channel = model.activeChannelTitle {
                Text("接入渠道 · \(channel)").font(.subheadline)
            }
            if let displayID = model.pendingDisplayID {
                Text("本次连接 · \(displayID)").font(.headline.monospacedDigit())
            }
            #if os(macOS)
            if model.webFingerprint != nil {
                certificateFingerprint
                Text("请确认对方浏览器显示相同的设备标识。网页收到的照片需下载保存。")
                    .font(.callout).foregroundStyle(BackupPalette.muted)
            }
            #endif
            if let code = model.nearbyVerificationCode {
                VStack(alignment: .leading, spacing: 6) {
                    Text("核对校验码").font(.subheadline.weight(.semibold))
                    Text(verbatim: code).font(.system(.title3, design: .monospaced).weight(.semibold))
                    Text("请确认另一台设备显示相同校验码。若不同，请取消配对。")
                        .font(.callout).foregroundStyle(BackupPalette.muted)
                }
            }
            if model.isBusy {
                ProgressView("等待另一端确认…")
                    .controlSize(.small)
            } else {
                let verified = model.nearbyVerificationCode != nil
                Button(verified ? "核对一致并确认配对" : "确认配对") { model.approve(verifiedNearby: verified) }
                    .backupPrimaryAction()
            }
            Button("取消配对", action: model.cancelPairing).buttonStyle(.bordered)
        }
        .backupPanel()
    }
}
