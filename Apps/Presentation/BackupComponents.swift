import BackupCore
import ImageIO
import SwiftUI

enum BackupPalette {
    static let paper = Color(red: 0.965, green: 0.953, blue: 0.922)
    static let surface = Color(red: 1, green: 0.989, blue: 0.961)
    static let ink = Color(red: 0.145, green: 0.173, blue: 0.145)
    static let olive = Color(red: 0.263, green: 0.333, blue: 0.263)
    static let softGreen = Color(red: 0.929, green: 0.941, blue: 0.906)
    static let accent = Color(red: 0.643, green: 0.259, blue: 0.153)
    static let line = Color(red: 0.831, green: 0.819, blue: 0.769)
}

struct BackupDisconnectButton: View {
    let model: BackupModel

    var body: some View {
        let isTransferring = model.isRunning || model.incomingProgress?.isFinished == false
        Button(isTransferring ? "中止并断开" : "断开连接") { model.disconnect() }
            .buttonStyle(.borderless)
            .foregroundStyle(BackupPalette.olive)
            .font(.callout)
    }
}

struct BackupStageTitle: View {
    let title: String
    let icon: String
    let detail: String?

    init(_ title: String, icon: String, detail: String? = nil) {
        self.title = title
        self.icon = icon
        self.detail = detail
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Image(systemName: icon)
                .font(.callout)
                .foregroundStyle(BackupPalette.olive)
                .frame(width: 32, height: 32)
                .background(BackupPalette.paper, in: RoundedRectangle(cornerRadius: 5))
                .accessibilityHidden(true)
            Text(title).font(.system(.title2, design: .serif, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            if let detail {
                Text(detail).font(.callout).foregroundStyle(.secondary)
            }
        }
    }
}

struct BackupProgressBar: View {
    let completed: Int
    let total: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("已处理")
                Spacer()
                Text("\(completed) / \(total)").monospacedDigit()
            }
            .font(.caption)
            ProgressView(value: Double(completed), total: Double(max(1, total)))
                .accessibilityLabel("备份进度")
        }
    }
}

struct BackupCounters: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let stored: Int
    let skipped: Int
    let pending: Int
    let failed: Int

    var body: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 5))
            : AnyLayout(HStackLayout(spacing: 5))
        layout {
            countTile("新增", stored)
            countTile("已备份", skipped)
            countTile("未完成", pending)
            if failed > 0 { countTile("失败", failed) }
        }
    }

    private func countTile(_ label: String, _ value: Int) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.caption).foregroundStyle(BackupPalette.olive)
            Text(value, format: .number).font(.title3.monospacedDigit())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(BackupPalette.paper, in: RoundedRectangle(cornerRadius: 4))
        .accessibilityElement(children: .combine)
    }
}

struct PhotoThumbnail: View {
    let file: URL
    @State private var thumbnail: CGImage?

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Color.secondary.opacity(0.12)
                if let thumbnail {
                    Image(decorative: thumbnail, scale: 1)
                        .resizable()
                        .scaledToFill()
                } else {
                    Image(systemName: "photo")
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
        }
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .task(id: file) {
            let value = await Task.detached(priority: .utility) {
                let accessed = file.startAccessingSecurityScopedResource()
                defer { if accessed { file.stopAccessingSecurityScopedResource() } }
                guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil as CGImage? }
                return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 256
                ] as CFDictionary)
            }.value
            if !Task.isCancelled { thumbnail = value }
        }
    }
}

extension BackupDirection {
    var title: String {
        switch self {
        case .iphoneToMac: "iPhone → Mac"
        case .macToIPhone: "Mac → iPhone"
        }
    }
}
