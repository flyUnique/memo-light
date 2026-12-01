#if os(macOS)
import BackupCore
@testable import BackupLAN
import BackupSources
import BackupStorage
import Foundation
import Testing

struct BackupReplayTests {
    @Test(arguments: BackupDirection.allCases)
    func reconnectAfterCommitPreservesTheOriginalAndFinishesTheBatch(direction: BackupDirection) async throws {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let library = temporary.appendingPathComponent("Memolight")
        let first = temporary.appendingPathComponent("first.png")
        let next = temporary.appendingPathComponent("next.png")
        let renamed = temporary.appendingPathComponent("renamed.png")
        let firstBytes = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAACklEQVR4nGNgAAIAAAUAAXpeqz8AAAAASUVORK5CYII="))
        let nextBytes = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAYAAAD0In+KAAAADklEQVR4nGP4z8DwHwQBEPgD/U6VwW8AAAAASUVORK5CYII="))
        try firstBytes.write(to: first)
        try nextBytes.write(to: next)
        let repository = try FileBackupRepository(root: library)

        let interrupted = try await send(files: [first, next], to: repository, direction: direction, dropAcknowledgement: true)
        #expect(interrupted.interrupted)
        #expect(interrupted.pending == 2)
        #expect(try await repository.list().records.map(\.photo.displayName) == ["first.png"])

        try FileManager.default.copyItem(at: first, to: renamed)
        let reopened = try FileBackupRepository(root: library)
        let retry = try await send(files: [renamed, next], to: reopened, direction: direction)
        #expect(!retry.interrupted)
        #expect(retry.skipped == 1)
        #expect(retry.stored == 1)
        #expect(retry.failures.isEmpty)
        let inventory = try await reopened.list()
        #expect(inventory.unreadableCount == 0)
        #expect(inventory.records.map(\.photo.displayName) == ["first.png", "next.png"])
        #expect(try inventory.records.map { try Data(contentsOf: $0.fileURL) } == [firstBytes, nextBytes])
        #expect(try Data(contentsOf: first) == firstBytes)
        #expect(try Data(contentsOf: next) == nextBytes)
    }

    private func send(
        files: [URL], to repository: FileBackupRepository, direction: BackupDirection,
        dropAcknowledgement: Bool = false
    ) async throws -> BackupProgress {
        let host = try await LANHost.start(direction: direction, identity: TLSIdentity.generate(), advertise: false)
        async let accepting = host.accept()
        let client = try await LANSession.connect(invitation: host.invitation, endpoint: host.loopbackEndpoint)
        let server = try await accepting
        let sender = server.isSender ? server : client
        let recipient = server.isSender ? client : server
        do {
            async let approval: Void = recipient.approve(
                receiver: repository, onBatchOffer: { $0 == files.count },
                onBatchUpdate: { update in
                    // This callback runs after publication and before the receipt is sent.
                    if dropAcknowledgement, update.stored == 1 { await recipient.disconnect() }
                }
            )
            try await sender.approve()
            try await approval
            try #require(try await sender.beginBatch(count: files.count))
            let source = FilePhotoSource(files: files)
            let progress = await BackupRunner().run(items: source.itemIDs, source: source, receiver: sender)
            if !progress.interrupted { try await sender.finishBatch(failed: progress.failures.count) }
            await sender.disconnect()
            return progress
        } catch {
            await sender.disconnect()
            throw error
        }
    }
}
#endif
