#if targetEnvironment(simulator)
import Photos
import XCTest
@testable import Memolight

final class PhotoSelectionTests: XCTestCase {
    // Run on a simulator with Photos access granted to Memolight and a plain JPEG or PNG imported.
    func testPickerListsEveryAuthorizedStillIncludingPhotosWithNoSubtype() throws {
        try XCTSkipUnless(PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized,
                          "Grant Photos access to the app on the test simulator.")
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        let images = PHAsset.fetchAssets(with: .image, options: options)
        let stills = (0..<images.count).map { images.object(at: $0) }
            .filter { !$0.mediaSubtypes.contains(.photoLive) }
        XCTAssertTrue(stills.contains { $0.mediaSubtypes.isEmpty },
                      "Import a plain static photo on the test simulator to exercise the regression.")
        let picker = IOSPhotoSource.selectableAssets()
        let selected = (0..<picker.count).map { picker.object(at: $0).localIdentifier }
        XCTAssertEqual(Set(selected), Set(stills.map(\.localIdentifier)))
        let dates = (0..<picker.count).compactMap { picker.object(at: $0).creationDate }
        XCTAssertEqual(dates, dates.sorted(by: >))
    }
}
#endif
