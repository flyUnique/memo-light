#if os(iOS)
import CoreNFC
import Foundation

@MainActor
final class NearbyNFCTag: NSObject, @preconcurrency NFCTagReaderSessionDelegate {
    static var isAvailable: Bool { NFCTagReaderSession.readingAvailable }

    private enum Operation {
        case read, write
    }

    private enum TagContents: Sendable {
        case empty, marked, other
    }

    private enum TagError: LocalizedError {
        case unavailable, busy, timeout, multipleTags, invalidTag, occupied, notWritable, noCapacity, failed

        var errorDescription: String? {
            switch self {
            case .unavailable: "此 iPhone 暂时无法使用 NFC，请查找附近设备或扫描配对码。"
            case .busy: "NFC 正在使用，请稍后重试。"
            case .timeout: "NFC 操作超时，请重试并将 iPhone 靠近标签。"
            case .multipleTags: "检测到多个 NFC 标签，请一次只靠近一个标签。"
            case .invalidTag: "未识别到光影拾记标签，请换一个标签或查找附近设备。"
            case .occupied: "此标签已有内容，请使用空白 NFC 标签。"
            case .notWritable: "此标签无法写入，请使用可写入的空白 NDEF 标签。"
            case .noCapacity: "此标签容量不足，请换一个 NFC 标签。"
            case .failed: "NFC 操作未完成，请将 iPhone 靠近标签后重试。"
            }
        }
    }

    private nonisolated static let marker = "memolight-nearby:1"
    private nonisolated static let textRecordType = Data("T".utf8)
    private var active: (
        reader: NFCTagReaderSession, operation: Operation, continuation: CheckedContinuation<Void, any Error>
    )?
    private var tagTask: Task<Void, Never>?

    func read() async throws {
        try await run(.read)
    }

    func write() async throws {
        try await run(.write)
    }

