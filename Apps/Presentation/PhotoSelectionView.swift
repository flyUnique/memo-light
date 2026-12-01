#if os(iOS)
import BackupCore
import Photos
import SwiftUI

struct PhotoSelectionView: View {
    @Environment(\.dismiss) private var dismiss
    let assets: PHFetchResult<PHAsset>
    let onSelect: ([SourceItemID]) -> Void
    @State private var selected: Set<String> = []
    private let columns = [GridItem(.adaptive(minimum: 95), spacing: 4)]

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: columns, spacing: 4) {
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
            .overlay {
                if assets.count == 0 {
                    ContentUnavailableView("没有可用照片", systemImage: "photo.on.rectangle")
                }
            }
            .navigationTitle("选择原件")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button(selected.count == assets.count ? "取消全选" : "全选") {
                        if selected.count == assets.count {
                            selected.removeAll()
                        } else {
                            selected = Set((0..<assets.count).map { assets.object(at: $0).localIdentifier })
                        }
                    }
                    .disabled(assets.count == 0)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("选好 \(selected.count) 张") {
                        onSelect(selected.sorted().map(SourceItemID.init))
                        dismiss()
                    }
                    .disabled(selected.isEmpty)
                }
            }
        }
    }
}

private struct PhotoCell: View {
    let asset: PHAsset
    let selected: Bool
    @State private var image: UIImage?
    @State private var request: PHImageRequestID?

    var body: some View {
        Color.secondary.opacity(0.12)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image {
                    GeometryReader { proxy in
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                            .frame(width: proxy.size.width, height: proxy.size.height)
                            .clipped()
                    }
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.white, .blue)
                        .padding(6)
                }
            }
            .onAppear {
                let options = PHImageRequestOptions()
                options.isNetworkAccessAllowed = false
                request = PHImageManager.default().requestImage(
                    for: asset, targetSize: CGSize(width: 240, height: 240),
                    contentMode: .aspectFill, options: options
                ) { result, _ in
                    Task { @MainActor in if let result { image = result } }
                }
            }
            .onDisappear {
                if let request { PHImageManager.default().cancelImageRequest(request) }
            }
            .clipped()
    }
}
#endif
