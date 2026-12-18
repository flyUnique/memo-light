@testable import BackupAppModel
import Testing

@Test func nearbyReadWaitsForDisconnectAndRetriesOnce() {
    var attempt = NearbyReadRetry()
    #expect(attempt.fail() == .disconnect)
    #expect(!attempt.isReading)
    #expect(attempt.fail() == .ignore)
    #expect(attempt.disconnected() == .connect)
    #expect(attempt.isReading)
    #expect(attempt.fail() == .stop)
    #expect(attempt.disconnected() == .stop)
    var dropped = NearbyReadRetry()
    #expect(dropped.disconnected() == .connect)
    #expect(dropped.disconnected() == .stop)
}