    private func run(_ operation: Operation) async throws {
        guard Self.isAvailable else { throw TagError.unavailable }
        guard active == nil else { throw TagError.busy }

        // Core NFC delivers the delegate calls on this queue, so they can use the main actor directly.
        guard let reader = NFCTagReaderSession(
            pollingOption: [.iso14443, .iso15693], delegate: self, queue: .main
        ) else { throw TagError.unavailable }

        let readerID = ObjectIdentifier(reader)
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                active = (reader, operation, continuation)
                reader.alertMessage = switch operation {
                case .read: "将 iPhone 顶部靠近光影拾记 NFC 标签。"
                case .write: "将 iPhone 顶部靠近可写入的空白 NDEF 标签。"
                }
                reader.begin()
            }
            try Task.checkCancellation()
        } onCancel: {
            Task { @MainActor in
                guard let reader = self.active?.reader, ObjectIdentifier(reader) == readerID else { return }
                self.finish(reader, result: .failure(CancellationError()))
            }
        }
    }

    func tagReaderSessionDidBecomeActive(_ reader: NFCTagReaderSession) {}

    func tagReaderSession(_ reader: NFCTagReaderSession, didInvalidateWithError error: any Error) {
        finish(reader, result: .failure(Self.displayError(error)), invalidateReader: false)
    }

    func tagReaderSession(_ reader: NFCTagReaderSession, didDetect tags: [NFCTag]) {
        guard let active, active.reader === reader, tagTask == nil, let tag = tags.first else { return }
        guard tags.count == 1 else {
            finish(reader, result: .failure(TagError.multipleTags))
            return
        }
        let operation = active.operation
        tagTask = Task {
            do {
                try await withCheckedThrowingContinuation { continuation in
                    reader.connect(to: tag) { @Sendable error in
                        Self.resume(continuation, error: error)
                    }
                }
                try Task.checkCancellation()
                try await process(tag, operation: operation)
                finish(reader, result: .success(()))
            } catch {
                finish(reader, result: .failure(Self.displayError(error)))
            }
        }
    }

    private func process(_ detectedTag: NFCTag, operation: Operation) async throws {
        let tag: any NFCNDEFTag
        switch detectedTag {
        case .miFare(let value): tag = value
        case .iso15693(let value): tag = value
        case .iso7816(let value): tag = value
        case .feliCa(let value): tag = value
        @unknown default: throw TagError.invalidTag
        }

        // Start Core NFC operations on the main actor. Only value results cross the continuations.
        let (status, capacity): (NFCNDEFStatus, Int) = try await withCheckedThrowingContinuation { continuation in
            tag.queryNDEFStatus { @Sendable status, capacity, error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: (status, capacity)) }
            }
        }
        try Task.checkCancellation()
        guard status == .readOnly || status == .readWrite else {
            throw operation == .read ? TagError.invalidTag : TagError.notWritable
        }

        let contents: TagContents = try await withCheckedThrowingContinuation { continuation in
            tag.readNDEF { @Sendable message, error in
                if (error as? NFCReaderError)?.code == .ndefReaderSessionErrorZeroLengthMessage {
                    continuation.resume(returning: .empty)
                } else if let error {
                    continuation.resume(throwing: error)
                } else if let message {
                    continuation.resume(returning: Self.contents(of: message))
                } else {
                    continuation.resume(throwing: TagError.failed)
                }
            }
        }

        if contents == .marked { return }
        guard operation == .write else { throw TagError.invalidTag }
        guard status == .readWrite else { throw TagError.notWritable }
        guard contents == .empty else { throw TagError.occupied }

        guard let record = NFCNDEFPayload.wellKnownTypeTextPayload(
            string: Self.marker, locale: Locale(identifier: "en")
        ) else { throw TagError.failed }
        let message = NFCNDEFMessage(records: [record])
        guard message.length <= capacity else { throw TagError.noCapacity }
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { continuation in
            tag.writeNDEF(message) { @Sendable error in
                Self.resume(continuation, error: error)
            }
        }
    }

    private nonisolated static func resume(_ continuation: CheckedContinuation<Void, any Error>, error: (any Error)?) {
        if let error { continuation.resume(throwing: error) }
        else { continuation.resume() }
    }

    private nonisolated static func contents(of message: NFCNDEFMessage) -> TagContents {
        if message.records.contains(where: Self.isMarker) { return .marked }
        let empty = message.records.allSatisfy { record in
            record.typeNameFormat == .empty && record.type.isEmpty && record.identifier.isEmpty && record.payload.isEmpty
        }
        return empty ? .empty : .other
    }

    private nonisolated static func isMarker(_ record: NFCNDEFPayload) -> Bool {
        guard record.typeNameFormat == .nfcWellKnown, record.type == textRecordType,
              let status = record.payload.first, status & 0xC0 == 0 else { return false }
        let languageLength = Int(status & 0x3F)
        let content = record.payload.dropFirst()
        guard content.dropFirst(languageLength).elementsEqual(marker.utf8),
              let language = String(bytes: content.prefix(languageLength), encoding: .ascii),
              language.first?.isLetter == true else { return false }
        return language.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
    }

    private func finish(
        _ reader: NFCTagReaderSession, result: Result<Void, any Error>, invalidateReader: Bool = true
    ) {
        guard let active, active.reader === reader else { return }
        self.active = nil
        tagTask?.cancel()
        tagTask = nil

        if invalidateReader {
            switch result {
            case .success:
                reader.alertMessage = active.operation == .read ? "已识别光影拾记标签。" : "光影拾记标签已就绪。"
                reader.invalidate()
            case .failure(let error as TagError):
                reader.invalidate(errorMessage: error.localizedDescription)
            case .failure:
                reader.invalidate()
            }
        }
        active.continuation.resume(with: result)
    }

    private static func displayError(_ error: any Error) -> any Error {
        if error is TagError || error is CancellationError { return error }
        switch (error as? NFCReaderError)?.code {
        case .readerSessionInvalidationErrorUserCanceled: return CancellationError()
        case .readerSessionInvalidationErrorSessionTimeout: return TagError.timeout
        case .readerSessionInvalidationErrorSystemIsBusy: return TagError.busy
        case .readerErrorUnsupportedFeature, .readerErrorSecurityViolation, .readerErrorRadioDisabled:
            return TagError.unavailable
        default: return TagError.failed
        }
    }
}
#endif
