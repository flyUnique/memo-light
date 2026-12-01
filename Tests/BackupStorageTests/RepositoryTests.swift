import BackupCore
import BackupSources
import BackupStorage
import CryptoKit
import Darwin
import Foundation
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

    func testIncompletePNGWithMatchingDescriptorIsNotPublished() async throws {
        let location = temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: location) }
        let repository = try FileBackupRepository(root: location)
        let incomplete = Data(Self.png.prefix(46))
        do {
            _ = try await repository.commit(descriptor(bytes: incomplete), body: TestBody(incomplete))
            XCTFail("an incomplete source file was accepted")
        } catch let error as BackupError {
            XCTAssertEqual(error, .unsupportedFormat)
        }
        let records = try await repository.list().records
        XCTAssertTrue(records.isEmpty)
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

    static let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAACklEQVR4nGNgAAIAAAUAAXpeqz8AAAAASUVORK5CYII=")!
    static let widePNG = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAYAAAD0In+KAAAADklEQVR4nGP4z8DwHwQBEPgD/U6VwW8AAAAASUVORK5CYII=")!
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
