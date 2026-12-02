import CoreBluetooth
import Foundation

enum NearbyBluetoothError: LocalizedError {
    case permissionDenied
    case poweredOff
    case unsupported
    case busy
    case noDevices
    case timedOut
    case invalidOffer
    case connectionFailed

    var errorDescription: String? { message }

    var message: String {
        switch self {
        case .permissionDenied: "请在系统设置中允许光影拾记使用蓝牙。"
        case .poweredOff: "请打开蓝牙后重试。"
        case .unsupported: "此设备无法使用附近蓝牙。"
        case .busy: "已有其他邀请在等待附近设备连接。"
        case .noDevices: "暂未发现设备。请在另一台设备开启附近配对或蓝牙配对，然后重试。"
        case .timedOut: "附近蓝牙连接已超时，请重试。"
        case .invalidOffer: "无法读取附近配对邀请，请在发出邀请的设备上重新开启配对。"
        case .connectionFailed: "附近蓝牙连接失败，请让设备靠近后重试。"
        }
    }

    init?(state: CBManagerState) {
        switch state {
        case .unauthorized: self = .permissionDenied
        case .poweredOff: self = .poweredOff
        case .unsupported: self = .unsupported
        case .unknown, .resetting, .poweredOn: return nil
        @unknown default: self = .connectionFailed
        }
    }
}

@MainActor
enum NearbyBluetooth {
    static let serviceUUID = CBUUID(string: "7AB491DF-A2D9-46ED-8BA5-0B6929C57064")
    static let offerUUID = CBUUID(string: "7AB491DF-A2D9-46ED-8BA5-0B6929C57065")

    static func isValidOfferData(_ data: Data) -> Bool {
        !data.isEmpty && data.count <= 256 && data.allSatisfy { (0x21...0x7e).contains($0) }
    }

    static func deadline(after duration: Duration, _ action: @escaping @MainActor () -> Void) -> Task<Void, Never> {
        Task {
            do { try await Task.sleep(for: duration) } catch { return }
            action()
        }
    }
}
