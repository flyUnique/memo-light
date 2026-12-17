#if os(macOS)
import AppKit
import SwiftUI

struct WorkspaceSummary: View {
    let model: BackupModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            channelPicker.fixedSize(horizontal: true, vertical: false)
            Divider()
            HStack(spacing: 9) {
                Image(systemName: "folder")
                    .foregroundStyle(BackupPalette.accent)
                    .accessibilityHidden(true)
                Text("Mac 接收位置").foregroundStyle(BackupPalette.muted)
                Text(location)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(location)
            }
            .font(.callout)
            .accessibilityElement(children: .combine)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(BackupPalette.surface, in: RoundedRectangle(cornerRadius: 14))
        .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(BackupPalette.line).allowsHitTesting(false) }
        .accessibilityIdentifier("workspaceSummary")
    }

    private var location: String {
        model.folder?.path(percentEncoded: false) ?? "首次接收时选择，无需提前设置"
    }

    private var channelPicker: some View {
        let label = model.hasPendingPeer || (model.isReady && !model.isPairingAdditionalDevice) ? "下次配对渠道" : "接入渠道"
        return VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.caption).foregroundStyle(BackupPalette.muted)
            Picker(label, selection: Binding(get: { model.selectedChannel }, set: model.selectChannel)) {
                ForEach(PairingChannel.allCases, id: \.self) { channel in
                    Text(channel.title).tag(channel)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .tint(BackupPalette.actionFill)
            .accessibilityIdentifier("accessChannel")
        }
    }
}

struct WorkspaceSettingsView: View {
    @Bindable var model: BackupModel
    let chooseFolder: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if model.isReady || model.activeChannel != nil {
                Text("修改的参数从下一次生成配对码时生效。")
                    .font(.callout).foregroundStyle(BackupPalette.muted)
            }
            tailscaleSettings
            relaySettings
            folderSettings
        }
    }

    private var tailscaleSettings: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Tailscale").font(.headline).accessibilityAddTraits(.isHeader)
            settingsField("此 Mac 的 Tailscale 地址") {
                TextField("100.x.x.x 或 mac.example.ts.net", text: $model.settingsDraft.tailscaleHost)
            }
            profileActions(for: .tailscale)
        }
        .disabled(model.isChangingSettings(for: .tailscale))
        .backupPanel()
    }

    private var relaySettings: some View {
        let issues = model.relayIssues
        return VStack(alignment: .leading, spacing: 12) {
            Text("公网中继").font(.headline).accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 9) {
                settingsField("中继服务器") {
                    TextField("relay.example.com", text: $model.settingsDraft.relayHost)
                }
                fieldWarning(issues.host)
                settingsField("TLS 端口") {
                    TextField("443", text: $model.settingsDraft.relayPort)
                        .frame(maxWidth: 100)
                }
                fieldWarning(issues.port)
                settingsField("中继访问密钥") {
                    SecureField("管理员提供的访问密钥", text: $model.settingsDraft.relayAccessKey)
                }
            }
            if let warning = issues.key {
                fieldWarning(warning)
            } else if model.relayKeyUnavailable && model.settingsDraft.relayAccessKey.isEmpty {
                Text("无法读取已保存的中继访问密钥，请重新输入。")
                    .font(.caption).foregroundStyle(BackupPalette.warning)
            } else {
                Text("中继访问密钥加密保存在这台 Mac 上。")
                    .font(.caption).foregroundStyle(BackupPalette.muted)
            }
            profileActions(for: .relay)
        }
        .disabled(model.isChangingSettings(for: .relay))
        .backupPanel()
    }

    private func settingsField<Field: View>(_ title: String, @ViewBuilder field: () -> Field) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(title).frame(width: 144, alignment: .leading)
            field().accessibilityLabel(title)
        }
        .font(.callout)
        .textFieldStyle(.roundedBorder)
    }

    private func profileActions(for channel: PairingChannel) -> some View {
        let changed = model.hasSettingsChanges(for: channel)
        let validation = model.settingsValidationMessage(for: channel)
        let feedback = channel == .relay ? model.settingsFeedback(for: channel) : validation ?? model.settingsFeedback(for: channel)
        let identifier = channel.rawValue.capitalized
        return HStack(spacing: 12) {
            Button(channel == .tailscale ? "保存 Tailscale" : "保存公网中继") { Task { await model.saveSettings(for: channel) } }
                .backupPrimaryAction()
                .disabled(!changed || validation != nil)
                .accessibilityIdentifier("save" + identifier)
            Button("放弃修改") { Task { await model.discardSettings(for: channel) } }
                .disabled(!changed)
                .accessibilityLabel(channel == .tailscale ? "放弃 Tailscale 修改" : "放弃公网中继修改")
                .accessibilityIdentifier("discard" + identifier)
            Text(feedback ?? " ")
                .font(.callout)
                .foregroundStyle(validation == nil ? BackupPalette.ink : BackupPalette.warning)
                .lineLimit(2...)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityHidden(feedback == nil)
                .accessibilityIdentifier(channel.rawValue + "Feedback")
        }
    }

    private var folderSettings: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Mac 接收文件夹", systemImage: "folder")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Text(model.folder?.path(percentEncoded: false) ?? "尚未选择保存位置")
                .font(.callout).textSelection(.enabled).lineLimit(2).truncationMode(.middle)
                .help(model.folder?.path(percentEncoded: false) ?? "选择存放照片副本的文件夹")
            Text(model.canChooseFolder ? "选定文件夹后立即保存。" : "首次接收可选择位置。更换位置前请先结束当前配对或连接。")
                .font(.caption).foregroundStyle(BackupPalette.muted)
            HStack(spacing: 12) {
                Button(model.folder == nil ? "选择文件夹" : "更改文件夹", action: chooseFolder)
                    .disabled(!model.canChooseFolder)
                if let folder = model.folder {
                    FinderButton(folder: folder)
                }
            }
            if let error = model.folderSettingsError {
                Text(error).font(.callout).foregroundStyle(BackupPalette.warning)
            }
        }
        .backupPanel()
    }
}
#else
import SwiftUI

