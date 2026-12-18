import BackupCore
import BackupSources
import BackupStorage
import CryptoKit
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest

final class RepositoryTests: XCTestCase {
    func testReplayUnderAnotherNamePreservesFirstCopy() async throws {
        let location = temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: location) }
        let first = try FileBackupRepository(root: location)
        let result = try await first.commit(descriptor(name: "first.jpg"), body: TestBody(Self.png))
        XCTAssertEqual(result, .stored)

        let reopened = try FileBackupRepository(root: location)
        let second = try await reopened.commit(descriptor(name: "../../renamed.png"), body: TestBody(Self.png))
        let records = try await reopened.list().records
        XCTAssertEqual(second, .alreadyPresent)
        XCTAssertEqual(records.map(\.photo.displayName), ["first.jpg"])
        XCTAssertEqual(try Data(contentsOf: records[0].fileURL), Self.png)
        XCTAssertEqual(records[0].fileURL.pathExtension, "png")
    }

    func testIncompleteAndInvalidMediaAreNotPublished() async throws {
        let location = temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: location) }
        let repository = try FileBackupRepository(root: location)
        do {
            _ = try await repository.commit(descriptor(), body: TestBody(Self.png.dropLast()))
            XCTFail("a truncated photo was accepted")
        } catch let error as BackupError {
            XCTAssertEqual(error, .integrity)
        }
        let invalid = Data("unrelated bytes".utf8)
        do {
            _ = try await repository.commit(descriptor(bytes: invalid), body: TestBody(invalid))
            XCTFail("unsupported data was accepted")
        } catch let error as BackupError {
            XCTAssertEqual(error, .unsupportedFormat)
        }
        let records = try await repository.list().records
        XCTAssertTrue(records.isEmpty)
        let visible = try FileManager.default.contentsOfDirectory(atPath: location.path)
        XCTAssertEqual(visible.sorted(), [".memolight-format"])
    }

    func testConcurrentCommitsAcrossRepositoryInstancesPublishOnce() async throws {
        let location = temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: location) }
        let first = try FileBackupRepository(root: location)
        let second = try FileBackupRepository(root: location)
        let photo = descriptor()
        async let a = first.commit(photo, body: TestBody(Self.png))
        async let b = second.commit(photo, body: TestBody(Self.png))
        let results = try await [a, b]
        XCTAssertEqual(results.filter { $0 == .stored }.count, 1)
        let records = try await first.list().records
        XCTAssertEqual(records.count, 1)
    }

    func testMalformedPNGWithMatchingDescriptorIsNotPublishedOrPrepared() async throws {
        let location = temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: location) }
        let repository = try FileBackupRepository(root: location)
        let file = temporaryLibrary().appendingPathExtension("jpg")
        defer { try? FileManager.default.removeItem(at: file) }
        let source = FilePhotoSource(files: [file])
        var shortIDAT = Self.png
        shortIDAT[36] -= 1
        var invalidCRC = Self.png
        invalidCRC[51] ^= 1
        let end = Self.png.suffix(12)
        for bytes in [
            Data(Self.png.prefix(46)), shortIDAT, invalidCRC,
            Self.png + Data("extra".utf8), Self.png + end,
            Self.png.prefix(33) + end, Self.png.dropLast() + Data([0])
        ] {
            try bytes.write(to: file)
            do {
                let snapshot = try await source.prepare(source.itemIDs[0])
                snapshot.discard()
                XCTFail("a malformed PNG was prepared for a probe")
            } catch let error as BackupError {
                XCTAssertEqual(error, .unsupportedFormat)
            }
            XCTAssertEqual(try Data(contentsOf: file), bytes)
            do {
                _ = try await repository.commit(descriptor(bytes: bytes), body: TestBody(bytes))
                XCTFail("a malformed PNG was accepted")
            } catch let error as BackupError {
                XCTAssertEqual(error, .unsupportedFormat)
            }
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: location.path), [".memolight-format"])
    }

    func testJPEGRequiresTheMainImageEndMarkerAndPreservesTrailingBytes() async throws {
        let root = temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try FileBackupRepository(root: root)
        let jpeg = Self.jpeg

        // Pad the embedded thumbnail so the main end marker straddles a read boundary.
        let thumbnail = jpeg + Data(repeating: 0, count: photoChunkSize - 3 - 2 * jpeg.count)
        let segmentSize = thumbnail.count + 2
        let appSegment = Data([0xff, 0xef, UInt8(segmentSize >> 8), UInt8(truncatingIfNeeded: segmentSize)]) + thumbnail
        let withThumbnail = jpeg.prefix(2) + appSegment + jpeg.dropFirst(2)
        let truncated = Data(withThumbnail.dropLast(2))
        do {
            _ = try await repository.commit(descriptor(bytes: truncated), body: TestBody(truncated))
            XCTFail("a truncated main JPEG image was accepted")
        } catch let error as BackupError {
            XCTAssertEqual(error, .unsupportedFormat)
        }

        let original = withThumbnail + Data([0x01, 0x02])
        _ = try await repository.commit(descriptor(bytes: original), body: TestBody(original))
        let records = try await repository.list().records
        XCTAssertEqual(records.count, 1)
        let record = try XCTUnwrap(records.first)
        XCTAssertEqual(record.fileURL.pathExtension, "jpg")
        XCTAssertEqual(try Data(contentsOf: record.fileURL), original)
    }

    func testHEICWithTruncatedContainerIsNotPublished() async throws {
        let root = temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try FileBackupRepository(root: root)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(Self.jpeg as CFData, nil))
        let encoded = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(encoded, UTType.heic.identifier as CFString, 1, nil))
        CGImageDestinationAddImageFromSource(destination, source, 0, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let original = encoded as Data
        let truncated = Data(original.dropLast())
        do {
            _ = try await repository.commit(descriptor(bytes: truncated), body: TestBody(truncated))
            XCTFail("a truncated HEIC box was accepted")
        } catch let error as BackupError {
            XCTAssertEqual(error, .unsupportedFormat)
        }
        _ = try await repository.commit(descriptor(bytes: original), body: TestBody(original))
        let records = try await repository.list().records
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(records.first).fileURL), original)
    }

    func testDamagedRecordDoesNotHideHealthyPhotos() async throws {
        let location = temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: location) }
        let repository = try FileBackupRepository(root: location)
        let good = descriptor(name: "good.png")
        let corrupted = String(repeating: "a", count: 64)
        try FileManager.default.createDirectory(
            at: location.appendingPathComponent(corrupted), withIntermediateDirectories: false
        )
        _ = try await repository.commit(good, body: TestBody(Self.png))
        let inventory = try await repository.list()
        XCTAssertEqual(inventory.records.map(\.photo), [good])
        XCTAssertEqual(inventory.unreadableCount, 1)
    }

    func testCancelledInventoryStopsBeforeReadingRecords() async throws {
        let root = temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try FileBackupRepository(root: root)
        let scan = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await repository.list()
        }
        do {
            _ = try await scan.value
            XCTFail("a cancelled scan returned an inventory")
        } catch is CancellationError {}
    }

    func testInventoryRejectsReplacedPhotoAndMetadataSymlinks() async throws {
        let root = temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try FileBackupRepository(root: root)
        let photo = descriptor()
        _ = try await repository.commit(photo, body: TestBody(Self.png))
        let directory = root.appendingPathComponent(photo.digest)
        let first = try await repository.list()
        XCTAssertEqual(first.records.map(\.id), [photo.digest])
        for name in ["photo.png", "metadata.json"] {
            let original = directory.appendingPathComponent(name)
            let moved = root.appendingPathComponent(name)
            try FileManager.default.moveItem(at: original, to: moved)
            try FileManager.default.createSymbolicLink(at: original, withDestinationURL: moved)
            let inventory = try await repository.list()
            XCTAssertTrue(inventory.records.isEmpty)
            XCTAssertEqual(inventory.unreadableCount, 1)
            try FileManager.default.removeItem(at: original)
            try FileManager.default.moveItem(at: moved, to: original)
        }
    }

    func testRepeatedInventoryRereadsChangedMetadataAndReplacedOriginal() async throws {
        let root = temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try FileBackupRepository(root: root)
        let photo = descriptor(name: "first.png")
        _ = try await repository.commit(photo, body: TestBody(Self.png))
        let initial = try await repository.list()
        let first = try XCTUnwrap(initial.records.first)
        XCTAssertEqual(first.fileRevision, BackupFileRevision(readableFile: first.fileURL))
        let metadata = first.fileURL.deletingLastPathComponent().appendingPathComponent("metadata.json")
        let json = try String(contentsOf: metadata, encoding: .utf8)
        try json.replacingOccurrences(of: "first.png", with: "other.png").write(to: metadata, atomically: true, encoding: .utf8)
        try Self.png.write(to: first.fileURL, options: .atomic)
        let refreshed = try await repository.list()
        let second = try XCTUnwrap(refreshed.records.first)
        XCTAssertEqual(second.photo.displayName, "other.png")
        XCTAssertNotEqual(first.fileRevision, second.fileRevision)
        XCTAssertEqual(second.fileRevision, BackupFileRevision(readableFile: first.fileURL))

        try Data().write(to: first.fileURL)
        let damaged = try await repository.list()
        XCTAssertTrue(damaged.records.isEmpty)
        XCTAssertEqual(damaged.unreadableCount, 1)
    }

    func testReopeningClearsAbandonedStageButPreservesLockedStage() throws {
        let location = temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: location) }
        _ = try FileBackupRepository(root: location)
        let abandoned = try createOldStage(in: location)
        let active = try createOldStage(in: location)
        let handle = open(active.path, O_RDONLY | O_DIRECTORY)
        XCTAssertGreaterThanOrEqual(handle, 0)
        defer { close(handle) }
        XCTAssertEqual(flock(handle, LOCK_EX | LOCK_NB), 0)

        _ = try FileBackupRepository(root: location)
        XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: active.path))
    }

    func testRetryAfterLostAcknowledgementSkipsDurableCopy() async throws {
        let location = temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: location) }
        let repository = try FileBackupRepository(root: location)
        let input = location.appendingPathComponent("input.png")
        try Self.png.write(to: input)
        let source = FilePhotoSource(files: [input])
        let items = source.itemIDs
        let runner = BackupRunner()
        let interrupted = await runner.run(items: items, source: source, receiver: LostAcknowledgement(repository))
        XCTAssertEqual(interrupted.pending, 1)
        let retry = await runner.run(items: items, source: source, receiver: repository)
        XCTAssertEqual(retry.skipped, 1)
        XCTAssertEqual(retry.stored, 0)
        XCTAssertEqual(try Data(contentsOf: input), Self.png)
    }

    func testVersionOneLibraryOpensExistingRecordWithoutRewritingIt() async throws {
        let location = temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: location) }
        let photo = descriptor(name: "existing.png")
        let folder = location.appendingPathComponent(photo.digest)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let originalMetadata = try JSONSerialization.data(withJSONObject: [
            "photo": ["digest": photo.digest, "byteCount": photo.byteCount, "displayName": photo.displayName],
            "fileExtension": "png"
        ])
        let metadataURL = folder.appendingPathComponent("metadata.json")
        try originalMetadata.write(to: metadataURL)
        try Self.png.write(to: folder.appendingPathComponent("photo.png"))
        try Data("1\n".utf8).write(to: location.appendingPathComponent(".memolight-format"))

        let repository = try FileBackupRepository(root: location)
        let state = try await repository.probe(photo)
        let inventory = try await repository.list()
        XCTAssertEqual(state, .alreadyPresent)
        XCTAssertEqual(inventory.records.map(\.photo), [photo])
        XCTAssertEqual(try Data(contentsOf: metadataURL), originalMetadata)
    }

    func testProbePreservesAndReportsMalformedPhotosFromAnOlderLibrary() async throws {
        let root = temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try FileBackupRepository(root: root)
        for (ext, bytes) in [("jpg", Data(Self.jpeg.dropLast(2))), ("png", Self.png + Self.png.suffix(12))] {
            let photo = descriptor(name: "old.\(ext)", bytes: bytes)
            let folder = root.appendingPathComponent(photo.digest)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let metadata = try JSONSerialization.data(withJSONObject: [
                "photo": ["digest": photo.digest, "byteCount": photo.byteCount, "displayName": photo.displayName],
                "fileExtension": ext
            ])
            try metadata.write(to: folder.appendingPathComponent("metadata.json"))
            let payload = folder.appendingPathComponent("photo.\(ext)")
            try bytes.write(to: payload)

            do {
                _ = try await repository.probe(photo)
                XCTFail("a malformed legacy photo was acknowledged")
            } catch let error as BackupError {
                XCTAssertEqual(error, .corruptBackup)
            }
            XCTAssertEqual(try Data(contentsOf: payload), bytes)
        }
    }

    func testUnknownLibraryVersionPreservesContents() throws {
        let location = temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: location) }
        try FileManager.default.createDirectory(at: location, withIntermediateDirectories: true)
        let marker = location.appendingPathComponent(".memolight-format")
        let futureVersion = Data("2\n".utf8)
        try futureVersion.write(to: marker)
        XCTAssertThrowsError(try FileBackupRepository(root: location)) { error in
            XCTAssertEqual(error as? BackupError, .incompatibleLibrary)
        }
        XCTAssertEqual(try Data(contentsOf: marker), futureVersion)
    }

    func testOpeningLibraryRequiresARealRootDirectory() throws {
        let base = temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: base) }
        let target = base.appendingPathComponent("existing", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let root = base.appendingPathComponent("Memolight", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: root, withDestinationURL: target)

        XCTAssertThrowsError(try FileBackupRepository(root: root))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty)
    }

    func testOpeningLibraryRequiresItsOwnRegularVersionMarker() throws {
        let root = temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let other = root.appendingPathComponent("other")
        let version = Data("1\n".utf8)
        try version.write(to: other)
        let marker = root.appendingPathComponent(".memolight-format")
        try FileManager.default.createSymbolicLink(at: marker, withDestinationURL: other)

        XCTAssertThrowsError(try FileBackupRepository(root: root))
        XCTAssertEqual(try Data(contentsOf: other), version)
    }

    func testOpenLibraryStopsUsingAReplacedRootDirectory() async throws {
        let base = temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("Memolight", isDirectory: true)
        let repository = try FileBackupRepository(root: root)
        let moved = base.appendingPathComponent("moved", isDirectory: true)
        try FileManager.default.moveItem(at: root, to: moved)
        let replacement = base.appendingPathComponent("replacement", isDirectory: true)
        try FileManager.default.createDirectory(at: replacement, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: root, withDestinationURL: replacement)

        do {
            _ = try await repository.commit(descriptor(), body: TestBody(Self.png))
            XCTFail("stored a photo after the library was replaced")
        } catch BackupError.storage {}
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: replacement.path).isEmpty)
    }

    func testOversizedMetadataIsReportedAsUnreadableAndLeftIntact() async throws {
        let location = temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: location) }
        let repository = try FileBackupRepository(root: location)
        let photo = descriptor()
        _ = try await repository.commit(photo, body: TestBody(Self.png))
        let file = location.appendingPathComponent(photo.digest).appendingPathComponent("metadata.json")
        var oversizedMetadata = try Data(contentsOf: file)
        oversizedMetadata.append(Data(repeating: 0x20, count: 17 * 1024))
        try oversizedMetadata.write(to: file)

        let inventory = try await repository.list()
        XCTAssertTrue(inventory.records.isEmpty)
        XCTAssertEqual(inventory.unreadableCount, 1)
        XCTAssertEqual(try Data(contentsOf: file), oversizedMetadata)
    }

    func testSameSizeCorruptionCannotBeAcknowledgedOrOverwritten() async throws {
        let location = temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: location) }
        let repository = try FileBackupRepository(root: location)
        let photo = descriptor()
        _ = try await repository.commit(photo, body: TestBody(Self.png))
        let file = location.appendingPathComponent(photo.digest).appendingPathComponent("photo.png")
        var corrupt = Self.png
        corrupt[corrupt.startIndex] ^= 1
        try corrupt.write(to: file)

        do {
            _ = try await repository.probe(photo)
            XCTFail("same-size corruption was accepted as an existing copy")
        } catch let error as BackupError {
            XCTAssertEqual(error, .corruptBackup)
        }
        do {
            _ = try await repository.commit(photo, body: TestBody(Self.png))
            XCTFail("a corrupt existing copy was overwritten")
        } catch let error as BackupError {
            XCTAssertEqual(error, .corruptBackup)
        }
        XCTAssertEqual(try Data(contentsOf: file), corrupt)
    }

    func testIdenticalNamesWithDifferentContentsStaySeparateAfterReopen() async throws {
        let location = temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: location) }
        let first = descriptor(name: "same.png")
        let second = descriptor(name: "same.png", bytes: Self.widePNG)
        let repository = try FileBackupRepository(root: location)
        let firstResult = try await repository.commit(first, body: TestBody(Self.png))
        let secondResult = try await repository.commit(second, body: TestBody(Self.widePNG))
        XCTAssertEqual(firstResult, .stored)
        XCTAssertEqual(secondResult, .stored)

        let reopened = try FileBackupRepository(root: location)
        let records = try await reopened.list().records
        XCTAssertEqual(records.map(\.id), [first.digest, second.digest].sorted())
        for record in records {
            let expected = record.id == first.digest ? Self.png : Self.widePNG
            XCTAssertEqual(try Data(contentsOf: record.fileURL), expected)
        }
    }

    func testConcurrentInitializationPublishesCompleteVersionMarker() async throws {
        let location = temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: location) }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<12 {
                group.addTask { _ = try FileBackupRepository(root: location) }
            }
            try await group.waitForAll()
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: location.path)
        XCTAssertEqual(files, [".memolight-format"])
        XCTAssertEqual(try Data(contentsOf: location.appendingPathComponent(".memolight-format")), Data("1\n".utf8))
    }

    private func temporaryLibrary() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    private func createOldStage(in location: URL) throws -> URL {
        let stage = location.appendingPathComponent(".pending-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: stage.path)
        return stage
    }

    private func descriptor(name: String = "sample.png", bytes: Data = RepositoryTests.png) -> PhotoDescriptor {
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        return PhotoDescriptor(digest: digest, byteCount: Int64(bytes.count), displayName: name)
    }

    static let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAAC0lEQVR4nGNgAAIAAAUAAXpeqz8AAAAASUVORK5CYII=")!
    static let widePNG = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAYAAAD0In+KAAAADklEQVR4nGP4z8DwHwQBEPgD/U6VwW8AAAAASUVORK5CYII=")!
    static let jpeg = Data(base64Encoded: "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw8UHRofHh0aHBwgJC4nICIsIxwcKDcpLDAxNDQ0Hyc5PTgyPC4zNDL/wAALCAACAAIBAREA/8QAFAABAAAAAAAAAAAAAAAAAAAAB//EABQQAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQEAAD8AA3//2Q==")!
}

private actor TestBody: PhotoBody {
    var data: Data
    init(_ data: Data) { self.data = data }
    func read(maxBytes: Int) -> Data? {
        guard !data.isEmpty else { return nil }
        let chunk = data.prefix(maxBytes)
        data.removeFirst(chunk.count)
        return Data(chunk)
    }
    func close() { data.removeAll() }
}

private struct LostAcknowledgement: BackupReceiver {
    let repository: FileBackupRepository
    init(_ repository: FileBackupRepository) { self.repository = repository }
    func probe(_ photo: PhotoDescriptor) async throws -> PhotoPresence {
        try await repository.probe(photo)
    }
    func commit(_ photo: PhotoDescriptor, body: any PhotoBody) async throws -> PhotoCommit {
        _ = try await repository.commit(photo, body: body)
        throw BackupError.disconnected
    }
}
