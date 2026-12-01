import SwiftUI
#if os(macOS)
import AppKit
import BackupCore
import CoreImage.CIFilterBuiltins
#endif

struct BackupPairingView: View {
    @Bindable var model: BackupModel
    #if os(macOS)
    let direction: BackupDirection
    let chooseFolder: () -> Void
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
    @ViewBuilder private var macPairing: some View {
        if let invitation = model.invitation {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 26) {
                    invitationControls
                        .frame(minWidth: 190, maxWidth: .infinity, alignment: .leading)
                    ticket(for: invitation.qrPayload, until: invitation.expiresAt)
                }
                VStack(alignment: .leading, spacing: 18) {
                    invitationControls
                    ticket(for: invitation.qrPayload, until: invitation.expiresAt)
                        .frame(maxWidth: .infinity)
                }
            }
            .backupPanel()
        } else {
            MemolightHero(
                title: reconnecting ? "重新连接 iPhone" : "连接你的 iPhone",
                detail: reconnecting ? "重新配对后，可继续发送上一批照片。接收端会跳过已有的副本。"
                    : "让两台设备连接同一局域网，然后用 iPhone 扫描配对码。"
            ) {
                if model.isBusy {
                    Button("取消生成") { model.disconnect() }
                } else {
                    Button { model.startPairing(direction) } label: {
                        Label("生成配对码", systemImage: "qrcode")
                    }
                }
            }
        }
    }

    private var invitationControls: some View {
        VStack(alignment: .leading, spacing: 18) {
            BackupStageTitle(
                "等待 iPhone 扫码", icon: "qrcode.viewfinder",
                detail: "在 iPhone 上打开 Memolight，扫描此码后，在两端确认备份方向。"
            )
            Button {
                guard let invitation = model.invitation else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(invitation.qrPayload, forType: .string)
                model.showNotice("已复制配对码。")
            } label: {
                Label("复制配对码", systemImage: "doc.on.doc")
            }
            .buttonStyle(.bordered)
            Button("取消配对") { model.disconnect() }
                .buttonStyle(.link)
        }
    }

    private func ticket(for code: String, until expiration: Date) -> some View {
        VStack(spacing: 10) {
            if let image = pairingImage(code) {
                let side = CGFloat(image.width * max(1, 178 / image.width))
                Image(decorative: image, scale: 1, orientation: .up)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: side, height: side)
                    .padding(16)
                    .background(.white, in: RoundedRectangle(cornerRadius: 12))
                    .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(.black.opacity(0.07)) }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Memolight 配对二维码")
            } else {
                Text("二维码无法显示，请复制配对码。")
                    .font(.callout)
            }
            HStack(spacing: 5) {
                Image(systemName: "timer").accessibilityHidden(true)
                Text("有效期")
                Text(expiration, style: .timer).monospacedDigit().fixedSize()
            }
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
