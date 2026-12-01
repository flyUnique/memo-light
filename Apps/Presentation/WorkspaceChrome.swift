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
                    Text("此 Mac").font(.subheadline.weight(.semibold))
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("此 Mac")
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
#endif
