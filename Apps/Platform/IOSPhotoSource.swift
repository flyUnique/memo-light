#if os(iOS)
import BackupCore
import BackupSources
import Foundation
import Photos

struct IOSPhotoSource: PhotoSource {
    func prepare(_ item: SourceItemID) async throws -> PreparedPhoto {
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: [item.value], options: nil)
        guard let asset = assets.firstObject, !asset.mediaSubtypes.contains(.photoLive),
              let resource = PHAssetResource.assetResources(for: asset).first(where: { $0.type == .photo })
        else { throw BackupError.unsupportedFormat }

        let location = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let name = resource.originalFilename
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
}
#endif
