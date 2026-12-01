#if os(macOS)
import AppKit
import SwiftUI

struct WorkspaceSummary: View {
    let model: BackupModel
    let edit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 18) { channelPicker.fixedSize(); Spacer(minLength: 0); editButton }
                VStack(alignment: .leading, spacing: 8) { channelPicker; editButton }
            }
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
        model.folder?.path(percentEncoded: false) ?? "尚未选择保存位置"
    }

    private var channelPicker: some View {
        let label = model.hasSession ? "下次配对渠道" : "接入渠道"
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

    private var editButton: some View {
        Button("编辑设置", action: edit)
            .accessibilityIdentifier("editSettings")
    }
}

struct WorkspaceSettingsView: View {
    @Bindable var model: BackupModel
    let initialFocus: PairingChannel?
    let chooseFolder: () -> Void
    @FocusState private var focusedChannel: PairingChannel?

    var body: some View {
        let feedback = model.settingsValidationMessage ?? model.settingsFeedback
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Tailscale").font(.headline).accessibilityAddTraits(.isHeader)
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 9) {
                    GridRow {
                        Text("此 Mac 的 Tailscale 地址")
                        TextField("100.x.x.x 或 mac.example.ts.net", text: $model.settingsDraft.tailscaleHost)
                            .focused($focusedChannel, equals: .tailscale)
                            .accessibilityLabel("此 Mac 的 Tailscale 地址")
                    }
                    Divider().gridCellUnsizedAxes(.horizontal)
                    GridRow {
                        Text("公网中继").font(.headline).accessibilityAddTraits(.isHeader)
                            .gridCellColumns(2)
                    }
                    GridRow {
                        Text("中继服务器")
                        TextField("relay.example.com", text: $model.settingsDraft.relayHost)
                            .focused($focusedChannel, equals: .relay)
                            .accessibilityLabel("中继服务器")
                    }
                    GridRow {
                        Text("TLS 端口")
                        TextField("443", text: $model.settingsDraft.relayPort)
                            .accessibilityLabel("TLS 端口")
                    }
                    GridRow {
                        Text("中继访问密钥")
                        SecureField("管理员提供的访问密钥", text: $model.settingsDraft.relayAccessKey)
                            .accessibilityLabel("中继访问密钥")
                    }
                }
                .font(.callout)
                .textFieldStyle(.roundedBorder)
                if model.relayKeyUnavailable && model.settingsDraft.relayAccessKey.isEmpty {
                    Text("无法读取已保存的中继访问密钥，请重新输入。")
                        .font(.caption).foregroundStyle(BackupPalette.warning)
                } else {
                    Text("中继访问密钥加密保存在这台 Mac 上。")
                        .font(.caption).foregroundStyle(BackupPalette.muted)
                }
                if model.activeChannel != nil {
                    Text("修改的参数从下一次生成配对码时生效。")
                        .font(.callout).foregroundStyle(BackupPalette.muted)
                }
            }
            .backupPanel()
            HStack(spacing: 12) {
                Button("保存设置") { model.saveSettings() }
                    .backupPrimaryAction()
                    .disabled(!model.hasSettingsChanges || model.settingsValidationMessage != nil)
                Button("放弃修改") { model.openSettings(discardDraft: true) }
                    .disabled(!model.hasSettingsChanges)
                Text(feedback ?? " ")
                    .font(.callout)
                    .foregroundStyle(BackupPalette.ink)
                    .lineLimit(2, reservesSpace: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityHidden(feedback == nil)
                    .accessibilityIdentifier("settingsFeedback")
            }
            folderSettings
        }
        .defaultFocus($focusedChannel, initialFocus)
        .task(id: initialFocus) {
            guard let initialFocus else { return }
            await Task.yield()
            if !Task.isCancelled { focusedChannel = initialFocus }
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
            Text("选定文件夹后立即保存。")
                .font(.caption).foregroundStyle(BackupPalette.muted)
            HStack(spacing: 12) {
                Button(model.folder == nil ? "选择文件夹" : "更改文件夹", action: chooseFolder)
                    .disabled(!model.canChooseFolder)
                if let folder = model.folder {
                    Button("在 Finder 查看") { NSWorkspace.shared.open(folder) }
                }
            }
            if let error = model.folderSettingsError {
                Text(error).font(.callout).foregroundStyle(BackupPalette.warning)
            }
        }
        .backupPanel()
    }
}
#endif
