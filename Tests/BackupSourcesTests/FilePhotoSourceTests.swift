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
