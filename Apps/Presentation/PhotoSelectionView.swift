#if os(iOS)
import BackupCore
import Photos
import SwiftUI

struct PhotoSelectionView: View {
    @Environment(\.dismiss) private var dismiss
    let assets: PHFetchResult<PHAsset>
    let onSelect: ([SourceItemID]) -> Void
    @State private var selected: Set<String> = []

    var body: some View {
        NavigationStack {
            Group {
                if assets.count == 0 {
                    ContentUnavailableView(
                        "没有可选照片", systemImage: "photo.on.rectangle.angled",
                        description: Text("请确认系统相册里有已授权的静态照片。")
                    )
                } else {
                    photoGrid
                        .safeAreaInset(edge: .bottom, spacing: 0) { selectionFooter }
                }
            }
            .background(BackupPalette.canvas)
            .navigationTitle("选择照片")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button(selected.count == assets.count && !selected.isEmpty ? "取消全选" : "全选") {
                        if selected.count == assets.count {
                            selected.removeAll()
                        } else {
                            selected = Set((0..<assets.count).map { assets.object(at: $0).localIdentifier })
                        }
                    }
                    .disabled(assets.count == 0)
                }
            }
        }
    }

    private var photoGrid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), spacing: 4)], spacing: 4) {
                ForEach(0..<assets.count, id: \.self) { index in
                    let asset = assets.object(at: index)
                    let id = asset.localIdentifier
                    Button {
                        if selected.remove(id) == nil { selected.insert(id) }
                    } label: {
                        PhotoCell(asset: asset, selected: selected.contains(id))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("照片 \(index + 1)")
                    .accessibilityAddTraits(selected.contains(id) ? .isSelected : [])
                }
            }
            .padding(8)
        }
    }

    private var selectionFooter: some View {
        VStack(spacing: 0) {
            Divider()
            Button {
                onSelect(selected.sorted().map(SourceItemID.init))
                dismiss()
            } label: {
                Text(selected.isEmpty ? "请先选择照片" : "选好 \(selected.count) 张")
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 28)
            }
            .controlSize(.large)
            .backupPrimaryAction()
            .disabled(selected.isEmpty)
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
        }
        .background(.regularMaterial)
    }
}

private struct PhotoCell: View {
    let asset: PHAsset
    let selected: Bool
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
