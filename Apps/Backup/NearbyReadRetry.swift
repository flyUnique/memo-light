/// One extra GATT read, only while selecting. The old connection must close before reconnecting.
enum NearbyReadRetry {
    enum Action { case disconnect, connect, ignore, stop }

    case initial, releasing, retry

    init() { self = .initial }

    var isReading: Bool { self != .releasing }

    mutating func fail() -> Action {
        switch self {
        case .initial:
            self = .releasing
            return .disconnect
        case .releasing: return .ignore
        case .retry: return .stop
        }
    }

    mutating func disconnected() -> Action {
        guard self != .retry else { return .stop }
        self = .retry
        return .connect
    }
}
