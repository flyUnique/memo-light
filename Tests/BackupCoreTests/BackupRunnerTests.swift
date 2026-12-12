import BackupCore
import Foundation
import os
import Testing

struct BackupRunnerTests {
    private static let invalidReads: [(Int, [Data])] = [
        (2, [Data([1])]),
        (1, [Data([1, 2])]),
        (1, [Data(), Data([1])]),
        (photoChunkSize + 1, [Data(repeating: 1, count: photoChunkSize + 1)])
    ]

    @Test(arguments: Self.invalidReads)
    func invalidSnapshotReadFailsBeforeLookup(byteCount: Int, chunks: [Data]) async {
        let source = DeferredSource { _ in
            try PreparedPhoto(
                displayName: "photo.jpg", byteCount: Int64(byteCount),
                open: { ChunkReader(chunks) }, discard: {}
            )
        }
        let receiver = TestReceiver { _ in
            Issue.record("Invalid snapshot reached the receiver")
            return .alreadyPresent
        }
        let result = await BackupRunner().run(items: [SourceItemID("photo")], source: source, receiver: receiver)
        #expect(result.failures == [BackupError.sourceUnavailable.errorDescription])
        #expect(result.skipped == 0)
    }

    @Test
    func liveCountsDeferFailureDetailsUntilTheResultIsFinal() async throws {
        let log = ProgressLog()
        let result = await BackupRunner().run(
            items: [SourceItemID("first"), SourceItemID("second")], source: MemorySource(),
            receiver: TestReceiver { _ in throw BackupError.sourceUnavailable }
        ) { update in
            await log.append(update.displaySnapshot)
        }
        let updates = await log.values
        try #require(updates.count == 3)
        #expect(updates[1].completed == 1 && updates[1].pending == 1)
        #expect(updates[1].failureMessages.count == 1)
        #expect(updates[1].failedIndices.isEmpty)
        #expect(updates[2].failedIndices == [0, 1])
        #expect(updates[2] == result)
    }

    @Test
    func unexpectedFailureIsSanitizedAndReportedOnce() async {
        let source = MemorySource()
        let progress = ProgressLog()
        let receiver = TestReceiver { _ in
            throw NSError(
                domain: "BackupRunnerTests", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "/private/album/test-photo.jpg"]
            )
        }

        let result = await BackupRunner().run(
            items: [SourceItemID("first"), SourceItemID("second")], source: source, receiver: receiver
        ) { update in
            await progress.append(update)
        }

