import BackupCore
import Foundation

enum LANMessage: Codable, Sendable {
    case checkInvitation(version: Int, id: String, expiresAt: Int64)
    case invitationCurrent(id: String, expiresAt: Int64)
    case hello(version: Int, token: Data)
    case nearbyHello(version: Int, nonce: Data)
    case accepted(version: Int)
    case incompatibleVersion
    case rejectedInvitation
    case expiredInvitation
    case ready(requiresBatch: Bool, commitWindow: ReadyOption<Int>? = nil,
               bodyWindow: ReadyOption<Int>? = nil, bodyStream: ReadyOption<Bool>? = nil)
    case offerBatch(id: UUID, total: Int)
    case batchBusy(id: UUID)
    case batchDecision(id: UUID, accepted: Bool)
    case finishBatch(id: UUID, failed: Int)
    case batchFinished(id: UUID)
    case probe(id: UUID, photo: PhotoDescriptor)
    case presence(id: UUID, result: PhotoPresence)
    case commit(id: UUID, photo: PhotoDescriptor)
    case bodyReceived(id: UUID, offset: Int64)
    case endBody(id: UUID)
    case abortBody(id: UUID)
    case committed(id: UUID, result: PhotoCommit)
    case itemError(id: UUID, failure: LANItemFailure)
}

/// A malformed optional capability must not invalidate the required fields in a v3 ready frame.
struct ReadyOption<Value: Codable & Sendable & Equatable>: Codable, Sendable, Equatable {
    let value: Value?

    init(_ value: Value) { self.value = value }

    init(from decoder: Decoder) throws {
        value = try? decoder.singleValueContainer().decode(Value.self)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(value)
    }
}

extension ReadyOption: ExpressibleByIntegerLiteral where Value == Int {
    init(integerLiteral value: Int) { self.init(value) }
}

struct LANItemFailure: Codable, Sendable {
    enum Code: String, Codable {
        case integrity, unsupportedFormat, corruptBackup, incompatibleLibrary, invalidDescriptor
        case sourceUnavailable, rejected, storage
    }

    let code: Code

    init(_ error: any Error) {
        switch error as? BackupError {
        case .integrity: code = .integrity
        case .unsupportedFormat: code = .unsupportedFormat
        case .corruptBackup: code = .corruptBackup
        case .incompatibleLibrary: code = .incompatibleLibrary
        case .invalidDescriptor: code = .invalidDescriptor
        case .sourceUnavailable: code = .sourceUnavailable
        case .storage: code = .storage
        case nil where error is CocoaError || error is POSIXError: code = .storage
        default: code = .rejected
        }
    }

    func receiverError(webSocket: Bool) -> BackupError {
        guard webSocket, code == .storage else { return error }
        return .storage("网页暂存空间不足。请先下载照片并清空暂存，再重试这一批。批次过大时，请分批发送或改用客户端。")
    }

    var error: BackupError {
        switch code {
        case .integrity: .integrity
        case .unsupportedFormat: .unsupportedFormat
        case .corruptBackup: .corruptBackup
        case .incompatibleLibrary: .incompatibleLibrary
        case .invalidDescriptor: .invalidDescriptor
        case .sourceUnavailable: .sourceUnavailable
        case .rejected: .rejected("接收端未能备份此照片。")
        case .storage: .storage("接收端无法写入备份，请检查存储空间和访问权限。")
        }
    }
}
