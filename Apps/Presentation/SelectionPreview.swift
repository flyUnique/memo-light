import BackupCore
import SwiftUI
#if os(iOS)
import Photos
#endif

/// Show just the first item inline. The rest are resolved lazily, from the same selection as the action.
struct SelectionPreview: View {
    let selection: BackupModel.Selection
    var failedIndices: [Int] = []
    var previous = false
    @State private var expanded = false
    @State private var showFailures = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            DisclosureGroup(isExpanded: $expanded) {
                if expanded { grid(indices: selection.items.indices) }
            } label: {
                HStack(spacing: 10) {
                    if !expanded, !selection.items.isEmpty {
                        thumbnail(at: 0).frame(width: 58, height: 48)
                    }
                    Text(previous ? "上次发送 · \(selection.items.count) 张" : "查看已选 · \(selection.items.count) 张")
                        .font(.subheadline.weight(.medium))
                }
                .frame(minHeight: 44)
            }
            if !failedIndices.isEmpty {
                DisclosureGroup("查看失败项（\(failedIndices.count) 张）", isExpanded: $showFailures) {
                    if showFailures { grid(indices: failedIndices.sorted()) }
                }
                .font(.callout)
            }
        }
    }

    private func grid<Indices: RandomAccessCollection>(indices: Indices) -> some View where Indices.Element == Int {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 88), spacing: 10)], spacing: 12) {
            ForEach(indices, id: \.self) { index in
                VStack(alignment: .leading, spacing: 5) {
                    thumbnail(at: index).frame(height: 84)
                    Text("第 \(index + 1) 张").font(.caption)
                    #if os(macOS)
                    if selection.files.indices.contains(index) {
                        let name = selection.files[index].lastPathComponent
                        Text(verbatim: name).font(.caption).lineLimit(1).truncationMode(.middle).help(name)
                    }
                    #endif
                }
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.vertical, 6)
    }

    @ViewBuilder private func thumbnail(at index: Int) -> some View {
        #if os(macOS)
        if selection.files.indices.contains(index) {
            let file = selection.files[index]
            PhotoThumbnail(file: file).accessibilityLabel(file.lastPathComponent).help(file.lastPathComponent)
        }
        #else
        SelectedPhotoThumbnail(item: selection.items[index])
        #endif
    }
}

#if os(iOS)
private struct SelectedPhotoThumbnail: View {
    let item: SourceItemID
    @State private var asset: PHAsset?

    var body: some View {
        Group {
            if let asset {
                PhotoCell(asset: asset, selected: false, showsIndicator: false)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(asset.selectionLabel)
            } else {
                Image(systemName: "photo").accessibilityLabel("暂无预览")
            }
        }
        .task(id: item) {
            asset = nil
            let result = await IOSPhotoSource.previewAsset(item)
            if !Task.isCancelled { asset = result }
        }
    }
}
#endif
