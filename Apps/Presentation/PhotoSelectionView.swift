#if os(iOS)
import BackupCore
import Photos
import SwiftUI

struct PhotoSelectionView: View {
    @Environment(\.dismiss) private var dismiss
    let assets: PHFetchResult<PHAsset>
    @Binding var selected: IndexSet
    let limited: Bool
    let model: BackupModel
    let viewIncoming: () -> Void
    let onSelect: ([SourceItemID]) -> Bool
    @State private var isConfirming = false

    var body: some View {
        NavigationStack {
            Group {
                if assets.count == 0 {
                    ScrollView {
                        ContentUnavailableView(
                            "没有可选照片", systemImage: "photo.on.rectangle.angled",
                            description: Text("请确认系统相册里有已授权的静态照片。")
                        )
                        accessSummary
                    }
                } else {
                    photoGrid
                        .safeAreaInset(edge: .bottom, spacing: 0) { selectionFooter }
                }
            }
            .safeAreaInset(edge: .top) {
                IncomingRequestBanner(model: model, action: viewIncoming)
            }
            .background(BackupPalette.canvas)
            .navigationTitle("选择照片")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        isConfirming = false
                        dismiss()
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button(selected.count == assets.count && !selected.isEmpty ? "取消全选" : "全选") {
                        if selected.count == assets.count {
                            selected.removeAll()
                        } else {
                            selected = IndexSet(integersIn: 0..<assets.count)
                        }
                    }
                    .disabled(assets.count == 0 || isConfirming)
                }
            }
        }
        .task(id: isConfirming) {
            guard isConfirming else { return }
            do {
                let items = try await IOSPhotoSource.itemIDs(in: assets, at: selected)
                guard !Task.isCancelled, isConfirming else { return }
                guard onSelect(items) else {
                    isConfirming = false
                    return
                }
                dismiss()
            } catch {
                // A cancelled sheet never replaces the previously confirmed selection.
                if !Task.isCancelled { isConfirming = false }
            }
        }
    }

    private var accessSummary: some View {
        VStack(alignment: .leading, spacing: 6) {
            if limited {
                Text("仅显示已授权的静态照片。")
                PhotoAccessSettings()
            }
            Text("全选包括此处列出的 \(assets.count) 张照片。仅支持本机 JPEG、HEIC、PNG 静态原件。")
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
    }

    private var photoGrid: some View {
        ScrollView {
            accessSummary
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), spacing: 4)], spacing: 4) {
                ForEach(0..<assets.count, id: \.self) { index in
                    let asset = assets.object(at: index)
                    Button {
                        if selected.remove(index) == nil { selected.insert(index) }
                    } label: {
                        PhotoCell(asset: asset, selected: selected.contains(index))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("第 \(index + 1) 张，\(asset.selectionLabel)")
                    .accessibilityAddTraits(selected.contains(index) ? .isSelected : [])
                }
            }
            .disabled(isConfirming)
            .padding(8)
        }
    }

    private var selectionFooter: some View {
        VStack(spacing: 0) {
            Divider()
            Button {
                isConfirming = true
            } label: {
                Text(confirmationTitle)
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 28)
            }
            .controlSize(.large)
            .backupPrimaryAction()
            .disabled(selected.isEmpty || isConfirming || model.incomingCount != nil)
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
        }
        .background(.regularMaterial)
    }

    private var confirmationTitle: String {
        if isConfirming { return "正在整理选片…" }
        return selected.isEmpty ? "请先选择照片" : "选好 \(selected.count) 张"
    }
}

struct PhotoAccessSettings: View {
    @Environment(\.openURL) private var openURL

    var body: some View {
        Button("在系统设置中管理照片访问") {
            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
        }
        .frame(minHeight: 44)
    }
}

extension PHAsset {
    var selectionLabel: String {
        let kind = mediaSubtypes.contains(.photoScreenshot) ? "屏幕截图" : "静态照片"
        guard let creationDate else { return kind }
        return "\(kind)，\(creationDate.formatted(date: .long, time: .standard))"
    }
}

struct PhotoCell: View {
    let asset: PHAsset
    let selected: Bool
    var showsIndicator = true
    @State private var image: UIImage?
    @State private var request: PHImageRequestID?

    var body: some View {
        Rectangle()
            .fill(BackupPalette.accentSoft)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                GeometryReader { proxy in
                    if let image {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                            .frame(width: proxy.size.width, height: proxy.size.height)
                            .clipped()
                    } else {
                        Image(systemName: "photo")
                            .foregroundStyle(.secondary)
                            .frame(width: proxy.size.width, height: proxy.size.height)
                    }
                }
            }
            .overlay {
                if selected {
                    RoundedRectangle(cornerRadius: 7)
                        .strokeBorder(BackupPalette.accent, lineWidth: 3)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if showsIndicator {
                    ZStack {
                        Circle()
                            .fill(selected ? BackupPalette.actionFill : Color.black.opacity(0.32))
                        Circle().strokeBorder(.white, lineWidth: 1.5)
                        if selected {
                            Image(systemName: "checkmark")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.white)
                        }
                    }
                    .frame(width: 22, height: 22)
                    .padding(7)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 7))
            .onAppear {
                let options = PHImageRequestOptions()
                options.isNetworkAccessAllowed = false
                request = PHImageManager.default().requestImage(
                    for: asset, targetSize: CGSize(width: 300, height: 300),
                    contentMode: .aspectFill, options: options
                ) { result, _ in
                    Task { @MainActor in
                        if request != nil, let result { image = result }
                    }
                }
            }
            .onDisappear {
                if let request { PHImageManager.default().cancelImageRequest(request) }
                request = nil
                image = nil
            }
    }
}
#endif
