import BackupCore
import BackupStorage
import ImageIO
import SwiftUI

enum BackupPalette {
    static let canvas = Color("Canvas")
    static let surface = Color("Surface")
    static let ink = Color("Ink")
    static let muted = Color("Muted")
    static let line = Color("Line")
    static let accent = Color("Accent")
    static let actionFill = Color(red: 87 / 255, green: 73 / 255, blue: 197 / 255)
    static let accentSoft = Color("AccentSoft")
    static let success = Color("Success")
    static let warning = Color("Warning")
    static let sidebar = Color(red: 29 / 255, green: 33 / 255, blue: 57 / 255)
}

extension View {
    func backupPrimaryAction() -> some View {
        buttonStyle(.borderedProminent).tint(BackupPalette.actionFill)
    }

    func backupPanel() -> some View {
        self
            .padding(22)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(BackupPalette.surface, in: RoundedRectangle(cornerRadius: 18))
            .overlay {
                RoundedRectangle(cornerRadius: 18).strokeBorder(BackupPalette.line, lineWidth: 0.75)
                    .allowsHitTesting(false)
            }
    }
}

struct BackupDisconnectButton: View {
    let model: BackupModel

    var body: some View {
        let isTransferring = model.isRunning || model.incomingProgress?.isFinished == false
        Button(isTransferring ? "中止并断开" : "断开连接") { model.disconnect() }
            .buttonStyle(.borderless)
            .foregroundStyle(BackupPalette.muted)
            .font(.callout)
            .accessibilityHint("重新配对后可以继续备份。")
    }
}

struct BackupStageTitle<Accessory: View>: View {
    let title: String
    let icon: String
    let detail: String?
    let accessory: Accessory

    init(_ title: String, icon: String, detail: String? = nil,
         @ViewBuilder accessory: () -> Accessory = { EmptyView() }) {
        self.title = title
        self.icon = icon
        self.detail = detail
        self.accessory = accessory()
    }

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon)
                .font(.title3.weight(.semibold))
                .foregroundStyle(BackupPalette.accent)
                .frame(width: 44, height: 44)
                .background(BackupPalette.accentSoft, in: RoundedRectangle(cornerRadius: 13))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.title2.weight(.bold)).foregroundStyle(BackupPalette.ink)
                    .accessibilityAddTraits(.isHeader)
                if let detail {
                    Text(detail).font(.callout).foregroundStyle(BackupPalette.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                accessory
            }
        }
    }
}

struct BackupProgressBar: View {
    let completed: Int
    let total: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("已处理").foregroundStyle(BackupPalette.muted)
                Spacer()
                Text("\(completed) / \(total)").monospacedDigit().fontWeight(.semibold)
            }
            .font(.callout)
            ProgressView(value: Double(completed), total: Double(max(1, total)))
                .tint(BackupPalette.accent)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("备份进度")
        .accessibilityValue("已处理 \(completed) 张，共 \(total) 张")
    }
}

struct BackupCounters: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let stored: Int
    let skipped: Int
    let pending: Int
    let failed: Int

    var body: some View {
        let columns = [GridItem(.adaptive(minimum: dynamicTypeSize.isAccessibilitySize ? 145 : 84),
                                spacing: 8, alignment: .leading)]
        LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
            tile("新增", stored, tone: BackupPalette.success)
            tile("已备份", skipped, tone: BackupPalette.ink)
            tile("未完成", pending, tone: BackupPalette.ink)
            if failed > 0 { tile("失败", failed, tone: BackupPalette.warning) }
        }
    }

    private func tile(_ label: String, _ value: Int, tone: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(value, format: .number).font(.title2.weight(.bold)).monospacedDigit().foregroundStyle(tone)
            Text(label).font(.caption).foregroundStyle(BackupPalette.muted)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(BackupPalette.canvas, in: RoundedRectangle(cornerRadius: 11))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label) \(value) 张")
    }
}

struct PhotoThumbnail: View {
    let file: URL
    var expectedRevision: BackupFileRevision? = nil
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
        .task(id: file, priority: .utility) {
            thumbnail = nil
            let value = await FileThumbnailLoader.shared.image(for: file, expectedRevision: expectedRevision)
            if !Task.isCancelled { thumbnail = value }
        }
        .onDisappear { thumbnail = nil }
    }
}

// Serialize decodes so a fast scroll cannot start an unbounded number of ImageIO jobs.
actor FileThumbnailLoader {
    static let shared = FileThumbnailLoader()
    private let cache = NSCache<NSURL, Entry>()

    init() {
        cache.totalCostLimit = 24 * 1024 * 1024
    }

    func image(for file: URL, expectedRevision: BackupFileRevision? = nil) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let accessed = file.startAccessingSecurityScopedResource()
        defer { if accessed { file.stopAccessingSecurityScopedResource() } }
        guard let revision = BackupFileRevision(readableFile: file),
              expectedRevision == nil || expectedRevision == revision else { return nil }
        let cacheable = BackupFileRevision.supportsCaching(at: file)
        if cacheable, let entry = cache.object(forKey: file as NSURL), entry.revision == revision { return entry.image }
        guard let source = CGImageSourceCreateWithURL(file as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: 480
              ] as CFDictionary),
              !Task.isCancelled, BackupFileRevision(readableFile: file) == revision else { return nil }
        if cacheable {
            cache.setObject(Entry(revision, image), forKey: file as NSURL, cost: image.bytesPerRow * image.height)
        }
        return image
    }

    private final class Entry {
        let revision: BackupFileRevision
        let image: CGImage
        init(_ revision: BackupFileRevision, _ image: CGImage) {
            self.revision = revision
            self.image = image
        }
    }
}
