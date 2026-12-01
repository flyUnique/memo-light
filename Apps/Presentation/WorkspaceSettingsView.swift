#if os(macOS)
import AppKit
import BackupCore
import SwiftUI

struct WorkspaceSummary: View {
    let channel: PairingChannel
    let direction: BackupDirection
    let folder: URL?
    let edit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 24) { summaryValues; Spacer(minLength: 0); editButton }
                VStack(alignment: .leading, spacing: 8) { summaryValues; editButton }
            }
            Divider()
            HStack(spacing: 9) {
                Image(systemName: direction == .iphoneToMac ? "folder" : "iphone")
                    .foregroundStyle(BackupPalette.accent)
                    .accessibilityHidden(true)
                Text("接收位置").foregroundStyle(BackupPalette.muted)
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
        direction == .iphoneToMac ? folder?.path(percentEncoded: false) ?? "尚未选择保存位置" : "iPhone 应用内备份库"
    }

    @ViewBuilder private var summaryValues: some View {
        ZStack(alignment: .leading) {
            // Size this column for every channel at the user's current font size.
            ForEach(PairingChannel.allCases, id: \.self) { option in
                Text(option.title)
                    .font(.body.weight(.semibold))
                    .fixedSize()
                    .hidden()
                    .accessibilityHidden(true)
            }
            summaryValue("接入渠道", channel.title)
        }
        summaryValue("备份方向", direction.title)
    }

    private func summaryValue(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.caption).foregroundStyle(BackupPalette.muted)
            Text(value).font(.body.weight(.semibold))
        }
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityElement(children: .combine)
    }

    private var editButton: some View {
        Button("编辑设置", action: edit)
            .accessibilityIdentifier("editSettings")
    }
}

struct WorkspaceSettingsView: View {
    @Bindable var model: BackupModel
    let chooseFolder: () -> Void

    var body: some View {
        let hiddenIssue = model.inactiveProfileGuidance
        let feedback = model.settingsFeedback ?? hiddenIssue
        VStack(alignment: .leading, spacing: 18) {
            if model.isDirectionLocked {
                Label("当前配对使用已保存的设置。断开连接后可以修改。", systemImage: "lock")
                    .font(.callout).foregroundStyle(BackupPalette.muted)
            }
            SettingsAccessPicker(model: model)
            WorkspaceDirectionPicker(selection: $model.settingsDraft.direction, locked: model.isDirectionLocked)
            HStack(spacing: 12) {
                Button("保存设置") { model.saveSettings() }
                    .backupPrimaryAction()
                    .disabled(!model.hasSettingsChanges || model.settingsDraft.guidance != nil
                              || hiddenIssue != nil || model.isDirectionLocked)
                Button("放弃修改") { model.openSettings(discardDraft: true) }
                    .disabled(!model.hasSettingsChanges || model.isDirectionLocked)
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
                    .disabled(model.isDirectionLocked)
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

private struct SettingsAccessPicker: View {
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
            if model.settingsDraft.channel != .localNetwork {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                    if model.settingsDraft.channel == .tailscale {
                        GridRow {
                            Text("此 Mac 的 Tailscale 地址")
                            TextField("100.x.x.x 或 mac.example.ts.net", text: $model.settingsDraft.tailscaleHost)
                                .accessibilityLabel("此 Mac 的 Tailscale 地址")
                        }
                    } else {
                        GridRow {
                            Text("中继服务器")
                            TextField("relay.example.com", text: $model.settingsDraft.relayHost)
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
                }
                .font(.callout)
                .textFieldStyle(.roundedBorder)
                .disabled(model.isDirectionLocked)
                if model.settingsDraft.channel == .relay {
                    Text("中继访问密钥加密保存在这台 Mac 上。")
                        .font(.callout).foregroundStyle(BackupPalette.muted)
                }
                Text(model.settingsDraft.guidance ?? " ")
                    .font(.callout)
                    .foregroundStyle(BackupPalette.muted)
                    .lineLimit(2, reservesSpace: true)
                    .accessibilityHidden(model.settingsDraft.guidance == nil)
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
        Picker("接入渠道", selection: $model.settingsDraft.channel) {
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
