import SwiftUI
#if os(macOS)
import AppKit
import BackupCore
import CoreImage.CIFilterBuiltins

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
#endif

struct BackupPairingView: View {
    @Bindable var model: BackupModel
    #if os(macOS)
    let direction: BackupDirection
    let chooseFolder: () -> Void
    @State private var copiedAt: Date?
    @State private var copyFailed = false
    #else
    let openScanner: () -> Void
    @State private var showsManualEntry = false
    @FocusState private var editingCode: Bool
    #endif

    var body: some View {
        if model.hasSession {
            approval
        } else {
            #if os(macOS)
            macPairing
            #else
            phonePairing
            #endif
        }
    }

    private var reconnecting: Bool {
        model.sendPhase == .interrupted || model.incomingProgress?.isFinished == false
    }

    #if os(macOS)
    private var macPairing: some View {
        let waiting = model.invitation != nil
        let instructions = reconnecting ? "重新配对后，可继续发送上一批照片。接收端会跳过已有的副本。"
            : "让两台设备连接同一局域网，然后用 iPhone 扫描配对码。"
        return PairingCardLayout {
            MemolightHero(
                title: reconnecting ? "重新连接 iPhone" : "连接你的 iPhone",
                detail: model.notice ?? instructions,
                fillsAvailableHeight: true
            ) {
                if model.isBusy && !waiting {
                    Button("取消生成") { model.disconnect() }
                } else {
                    Button { model.startPairing(direction) } label: {
                        Label("生成配对码", systemImage: "qrcode")
                    }
                }
            }
            .pairingFace(visible: !waiting)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 26) {
                    invitationControls
                        .frame(minWidth: 280, maxWidth: .infinity, alignment: .leading)
                    ticket
                }
                VStack(alignment: .leading, spacing: 18) {
                    invitationControls
                    ticket.frame(maxWidth: .infinity)
                }
            }
            .frame(maxHeight: .infinity)
            .backupPanel()
            .pairingFace(visible: waiting)
        }
        .task(id: copiedAt) {
            guard copiedAt != nil else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { copiedAt = nil }
        }
        .onChange(of: model.invitation) {
            copiedAt = nil
            copyFailed = false
        }
    }

    private var invitationControls: some View {
        BackupStageTitle(
            "等待 iPhone 扫码", icon: "qrcode.viewfinder",
            detail: "用 iPhone 上的 Memolight 扫码，然后在两端确认备份方向。"
        ) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { invitationActions }
                VStack(alignment: .leading, spacing: 8) { invitationActions }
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

    private var invitationFeedback: String? {
        guard model.invitation != nil else { return nil }
        return copyFailed ? "复制失败，请重试或用 iPhone 扫码。" : model.notice
    }

    @ViewBuilder private var invitationActions: some View {
        Button(action: copyInvitation) {
            ZStack {
                Label("复制配对码", systemImage: "doc.on.doc")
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
        .accessibilityIdentifier("copyPairingCode")
        .accessibilityLabel(copiedAt == nil ? "复制配对码" : "已复制")
        .help("复制后，可在 iPhone 上展开「使用配对码连接」并粘贴。")

        Button { model.disconnect() } label: {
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

    private func copyInvitation() {
        guard let invitation = model.invitation else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        copyFailed = !pasteboard.setString(invitation.qrPayload, forType: .string)
        copiedAt = copyFailed ? nil : Date()
        if copyFailed {
            AccessibilityNotification.Announcement("复制失败，请重试或用 iPhone 扫码。").post()
        } else {
            AccessibilityNotification.Announcement("已复制配对码").post()
        }
    }

    private var ticket: some View {
        let codeSide = 160
        return VStack(spacing: 10) {
            ZStack {
                if let invitation = model.invitation {
                    if let image = pairingImage(invitation.qrPayload) {
                        let side = CGFloat(image.width * max(1, codeSide / image.width))
                        Image(decorative: image, scale: 1, orientation: .up)
                            .interpolation(.none)
                            .resizable()
                            .frame(width: side, height: side)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("Memolight 配对二维码")
                    } else {
                        Text("二维码无法显示，请复制配对码。")
                            .font(.callout)
                            .foregroundStyle(.black)
                    }
                }
            }
            .frame(width: CGFloat(codeSide), height: CGFloat(codeSide))
            .padding(16)
            .background(.white, in: RoundedRectangle(cornerRadius: 12))
            .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(.black.opacity(0.07)) }
            HStack(spacing: 5) {
                Image(systemName: "timer").accessibilityHidden(true)
                Text("有效期")
                if let expiration = model.invitation?.expiresAt {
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

    private func pairingImage(_ code: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(code.utf8)
        guard let output = filter.outputImage else { return nil }
        return CIContext().createCGImage(output, from: output.extent)
    }
    #else
    private var phonePairing: some View {
        VStack(alignment: .leading, spacing: 12) {
            MemolightHero(
                title: reconnecting ? "重新连接 Mac" : "连接你的 Mac",
                detail: reconnecting ? "扫描 Mac 上的新配对码，继续备份已选照片。"
                    : "在同一局域网中，扫描 Memolight 在 Mac 上生成的配对码。"
            ) {
                if model.isBusy {
                    Button("取消连接") { model.disconnect() }
                } else {
                    Button(action: openScanner) {
                        Label("扫描配对码", systemImage: "qrcode.viewfinder")
                    }
                }
            }

            DisclosureGroup(isExpanded: $showsManualEntry) {
                VStack(alignment: .leading, spacing: 12) {
                    TextField("在此粘贴 Mac 上的配对码", text: $model.pairingCode)
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .focused($editingCode)
                        .submitLabel(.go)
                        .onSubmit { connectUsingCode() }
                        .accessibilityIdentifier("pairingCode")
                    Button("连接 Mac", action: connectUsingCode)
                        .buttonStyle(.bordered)
                        .disabled(!canConnect)
                }
                .padding(.top, 7)
            } label: {
                Label("使用配对码连接", systemImage: "keyboard")
                    .font(.subheadline.weight(.medium))
                    .frame(minHeight: 44)
            }
            .backupPanel()
        }
    }

    private var canConnect: Bool {
        !model.isBusy && !model.pairingCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func connectUsingCode() {
        guard canConnect else { return }
        editingCode = false
        model.join(model.pairingCode)
    }
    #endif

    private var approval: some View {
        VStack(alignment: .leading, spacing: 18) {
            BackupStageTitle(
                "确认配对", icon: "link",
                detail: "核对两端的备份方向后，确认本次连接。"
            )
            if let direction = model.direction {
                Label(direction.title, systemImage: "arrow.right")
                    .font(.headline)
                    .accessibilityLabel("备份方向，\(direction.title)")
            }
            if model.isBusy {
                ProgressView("等待另一端确认…")
                    .controlSize(.small)
            } else if model.isSender || model.folder != nil {
                Button("确认配对") { model.approve() }
                    .backupPrimaryAction()
            } else {
                #if os(macOS)
                Button("选择保存位置", action: chooseFolder)
                    .backupPrimaryAction()
                #else
                Button("重试打开备份库") { Task { await model.load() } }
                    .backupPrimaryAction()
                #endif
            }
            BackupDisconnectButton(model: model)
        }
        .backupPanel()
    }
}
