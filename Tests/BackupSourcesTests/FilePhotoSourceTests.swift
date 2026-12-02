import BackupCore
import BackupSources
import Foundation
import Testing

struct FilePhotoSourceTests {
    @Test
    func unavailableFileReturnsADomainError() async throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = FilePhotoSource(files: [missing])
        let item = try #require(source.itemIDs.first)

        await #expect(throws: BackupError.sourceUnavailable) {
            try await source.prepare(item)
        }
    }

    @Test
    func fileSelectionPreservesOrderAndResolvesOnlyIssuedIDs() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let names = ["last.png", "first.png"]
        let files = names.map { folder.appendingPathComponent($0) }
        for file in files { try Data([1]).write(to: file) }
        let source = FilePhotoSource(files: files)
        for (id, name) in zip(source.itemIDs, names) {
            let photo = try await source.prepare(id)
            defer { photo.discard() }
            #expect(photo.displayName == name)
        }
        for invalid in ["-1", "2", "00", "+0", "some-id"] {
            await #expect(throws: BackupError.sourceUnavailable) {
                try await source.prepare(SourceItemID(invalid))
            }
        }
    }

    @Test
    func stableSnapshotSurvivesSourceChangesAndOwnsOnlyItsCopy() async throws {
        let original = Data("photo-original".utf8)
        let changed = Data("photo-changed".utf8)
        let selected = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jpg")
        try original.write(to: selected)
        defer { try? FileManager.default.removeItem(at: selected) }
        let source = FilePhotoSource(files: [selected])
        let item = try #require(source.itemIDs.first)
        let snapshot = try await source.prepare(item)
        defer { snapshot.discard() }
        try changed.write(to: selected)

        #expect(snapshot.displayName == selected.lastPathComponent)
        #expect(snapshot.byteCount == original.count)
        let first = try snapshot.open()
        #expect(try await first.read(maxBytes: 5) == Data("photo".utf8))
        let second = try snapshot.open()
        #expect(try await second.read(maxBytes: 64) == original)
        #expect(try await second.read(maxBytes: 64) == nil)
        await first.close()
        await second.close()
        await #expect(throws: BackupError.sourceUnavailable) { try await first.read(maxBytes: 1) }

        snapshot.discard()
        #expect(throws: BackupError.sourceUnavailable) { try snapshot.open() }
        #expect(try Data(contentsOf: selected) == changed)
    }
}
