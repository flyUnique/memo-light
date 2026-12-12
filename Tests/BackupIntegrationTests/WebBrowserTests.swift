#if os(macOS)
import BackupCore
@testable import BackupLAN
import BackupSources
import BackupStorage
import Foundation
import Security
import Testing

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["MEMOLIGHT_TEST_WEB"] == "1"))
struct WebBrowserTests {
    @Test(.timeLimit(.minutes(1)))
    func browserCanDeclineDownloadUploadAndReplayOnOnePairing() async throws {
        let benchmark = ProcessInfo.processInfo.environment["MEMOLIGHT_WEB_BENCHMARK"] == "1"
        try await run(benchmark ? .benchmark : .review)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEMOLIGHT_WEB_BENCHMARK"] != "1"), .timeLimit(.minutes(1)))
    func mixedBatchAndInterruptedReturnKeepVerifiedPhotos() async throws {
        try await run(.interrupted)
    }

    private enum Exercise: String { case benchmark, review, interrupted }

    private func run(_ exercise: Exercise) async throws {
        let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try FileBackupRepository(root: root.appendingPathComponent("Library"))
        // Use the same valid JPEG in both directions. Full frames plus a tail, with no private fixtures.
        let benchmark = exercise == .benchmark
        let assets = project.appendingPathComponent("Prototype/assets")
        var download = assets.appendingPathComponent("lighthouse.jpg")
        var upload = assets.appendingPathComponent("lake.jpg")
        if benchmark {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            var jpeg = try Data(contentsOf: upload)
            let segment = Data([0xff, 0xe8, 0xff, 0xfe]) + Data(count: 65532)
            var padding = Data()
            for _ in 0..<256 { padding.append(segment) }
            jpeg.insert(contentsOf: padding, at: 2)
            download = root.appendingPathComponent("large.jpg")
            try jpeg.write(to: download)
            upload = download
        }
        let identity = try TLSIdentity.generate()
        let host = try await LANHost.startWeb(identity: identity, network: .loopback)
        var certificate: SecCertificate?
        try #require(SecIdentityCopyCertificate(identity.identity, &certificate) == errSecSuccess)
        let der = SecCertificateCopyData(try #require(certificate)) as Data
        let link = try #require(host.webURL)
        let input = Pipe()
        let output = Pipe()
        let browser = Process()
        browser.currentDirectoryURL = project
        browser.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        browser.arguments = ["node", "scripts/test-web-transfer.mjs"]
        browser.standardInput = input
        browser.standardOutput = output
        let status = AsyncStream<Int32>.makeStream()
        browser.terminationHandler = { process in
            status.continuation.yield(process.terminationStatus)
            status.continuation.finish()
            Task { await host.cancel() }
        }
        try browser.run()
        defer { if browser.isRunning { browser.terminate() } }
        var setup = ["url": link.absoluteString, "certificate": der.base64EncodedString()]
        if benchmark { setup["sample"] = download.path }
        else { setup["exercise"] = exercise.rawValue }
        try input.fileHandleForWriting.write(contentsOf: JSONEncoder().encode(setup))
        try input.fileHandleForWriting.close()
        let session = try await host.accept()
        let receipts = AsyncStream<LANBatchUpdate>.makeStream()
        let monitor = Task {
            await session.waitForDisconnect()
            receipts.continuation.finish()
        }
        defer { monitor.cancel() }
        do {
            try await session.approve(receiver: library, onBatchOffer: { $0 == (exercise == .interrupted ? 4 : 1) }) { update in
                if update.isFinished { receipts.continuation.yield(update) }
            }
            if exercise == .interrupted {
                try await checkInterruptedBatch(session, receipts: receipts.stream, library: library, assets: assets)
            } else {
                try await checkRoundTrip(session, receipts: receipts.stream, library: library,
                                         download: download, upload: upload, benchmark: benchmark)
            }
            var statuses = status.stream.makeAsyncIterator()
            #expect(await statuses.next() == 0)
            let report = try output.fileHandleForReading.readToEnd() ?? Data()
            #expect(String(decoding: report, as: UTF8.self).contains("Browser transfer passed"))
            if benchmark {
                let measurements = String(decoding: report, as: UTF8.self).split(separator: "\n")
                    .filter { $0.hasPrefix("Web timing ") }
                try #require(measurements.count == 1)
                var usage = rusage()
                getrusage(RUSAGE_SELF, &usage)
                print("\(measurements[0]) hostMaxRSS=\(usage.ru_maxrss)")
            }
        } catch {
            await session.disconnect()
            throw error
        }
        await session.disconnect()
    }

    private func checkInterruptedBatch(
        _ session: LANSession, receipts: AsyncStream<LANBatchUpdate>, library: FileBackupRepository, assets: URL
    ) async throws {
        var updates = receipts.makeAsyncIterator()
        let first = try #require(await updates.next())
        #expect(first.stored == 2 && first.skipped == 1 && first.failed == 1 && first.pending == 0)
        let retry = try #require(await updates.next())
        #expect(retry.stored == 0 && retry.skipped == 3 && retry.failed == 1 && retry.pending == 0)
        let inventory = try await library.list()
        #expect(inventory.unreadableCount == 0 && inventory.records.count == 2)
        let expected = try ["lake.jpg", "coast.jpg"].map { try Data(contentsOf: assets.appendingPathComponent($0)) }
        let actual = try inventory.records.map { try Data(contentsOf: $0.fileURL) }
        #expect(Set(actual) == Set(expected))

        // Disconnect after the first photo's receipt, before the second photo or the batch acknowledgment.
        try #require(try await session.beginBatch(count: 2))
        let source = FilePhotoSource(files: [assets.appendingPathComponent("lighthouse.jpg")])
        let result = await BackupRunner().run(items: source.itemIDs, source: source, receiver: session)
        try #require(result.stored == 1 && !result.interrupted)
        await session.disconnect()
    }

    private func checkRoundTrip(
        _ session: LANSession, receipts: AsyncStream<LANBatchUpdate>, library: FileBackupRepository,
        download: URL, upload: URL, benchmark: Bool
    ) async throws {
        try #require(try await session.beginBatch(count: 2) == false)
        try #require(try await session.beginBatch(count: 1))
        let source = FilePhotoSource(files: [download])
        let result = await BackupRunner().run(items: source.itemIDs, source: source, receiver: session)
        try #require(result.stored == 1 && !result.interrupted)
        try await session.finishBatch(failed: 0)
        if benchmark {
            try #require(try await session.beginBatch(count: 1))
            let duplicate = await BackupRunner().run(items: source.itemIDs, source: source, receiver: session)
            try #require(duplicate.skipped == 1 && !duplicate.interrupted)
            try await session.finishBatch(failed: 0)
        }

        var updates = receipts.makeAsyncIterator()
        let first = try #require(await updates.next())
        let replay = try #require(await updates.next())
        #expect(first.stored == 1 && replay.skipped == 1)
        if !benchmark { try #require(try await session.beginBatch(count: 2) == false) }
        let records = try await library.list().records
        let record = try #require(records.first)
        #expect(records.count == 1)
        let sample = try Data(contentsOf: upload)
        #expect(try Data(contentsOf: record.fileURL) == sample)
    }
}
#endif