struct WorkspaceSettingsView: View {
    let model: BackupModel

    var body: some View {
        if model.isReady || model.activeChannel != nil {
            Text("修改的参数从下一次生成配对码时生效。")
                .font(.callout).foregroundStyle(BackupPalette.muted)
        }
        ForEach([PairingChannel.tailscale, .relay], id: \.self) { channel in
            VStack(alignment: .leading, spacing: 12) {
                Text(channel.title).font(.headline).accessibilityAddTraits(.isHeader)
                MobileConnectionSettings(model: model, channel: channel)
            }
            .backupPanel()
        }
    }
}

private struct MobileConnectionSettings: View {
    @Bindable var model: BackupModel
    let channel: PairingChannel

    var body: some View {
        let changed = model.hasSettingsChanges(for: channel)
        let validation = model.settingsValidationMessage(for: channel)
        VStack(alignment: .leading, spacing: 12) {
            if channel == .tailscale {
                Text("此设备的 Tailscale 地址")
                TextField("100.x.x.x 或 device.example.ts.net", text: $model.settingsDraft.tailscaleHost)
                    .accessibilityLabel("此设备的 Tailscale 地址")
                    .keyboardType(.URL)
            } else {
                let issues = model.relayIssues
                Text("中继服务器")
                TextField("relay.example.com", text: $model.settingsDraft.relayHost)
                    .accessibilityLabel("中继服务器")
                    .keyboardType(.URL)
                fieldWarning(issues.host)
                Text("TLS 端口")
                TextField("443", text: $model.settingsDraft.relayPort)
                    .accessibilityLabel("TLS 端口")
                    .keyboardType(.numberPad)
                fieldWarning(issues.port)
                Text("中继访问密钥")
                SecureField("管理员提供的访问密钥", text: $model.settingsDraft.relayAccessKey)
                    .accessibilityLabel("中继访问密钥")
                if let warning = issues.key {
                    fieldWarning(warning)
                } else if model.relayKeyUnavailable && model.settingsDraft.relayAccessKey.isEmpty {
                    Text("无法读取已保存的中继访问密钥，请重新输入。")
                        .foregroundStyle(BackupPalette.warning)
                }
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { actions(changed: changed, valid: validation == nil) }
                VStack(alignment: .leading, spacing: 8) { actions(changed: changed, valid: validation == nil) }
            }
            if let message = (channel == .relay ? nil : validation) ?? model.settingsFeedback(for: channel) {
                Text(message).foregroundStyle(validation == nil ? BackupPalette.ink : BackupPalette.warning)
            }
        }
        .disabled(model.isChangingSettings(for: channel))
        .font(.callout)
        .textFieldStyle(.roundedBorder)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
    }

    @ViewBuilder private func actions(changed: Bool, valid: Bool) -> some View {
        Button(channel == .tailscale ? "保存 Tailscale" : "保存公网中继") { Task { await model.saveSettings(for: channel) } }
            .backupPrimaryAction()
            .disabled(!changed || !valid)
        Button("放弃修改") { Task { await model.discardSettings(for: channel) } }
            .buttonStyle(.bordered)
            .disabled(!changed)
    }
}
#endif

@ViewBuilder private func fieldWarning(_ message: String?) -> some View {
    if let message {
        Text(message).font(.callout).foregroundStyle(BackupPalette.warning)
            .fixedSize(horizontal: false, vertical: true)
    }
}
