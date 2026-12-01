import BackupCore
import SwiftUI

enum WorkspaceSection: CaseIterable, Identifiable {
    case work, library
    #if os(macOS)
    case settings
    #endif

    var id: Self { self }

    var title: String {
        switch self {
        #if os(macOS)
        case .work: "工作台"
        case .settings: "设置"
        #else
        case .work: "备份"
        #endif
        case .library: "备份库"
        }
    }

    var identifier: String {
        switch self {
        case .work: "workspace"
        case .library: "library"
        #if os(macOS)
        case .settings: "settings"
        #endif
        }
    }

    var symbol: String {
        switch self {
        case .work: "rectangle.grid.2x2"
        case .library: "photo.on.rectangle.angled"
        #if os(macOS)
        case .settings: "gearshape"
        #endif
        }
    }
}

#if os(macOS)
struct WorkspaceSidebar: View {
    @Binding var selection: WorkspaceSection
    let compact: Bool
    let direction: BackupDirection
    let libraryCount: Int
    @State private var hovered: WorkspaceSection?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                MemolightMark(size: 36)
                if !compact {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Memolight")
                            .font(.system(size: 18, weight: .semibold))
                        Text("光影拾记").font(.caption).foregroundStyle(.white.opacity(0.72))
                    }
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Memolight 光影拾记")
            .frame(maxWidth: .infinity, alignment: compact ? .center : .leading)
            .padding(.horizontal, compact ? 0 : 19)
            .padding(.top, 25)

            VStack(spacing: 5) {
                ForEach(WorkspaceSection.allCases) { destination in
                    row(destination)
                }
            }
            .padding(.horizontal, compact ? 10 : 12)
            .padding(.top, 37)

            Spacer(minLength: 26)
            Rectangle().fill(.white.opacity(0.15)).frame(height: 1)
                .padding(.horizontal, compact ? 14 : 19)
            HStack(spacing: 10) {
                Image(systemName: "desktopcomputer")
                    .font(.system(size: 17, weight: .medium))
                    .frame(width: 33, height: 33)
                    .background(.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
                    .accessibilityHidden(true)
                if !compact {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("此 Mac").font(.subheadline.weight(.semibold))
                        Text(direction == .iphoneToMac ? "接收端" : "发送端")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.73))
                    }
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(direction == .iphoneToMac ? "此 Mac，接收端" : "此 Mac，发送端")
            .frame(maxWidth: .infinity, alignment: compact ? .center : .leading)
            .padding(.horizontal, compact ? 0 : 19)
            .padding(.vertical, 18)
        }
        .frame(width: compact ? 68 : 208)
        .frame(maxHeight: .infinity)
        .foregroundStyle(.white)
        .background(BackupPalette.sidebar.ignoresSafeArea())
    }

    private func row(_ destination: WorkspaceSection) -> some View {
        let selected = selection == destination
        return Button {
            selection = destination
        } label: {
            HStack(spacing: 11) {
                Image(systemName: destination.symbol)
                    .font(.system(size: 16, weight: .medium))
                    .frame(width: 20)
                if !compact {
                    Text(destination.title).font(.body.weight(selected ? .semibold : .regular))
                    Spacer(minLength: 4)
                    if destination == .library, libraryCount > 0 {
                        Text(libraryCount, format: .number)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.75))
                    }
                }
            }
            .padding(.horizontal, compact ? 0 : 12)
            .frame(maxWidth: .infinity, minHeight: 39, alignment: compact ? .center : .leading)
            .foregroundStyle(.white.opacity(selected ? 1 : 0.78))
            .background {
                let shape = RoundedRectangle(cornerRadius: 10)
                if selected {
                    shape.fill(.white.opacity(0.15))
                    shape.strokeBorder(.white.opacity(0.13))
                } else if hovered == destination {
                    shape.fill(.white.opacity(0.08))
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 ? destination : nil }
        .keyboardShortcut(destination == .settings ? nil : KeyboardShortcut(destination == .work ? "1" : "2", modifiers: .command))
        .help(destination.title)
        .accessibilityLabel(destination.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct WorkspaceDirectionPicker: View {
    @Binding var selection: BackupDirection
    let locked: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 7) {
                Text("备份方向")
                    .font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                if locked {
                    Image(systemName: "lock.fill")
                        .font(.caption2)
                        .foregroundStyle(BackupPalette.muted)
                        .accessibilityLabel("配对时已锁定方向")
                }
            }
            HStack(spacing: 10) {
                ForEach(BackupDirection.allCases, id: \.self) { option in
                    Button { selection = option } label: {
                        choice(option)
                    }
                    .buttonStyle(.plain)
                    .disabled(locked)
                    .accessibilityLabel(option.title)
                    .accessibilityAddTraits(selection == option ? .isSelected : [])
                }
            }
        }
    }

    private func choice(_ option: BackupDirection) -> some View {
        let selected = selection == option
        let phoneSends = option == .iphoneToMac
        return HStack(spacing: 10) {
            Image(systemName: phoneSends ? "iphone" : "desktopcomputer")
                .font(.system(size: 20, weight: .medium))
                .frame(width: 27)
                .foregroundStyle(selected ? BackupPalette.accent : BackupPalette.muted)
            VStack(alignment: .leading, spacing: 4) {
                Text(option.title).font(.body.weight(.semibold))
                Text(phoneSends ? "从 iPhone 相册发送" : "从 Finder 选择照片")
                    .font(.caption)
                    .foregroundStyle(BackupPalette.muted)
            }
            Spacer(minLength: 2)
            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                .font(.body.weight(.medium))
                .foregroundStyle(selected ? BackupPalette.accent : BackupPalette.muted)
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, minHeight: 65, alignment: .leading)
        .background(selected ? BackupPalette.accentSoft : BackupPalette.surface,
                    in: RoundedRectangle(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(selected ? BackupPalette.accent.opacity(0.65) : BackupPalette.line,
                              lineWidth: selected ? 1.5 : 1)
                .allowsHitTesting(false)
        }
        .contentShape(RoundedRectangle(cornerRadius: 14))
    }
}
#endif