        #expect(result.failures == Array(repeating: "无法备份此照片，请重试。", count: 2))
        #expect(result.failureMessages == ["无法备份此照片，请重试。"])
        let updates = await progress.values
        #expect(updates.map(\.completed) == [0, 1, 2])
        #expect(updates.last == result)
    }

    @Test
    func mixedResultsKeepTypedFailuresAndAvoidOpeningADuplicateForUpload() async {
        let source = MemorySource()
        let progress = ProgressLog()
        let receiver = TestReceiver { photo in
            photo.displayName == "existing" ? .alreadyPresent : .missing
        } publish: { photo, body in
            let bytes = try await body.read(maxBytes: 100)
            #expect(bytes == Data(photo.displayName.utf8))
            #expect(try await body.read(maxBytes: 100) == nil)
            switch photo.displayName {
            case "new": return .stored
            case "race": return .alreadyPresent
            case "unsupported": throw BackupError.unsupportedFormat
            default:
                Issue.record("Unexpected upload for \(photo.displayName)")
                return .stored
            }
        }

        let result = await BackupRunner().run(
            items: ["new", "existing", "race", "unsupported"].map(SourceItemID.init),
            source: source, receiver: receiver
        ) { update in
            await progress.append(update)
        }

        #expect(result.total == 4)
        #expect(result.stored == 1)
        #expect(result.skipped == 2)
        #expect(result.failures == [BackupError.unsupportedFormat.errorDescription])
        #expect(result.failedIndices == [3])
        #expect(result.pending == 0)
        #expect(!result.interrupted)
        let updates = await progress.values
        #expect(updates.map(\.completed) == [0, 1, 2, 3, 4])
        #expect(updates.last == result)
        #expect(source.events.withLock { $0.filter { $0.hasPrefix("existing:") } } == [
            "existing:prepare", "existing:open", "existing:close", "existing:discard"
        ])
    }

    @Test(arguments: [false, true])
    func interruptedCommitClosesReadersAndLeavesUnvisitedItemsPending(cancel: Bool) async {
        let source = MemorySource()
        let progress = ProgressLog()
        let receiver = TestReceiver { _ in .missing } publish: { _, body in
            _ = try await body.read(maxBytes: 2)
            if cancel {
                withUnsafeCurrentTask { $0?.cancel() }
                try Task.checkCancellation()
            }
            throw BackupError.disconnected
        }

        let result = await Task {
            await BackupRunner().run(
                items: ["first", "later"].map(SourceItemID.init), source: source, receiver: receiver
            ) { update in
                await progress.append(update)
            }
        }.value

        #expect(result.interrupted)
        #expect(result.pending == 2)
        #expect(result.failures.isEmpty)
        let updates = await progress.values
        #expect(updates.map(\.interrupted) == [false, true])
        #expect(updates.last == result)
        #expect(source.events.withLock { $0 } == [
            "first:prepare", "first:open", "first:close", "first:open", "first:close", "first:discard"
        ])
    }

    @Test
    func cancellationDuringPreparationDiscardsLateSnapshotWithoutReadingIt() async {
        let memory = MemorySource()
        let (started, startSignal) = AsyncStream<Void>.makeStream()
        let (hold, holdSignal) = AsyncStream<Void>.makeStream()
        let source = DeferredSource { item in
            startSignal.yield(())
            var gate = hold.makeAsyncIterator()
            _ = await gate.next()
            return try memory.prepare(item)
        }
        let receiver = TestReceiver { _ in
            Issue.record("A cancelled source reached the receiver")
            return .alreadyPresent
        }

        let job = Task {
            await BackupRunner().run(items: [SourceItemID("late")], source: source, receiver: receiver)
        }
        var events = started.makeAsyncIterator()
        _ = await events.next()
        job.cancel()
        holdSignal.finish()
        let result = await job.value

        #expect(result.interrupted && result.pending == 1)
        #expect(memory.events.withLock { $0 } == ["late:prepare", "late:discard"])
    }

    @Test
    func twoRecipientsSharePreparationAndHashButReadIndependentBodies() async {
        let source = MemorySource()
        let firstID = UUID()
        let secondID = UUID()
        let selection = BackupRunner.SharedSelection(source: source, recipients: [firstID, secondID])
        let uploads = UploadBarrier()
        let receiver = TestReceiver { _ in .missing } publish: { photo, body in
            await uploads.waitForBoth()
            let bytes = try await body.read(maxBytes: 100)
            let remainder = try await body.read(maxBytes: 100)
            #expect(bytes == Data(photo.displayName.utf8))
            #expect(remainder == nil)
            return .stored
        }
        let items = [SourceItemID("shared")]
        let runner = BackupRunner()
        async let first = runner.run(items: items, selection: selection, recipient: firstID, receiver: receiver, onPhotoProgress: nil)
        async let second = runner.run(items: items, selection: selection, recipient: secondID, receiver: receiver, onPhotoProgress: nil)
        let results = await [first, second]
        #expect(source.events.withLock { $0.last } == "shared:discard")
        await selection.close()

        #expect(results.map(\.stored) == [1, 1])
        let events = source.events.withLock { $0 }
        #expect(events.filter { $0 == "shared:prepare" }.count == 1)
        #expect(events.filter { $0 == "shared:open" }.count == 3)
        #expect(events.filter { $0 == "shared:close" }.count == 3)
        #expect(events.filter { $0 == "shared:discard" }.count == 1)
        #expect(events.last == "shared:discard")
    }

    @Test
    func queuedAndSlowRecipientsOnlyRetainPhotosInTheirLiveWindows() async {
        let source = MemorySource()
        let fastID = UUID()
        let slowID = UUID()
        let queuedID = UUID()
        let selection = BackupRunner.SharedSelection(source: source, recipients: [fastID, slowID, queuedID])
        let started = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let slow = TestReceiver { _ in .missing } publish: { photo, body in
            if photo.displayName == "1" {
                started.continuation.yield(())
                var events = release.stream.makeAsyncIterator()
                _ = await events.next()
            }
            let bytes = try await body.read(maxBytes: 100)
            #expect(bytes == Data(photo.displayName.utf8))
            return .stored
        }
        let ready = TestReceiver { _ in .alreadyPresent }
        let items = (1...24).map { SourceItemID(String($0)) }
        let runner = BackupRunner()
        let slowRun = Task {
            await runner.run(items: items, selection: selection, recipient: slowID, receiver: slow, onPhotoProgress: nil)
        }
        var arrivals = started.stream.makeAsyncIterator()
        _ = await arrivals.next()
        let fast = await runner.run(items: items, selection: selection, recipient: fastID, receiver: ready, onPhotoProgress: nil)
        #expect(fast.skipped == items.count)
        let active = source.events.withLock { $0 }
        #expect(active.filter { $0 == "1:prepare" }.count == 1)
        #expect(active.filter { $0.hasSuffix(":discard") }.count == items.count - 1)
        release.continuation.finish()
        #expect(await slowRun.value.stored == items.count)
        let afterSlow = source.events.withLock { $0 }
        let prepared = afterSlow.filter { $0.hasSuffix(":prepare") }.count
        #expect(afterSlow.filter { $0.hasSuffix(":discard") }.count == prepared)
        let queued = await runner.run(items: items, selection: selection, recipient: queuedID, receiver: ready, onPhotoProgress: nil)
        #expect(queued.skipped == items.count)
        let afterQueued = source.events.withLock { $0 }
        #expect(afterQueued.filter { $0.hasSuffix(":prepare") }.count == prepared + items.count)
        #expect(afterQueued.filter { $0.hasSuffix(":discard") }.count == prepared + items.count)
        await selection.close()
    }

    @Test
    func anOriginalChangedBetweenRecipientsFailsBeforeLookup() async {
        let memory = MemorySource()
        let count = OSAllocatedUnfairLock(initialState: 0)
        let source = DeferredSource { _ in
            let revision = count.withLock { count in
                count += 1
                return count
            }
            return try memory.prepare(SourceItemID("revision-\(revision)"))
        }
        let first = UUID()
        let second = UUID()
        let selection = BackupRunner.SharedSelection(source: source, recipients: [first, second])
        let items = [SourceItemID("selected-file")]
        let runner = BackupRunner()
        let original = await runner.run(items: items, selection: selection, recipient: first,
                                        receiver: TestReceiver { _ in .alreadyPresent }, onPhotoProgress: nil)
        #expect(original.skipped == 1)
        let changed = await runner.run(items: items, selection: selection, recipient: second,
                                       receiver: TestReceiver { _ in
            Issue.record("Changed original reached the receiver")
            return .alreadyPresent
        }, onPhotoProgress: nil)
        #expect(changed.failures.count == 1 && changed.skipped == 0)
        #expect(memory.events.withLock { $0.last } == "revision-2:discard")
        await selection.close()
    }

    @Test
    func cancellationDuringLookupDoesNotOpenAnUploadReader() async {
        let source = MemorySource()
        let receiver = TestReceiver { _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return .missing
        }
        let result = await Task {
            await BackupRunner().run(items: [SourceItemID("looked-up")], source: source, receiver: receiver)
        }.value

        #expect(result.interrupted && result.pending == 1)
        #expect(source.events.withLock { $0 } == [
            "looked-up:prepare", "looked-up:open", "looked-up:close", "looked-up:discard"
        ])
    }

    @Test
    func preparesTheNextGroupDuringUploadAndRechecksIdenticalPhotosAfterCommit() async {
        let memory = MemorySource()
        let upcoming = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let source = DeferredSource { item in
            let snapshot = try memory.prepare(item)
            if item.value == "five" { upcoming.continuation.yield(()) }
            return snapshot
        }
        let receiver = PipelineReceiver(upcoming: upcoming.stream)
        let items = ["one", "two", "one", "four", "five"].map(SourceItemID.init)
        let result = await BackupRunner().run(items: items, source: source, receiver: receiver)

        #expect(result.stored == 4 && result.skipped == 1 && result.failures.isEmpty)
        #expect(await receiver.groups == [["one", "two", "four"], ["five"]])
        #expect(await receiver.serialChecks == ["one"])
        #expect(await receiver.uploads == ["one", "two", "four", "five"])
        #expect(memory.events.withLock { $0.filter { $0.hasSuffix(":discard") }.count } == 5)
    }

    @Test(arguments: [false, true])
    func interruptionKeepsConfirmedProbeOutcomesAndReleasesPreparedSnapshots(duringLookup: Bool) async {
        let source = MemorySource()
        let receiver = InterruptedPipelineReceiver(duringLookup: duringLookup)
        let items = ["one", "two", "three", "four", "five"].map(SourceItemID.init)
        let result = await BackupRunner().run(items: items, source: source, receiver: receiver)

        #expect(result.interrupted)
        #expect(result.skipped == 1 && result.stored == 0 && result.pending == 3)
        #expect(result.failures == [BackupError.corruptBackup.errorDescription])
        #expect(await receiver.uploads == (duringLookup ? [] : ["one"]))
        let events = source.events.withLock { $0 }
        #expect(events.filter { $0.hasSuffix(":prepare") }.count == events.filter { $0.hasSuffix(":discard") }.count)
    }
}

