import BackupCore
import Foundation

enum LANMessage: Codable, Sendable {
    case hello(version: Int, token: Data)
    case nearbyHello(version: Int, nonce: Data)
    case accepted(version: Int)
    case incompatibleVersion
    case rejectedInvitation
    case expiredInvitation
    case ready(requiresBatch: Bool)
    case offerBatch(id: UUID, total: Int)
    case batchBusy(id: UUID)
    case batchDecision(id: UUID, accepted: Bool)
    case finishBatch(id: UUID, failed: Int)
    case batchFinished(id: UUID)
    case probe(id: UUID, photo: PhotoDescriptor)
    case presence(id: UUID, result: PhotoPresence)
    case commit(id: UUID, photo: PhotoDescriptor)
    case endBody(id: UUID)
    case abortBody(id: UUID)
    case committed(id: UUID, result: PhotoCommit)
    case itemError(id: UUID, failure: LANItemFailure)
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
