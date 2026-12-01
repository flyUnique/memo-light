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
    #endif

    var body: some View {
        if model.hasSession {
            approvePairing
        } else {
            pairing
        }
    }

    private var pairing: some View {
        #if os(macOS)
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 24) {
                macPairingControls
                Spacer(minLength: 0)
                pairingTicket
            }
            VStack(alignment: .leading, spacing: 16) {
                macPairingControls
                pairingTicket
            }
        }
        #else
        VStack(alignment: .leading, spacing: 13) {
            BackupStageTitle("扫描配对码", icon: "qrcode.viewfinder", detail: "先在 Mac 生成配对码。")
            Button(action: openScanner) { Label("扫描配对码", systemImage: "qrcode.viewfinder") }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(model.isBusy)
            HStack {
                TextField("粘贴配对码", text: $model.pairingCode)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .accessibilityIdentifier("pairingCode")
                Button("连接") { model.join(model.pairingCode) }
                    .disabled(model.pairingCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.isBusy)
            }
            if model.isBusy {
                ProgressView("正在连接 Mac…")
                Button("取消连接") { model.disconnect() }
            }
        }
        #endif
    }

    #if os(macOS)
    private var macPairingControls: some View {
        VStack(alignment: .leading, spacing: 13) {
            if let invitation = model.invitation {
                BackupStageTitle("等待 iPhone 扫码", icon: "link", detail: "用 iPhone 扫描，再在两端确认配对。")
                HStack {
                    Button("复制配对码") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(invitation.qrPayload, forType: .string)
                        model.showNotice("已复制配对码。")
                    }
                    Button("取消") { model.disconnect() }
                }
            } else {
                let retry = model.sendPhase == .interrupted || model.incomingProgress?.isFinished == false
                BackupStageTitle(retry ? "重新连接 iPhone" : "连接你的 iPhone", icon: "link",
                           detail: retry ? "已保存的照片会在重试时跳过。" : "两台设备连到同一局域网后，在 Mac 生成配对码。")
                Button("生成配对码") { model.startPairing(direction) }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.isBusy)
                if model.isBusy {
                    HStack {
                        ProgressView()
                        Button("取消") { model.disconnect() }
                    }
                }
            }
        }
    }

    private var pairingTicket: some View {
        VStack(spacing: 8) {
            if let invitation = model.invitation, let image = pairingImage(invitation.qrPayload) {
                Image(decorative: image, scale: 1, orientation: .up)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: 160, height: 160)
                    .padding(9)
                    .background(.white)
                    .accessibilityLabel("Memolight 配对二维码")
                Text(invitation.expiresAt, style: .timer)
                    .font(.caption.monospacedDigit())
                    .accessibilityLabel("配对有效期")
            } else {
                Image(systemName: "qrcode").font(.title2).accessibilityHidden(true)
                Text("配对码尚未生成").font(.caption)
            }
        }
        .frame(minWidth: 190, minHeight: 125)
        .padding(8)
        .foregroundStyle(BackupPalette.olive)
        .background(BackupPalette.paper)
        .overlay { Rectangle().strokeBorder(BackupPalette.line, style: StrokeStyle(lineWidth: 1, dash: [4])) }
    }

    private func pairingImage(_ code: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(code.utf8)
        guard let output = filter.outputImage else { return nil }
        return CIContext().createCGImage(output, from: output.extent)
    }
    #endif

    private var approvePairing: some View {
        VStack(alignment: .leading, spacing: 12) {
            BackupStageTitle("确认配对", icon: "link", detail: model.direction?.title)
            #if os(macOS)
            if !model.isSender && model.folder == nil {
                Button("选择保存位置") { chooseFolder() }.buttonStyle(.borderedProminent)
            }
            #endif
            if model.isBusy {
                ProgressView("等候另一端确认…")
            } else if model.isSender || model.folder != nil {
                Button("确认配对") { model.approve() }
                    .buttonStyle(.borderedProminent)
            }
            #if os(iOS)
            if !model.isSender && model.folder == nil {
                Button("重试打开备份库") { Task { await model.load() } }
                    .buttonStyle(.borderedProminent)
            }
            #endif
            BackupDisconnectButton(model: model)
        }
    }
}