private actor UploadBarrier {
    private var waiting: CheckedContinuation<Void, Never>?

    func waitForBoth() async {
        if let waiting {
            self.waiting = nil
            waiting.resume()
        } else {
            await withCheckedContinuation { waiting = $0 }
        }
    }
}

private actor InterruptedPipelineReceiver: BatchedPhotoProbeReceiver {
    let duringLookup: Bool
    private(set) var uploads: [String] = []

    init(duringLookup: Bool) { self.duringLookup = duringLookup }

    func probeTogether(_ photos: [PhotoDescriptor]) -> PhotoProbeResults {
        #expect(photos.count == photoProbeGroupLimit)
        var replies: [Result<PhotoPresence, BackupError>] = [.success(.missing), .success(.alreadyPresent), .failure(.corruptBackup)]
        if !duringLookup { replies.append(.success(.missing)) }
        return PhotoProbeResults(replies: replies, interrupted: duringLookup)
    }

    func probe(_ photo: PhotoDescriptor) -> PhotoPresence {
        Issue.record("Unexpected serial probe")
        return .missing
    }

    func commit(_ photo: PhotoDescriptor, body: any PhotoBody) throws -> PhotoCommit {
        uploads.append(photo.displayName)
        throw BackupError.disconnected
    }
}

private actor PipelineReceiver: BatchedPhotoProbeReceiver {
    let upcoming: AsyncStream<Void>
    private(set) var groups: [[String]] = []
    private(set) var serialChecks: [String] = []
    private(set) var uploads: [String] = []

    init(upcoming: AsyncStream<Void>) { self.upcoming = upcoming }

    func probeTogether(_ photos: [PhotoDescriptor]) -> PhotoProbeResults {
        groups.append(photos.map(\.displayName))
        return PhotoProbeResults(replies: photos.map { _ in .success(.missing) })
    }

    func probe(_ photo: PhotoDescriptor) -> PhotoPresence {
        serialChecks.append(photo.displayName)
        return uploads.contains(photo.displayName) ? .alreadyPresent : .missing
    }

    func commit(_ photo: PhotoDescriptor, body: any PhotoBody) async throws -> PhotoCommit {
        if uploads.isEmpty {
            let prepared = await withTaskGroup(of: Bool.self) { tasks in
                tasks.addTask { [upcoming] in
                    var events = upcoming.makeAsyncIterator()
                    return await events.next() != nil
                }
                tasks.addTask {
                    try? await Task.sleep(for: .seconds(2))
                    return false
                }
                defer { tasks.cancelAll() }
                return await tasks.next() ?? false
            }
            #expect(prepared)
        }
        #expect(try await body.read(maxBytes: photoChunkSize) == Data(photo.displayName.utf8))
        uploads.append(photo.displayName)
        return .stored
    }
}

