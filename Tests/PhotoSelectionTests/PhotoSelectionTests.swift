#if targetEnvironment(simulator)
import Photos
import XCTest
@testable import Memolight

final class PhotoSelectionTests: XCTestCase {
    // Run on a simulator with Photos access granted to the app and a plain JPEG or PNG imported.
    func testPickerListsEveryAuthorizedStillIncludingPhotosWithNoSubtype() async throws {
        var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .notDetermined, ProcessInfo.processInfo.environment["MEMOLIGHT_REQUEST_PHOTOS"] == "1" {
            status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
        try XCTSkipUnless(status == .authorized,
                          "Grant full Photos access on the test simulator (PHAuthorizationStatus \(status.rawValue)).")
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        let images = PHAsset.fetchAssets(with: .image, options: options)
        let stills = (0..<images.count).map { images.object(at: $0) }
            .filter { !$0.mediaSubtypes.contains(.photoLive) }
        XCTAssertTrue(stills.contains { $0.mediaSubtypes.isEmpty },
                      "Import a plain static photo on the test simulator to exercise the regression.")
        let picker = await IOSPhotoSource.selectableAssets()
        let selected = (0..<picker.count).map { picker.object(at: $0).localIdentifier }
        XCTAssertEqual(Set(selected), Set(stills.map(\.localIdentifier)))
        let dates = (0..<picker.count).compactMap { picker.object(at: $0).creationDate }
        XCTAssertEqual(dates, dates.sorted(by: >))

        var selection = IndexSet(integersIn: 0..<picker.count)
        if picker.count > 1 { selection.remove(1) }
        let confirmed = try await IOSPhotoSource.itemIDs(in: picker, at: selection)
        XCTAssertEqual(confirmed.map(\.value), selection.map { selected[$0] })
        let refreshed = await IOSPhotoSource.refresh(picker, selection: selection)
        let restored = try await IOSPhotoSource.itemIDs(in: refreshed.assets, at: refreshed.selection)
        XCTAssertEqual(confirmed, restored)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await IOSPhotoSource.itemIDs(in: picker, at: selection)
        }
        do {
            _ = try await cancelled.value
            XCTFail("A cancelled confirmation must not return a new batch.")
        } catch is CancellationError {}
    }
}
#endif
