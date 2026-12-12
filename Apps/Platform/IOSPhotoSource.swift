#if os(iOS)
import BackupCore
import BackupSources
import Foundation
import Photos
import UniformTypeIdentifiers

struct IOSPhotoSource: PhotoSource {
    #if compiler(>=6.2)
    @concurrent
    #endif
    static func selectableAssets() async -> PHFetchResult<PHAsset> {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        // Negate the Live Photo match so Photos also includes assets without any subtype.
        let live = PHAssetMediaSubtype.photoLive.rawValue
        options.predicate = NSPredicate(format: "NOT ((mediaSubtypes & %d) == %d)", live, live)
        return PHAsset.fetchAssets(with: .image, options: options)
    }

    #if compiler(>=6.2)
    @concurrent
    #endif
    static func previewAsset(_ item: SourceItemID) async -> PHAsset? {
        PHAsset.fetchAssets(withLocalIdentifiers: [item.value], options: nil).firstObject
    }

    /// Reconcile an interrupted picker by identity, since the user can change access or add photos in Settings.
    #if compiler(>=6.2)
    @concurrent
    #endif
    static func refresh(_ old: PHFetchResult<PHAsset>, selection: IndexSet) async
        -> (assets: PHFetchResult<PHAsset>, selection: IndexSet) {
        let assets = await selectableAssets()
        return (assets, await remap(selection, from: old, to: assets))
    }

    #if compiler(>=6.2)
    @concurrent
    #endif
    static func remap(_ selection: IndexSet, from old: PHFetchResult<PHAsset>, to assets: PHFetchResult<PHAsset>) async -> IndexSet {
        var selected = IndexSet()
        for index in selection where index < old.count {
            if Task.isCancelled { break }
            let newIndex = autoreleasepool { assets.index(of: old.object(at: index)) }
            if newIndex != NSNotFound { selected.insert(newIndex) }
        }
        return selected
    }

    // Materialize only confirmed indexes. PhotoKit can fetch each asset from disk on first access.
    #if compiler(>=6.2)
    @concurrent
    #endif
    static func itemIDs(in assets: PHFetchResult<PHAsset>, at selection: IndexSet) async throws -> [SourceItemID] {
        var items: [SourceItemID] = []
        items.reserveCapacity(selection.count)
        for index in selection {
            try Task.checkCancellation()
            let identifier = autoreleasepool { assets.object(at: index).localIdentifier }
            items.append(SourceItemID(identifier))
        }
        return items
    }

    func prepare(_ item: SourceItemID) async throws -> PreparedPhoto {
        try Task.checkCancellation()
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: [item.value], options: nil)
        guard let asset = assets.firstObject else {
            throw BackupError.rejected("无法访问这张照片。请检查照片权限并重新选择。")
        }
        guard asset.mediaType == .image, !asset.mediaSubtypes.contains(.photoLive) else {
            throw BackupError.unsupportedFormat
        }
        guard let resource = PHAssetResource.assetResources(for: asset).first(where: { $0.type == .photo }) else {
            throw BackupError.sourceUnavailable
        }
        let type = UTType(resource.uniformTypeIdentifier)
        guard type == .jpeg || type == .heic || type == .png else { throw BackupError.unsupportedFormat }

        let location = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let name = displayName(for: resource)
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = false
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                PHAssetResourceManager.default().writeData(for: resource, toFile: location, options: options) { error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume() }
                }
            }
            try Task.checkCancellation()
            return try PreparedPhoto(ownedSnapshot: location, displayName: name)
        } catch {
            try? FileManager.default.removeItem(at: location)
            if error is CancellationError { throw error }
            throw BackupError.sourceUnavailable
        }
    }

    private func displayName(for resource: PHAssetResource) -> String {
        #if compiler(>=6.4)
        if #available(iOS 27.0, *) { return resource.filename ?? "照片" }
        #endif
        return resource.originalFilename
    }
}
#endif