private struct DeferredSource: PhotoSource {
    let load: @Sendable (SourceItemID) async throws -> PreparedPhoto

    func prepare(_ item: SourceItemID) async throws -> PreparedPhoto { try await load(item) }
}

private actor ChunkReader: PhotoBody {
    private var chunks: ArraySlice<Data>

    init(_ chunks: [Data]) { self.chunks = chunks[...] }

    func read(maxBytes: Int) -> Data? { chunks.popFirst() }

    func close() {}
}

private actor ProgressLog {
    private(set) var values: [BackupProgress] = []

    func append(_ value: BackupProgress) {
        values.append(value)
    }
}

private struct TestReceiver: BackupReceiver {
    let lookup: @Sendable (PhotoDescriptor) throws -> PhotoPresence
    let publish: @Sendable (PhotoDescriptor, any PhotoBody) async throws -> PhotoCommit

    init(
        lookup: @escaping @Sendable (PhotoDescriptor) throws -> PhotoPresence,
        publish: @escaping @Sendable (PhotoDescriptor, any PhotoBody) async throws -> PhotoCommit = { _, _ in
            Issue.record("Unexpected upload")
            return .stored
        }
    ) {
        self.lookup = lookup
        self.publish = publish
    }

    func probe(_ photo: PhotoDescriptor) throws -> PhotoPresence { try lookup(photo) }

    func commit(_ photo: PhotoDescriptor, body: any PhotoBody) async throws -> PhotoCommit {
        try await publish(photo, body)
    }
}

private struct MemorySource: PhotoSource {
    let events = OSAllocatedUnfairLock(initialState: [String]())

    func prepare(_ item: SourceItemID) throws -> PreparedPhoto {
        let name = item.value
        let data = Data(name.utf8)
        events.withLock { $0.append("\(name):prepare") }
        return try PreparedPhoto(
            displayName: name,
            byteCount: Int64(data.count),
            open: {
                events.withLock { $0.append("\(name):open") }
                return MemoryReader(data: data) { events.withLock { $0.append("\(name):close") } }
            },
            discard: { events.withLock { $0.append("\(name):discard") } }
        )
    }
}

private actor MemoryReader: PhotoBody {
    private var data: Data
    private let onClose: @Sendable () -> Void

    init(data: Data, onClose: @escaping @Sendable () -> Void) {
        self.data = data
        self.onClose = onClose
    }

    func read(maxBytes: Int) -> Data? {
        guard !data.isEmpty else { return nil }
        let count = min(maxBytes, data.count)
        let chunk = Data(data.prefix(count))
        data.removeFirst(count)
        return chunk
    }

    func close() { onClose() }
}
