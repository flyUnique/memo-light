#if os(macOS)
import SwiftUI

struct WorkspaceAccessPicker: View {
    @Bindable var model: BackupModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 18) {
                    heading
                    Spacer(minLength: 0)
                    channelPicker.fixedSize()
                }
                VStack(alignment: .leading, spacing: 8) { heading; channelPicker }
            }
            if model.channelForm.channel != .localNetwork {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                    if model.channelForm.channel == .tailscale {
                        GridRow {
                            Text("此 Mac 的 Tailscale 地址")
                            TextField("100.x.x.x 或 mac.example.ts.net", text: $model.channelForm.tailscaleHost)
                                .accessibilityLabel("此 Mac 的 Tailscale 地址")
                        }
                    } else {
                        GridRow {
                            Text("中继服务器")
                            TextField("relay.example.com", text: $model.channelForm.relayHost)
                                .accessibilityLabel("中继服务器")
                        }
                        GridRow {
                            Text("TLS 端口")
                            TextField("443", text: $model.channelForm.relayPort)
                                .accessibilityLabel("TLS 端口")
                        }
                        GridRow {
                            Text("中继访问密钥")
                            SecureField("管理员提供的访问密钥", text: $model.channelForm.relayAccessKey)
                                .accessibilityLabel("中继访问密钥")
                        }
                    }
                }
                .font(.callout)
                .textFieldStyle(.roundedBorder)
                .disabled(model.isDirectionLocked)
                if let guidance = model.channelForm.guidance {
                    Text(guidance)
                        .font(.callout)
                        .foregroundStyle(BackupPalette.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(BackupPalette.surface, in: RoundedRectangle(cornerRadius: 14))
        .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(BackupPalette.line).allowsHitTesting(false) }
        .accessibilityElement(children: .contain)
    }

    private var heading: some View {
        Text("接入渠道")
            .font(.headline)
            .accessibilityAddTraits(.isHeader)
    }

    private var channelPicker: some View {
        Picker("接入渠道", selection: $model.channelForm.channel) {
            ForEach(PairingChannel.allCases, id: \.self) { channel in
                Text(channel.title).tag(channel)
            }
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .accessibilityIdentifier("accessChannel")
        .disabled(model.isDirectionLocked)
    }
}
#endif
