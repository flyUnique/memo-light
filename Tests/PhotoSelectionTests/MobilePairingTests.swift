#if targetEnvironment(simulator)
import BackupCore
import BackupLAN
import BackupSources
import BackupStorage
import Foundation
import UIKit
import XCTest
@testable import Memolight

@MainActor
final class MobilePairingTests: XCTestCase {
    func testTailnetInvitationUsesLoopbackWhenTheVirtualAddressCannotBeBound() async throws {
        let route = BackupAccessRoute.tailscale(host: "100.106.254.253")
        let host = try await LANHost.start(route: route)
        XCTAssertEqual(host.invitation.accessRoute, route)
        await host.cancel()
    }

    func testPhoneCreatesAnIdentityAndHostsBidirectionalPairing() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sample = directory.appendingPathComponent("test.jpg")
        let image = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).jpegData(withCompressionQuality: 0.9) {
            UIColor.blue.setFill()
            $0.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
        try image.write(to: sample)
        let hostLibrary = try FileBackupRepository(root: directory.appendingPathComponent("Host"))
        let clientLibrary = try FileBackupRepository(root: directory.appendingPathComponent("Client"))
        let (server, client, bridge, peerBridge) = try await connectBluetoothPeer()
        defer { bridge.cancel(); peerBridge.cancel() }
        do {
            let code = try XCTUnwrap(server.nearbyVerificationCode)
            XCTAssertEqual(client.nearbyVerificationCode, code)
            XCTAssertEqual(server.displayID, client.displayID)
            XCTAssertEqual(server.displayID.count, 6)
            async let hostApproval: Void = server.approve(receiver: hostLibrary, onBatchOffer: { $0 == 1 })
            try await client.approve(receiver: clientLibrary, onBatchOffer: { $0 == 1 })
            try await hostApproval
            let refused = try await client.beginBatch(count: 2)
            XCTAssertFalse(refused)
            let source = FilePhotoSource(files: [sample])
            let first = try await send(source, on: client)
            let second = try await send(source, on: server)
            let replay = try await send(source, on: client)
            XCTAssertEqual(first.stored, 1)
            XCTAssertEqual(second.stored, 1)
            XCTAssertEqual(replay.skipped, 1)
            let hosted = try await hostLibrary.list().records
            let joined = try await clientLibrary.list().records
            XCTAssertEqual(hosted.count, 1)
            XCTAssertEqual(joined.count, 1)
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(hosted.first?.fileURL)), image)
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(joined.first?.fileURL)), image)
        } catch {
            await client.disconnect()
            throw error
        }
        await client.disconnect()
        await server.waitForDisconnect()
    }

    func testPhoneCanSendOneSelectionThroughTwoIndependentNearbySessions() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sample = directory.appendingPathComponent("test.png")
        let image = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAACklEQVR4nGNgAAIAAAUAAXpeqz8AAAAASUVORK5CYII="))
        try image.write(to: sample)

        let model = BackupModel()
        defer { model.disconnect() }
        let first = try await connectBluetoothPeer()
        defer { first.bridge.cancel(); first.peerBridge.cancel() }
        let second = try await connectBluetoothPeer()
        defer { second.bridge.cancel(); second.peerBridge.cancel() }
        let firstLibrary = try FileBackupRepository(root: directory.appendingPathComponent("First"))
        let secondLibrary = try FileBackupRepository(root: directory.appendingPathComponent("Second"))
        for (index, target) in [(pair: first, library: firstLibrary), (pair: second, library: secondLibrary)].enumerated() {
            if index > 0 { model.beginAddingDevice() }
            model.setSession(target.pair.server, channel: .bluetooth)
            model.approve(verifiedNearby: true)
            try await target.pair.client.approve(receiver: target.library, onBatchOffer: { $0 == 1 })
            try await waitUntil { model.peers.count == index + 1 && model.canSend }
        }

        let source = FilePhotoSource(files: [sample])
        model.select(items: source.itemIDs, source: source)
        model.send()
        try await waitUntil { !model.isRunning }
        XCTAssertEqual(model.peers.compactMap { $0.progress?.stored }, [1, 1])
        for library in [firstLibrary, secondLibrary] {
            let records = try await library.list().records
            XCTAssertEqual(records.count, 1)
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(records.first?.fileURL)), image)
        }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !condition() {
            if ContinuousClock.now >= deadline { throw LANError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func connectBluetoothPeer() async throws
        -> (server: LANSession, client: LANSession, bridge: NearbyBluetoothBridge, peerBridge: NearbyBluetoothBridge) {
        let host = try await LANHost.startBluetooth()
        await host.allowNearby()
        var bridgeInput: InputStream?
        var bridgeOutput: OutputStream?
        var peerInput: InputStream?
        var peerOutput: OutputStream?
        Stream.getBoundStreams(withBufferSize: 4096, inputStream: &bridgeInput, outputStream: &peerOutput)
        Stream.getBoundStreams(withBufferSize: 4096, inputStream: &peerInput, outputStream: &bridgeOutput)
        let bridge = try NearbyBluetoothBridge(input: XCTUnwrap(bridgeInput), output: XCTUnwrap(bridgeOutput), onClose: {})
        let peerBridge = try NearbyBluetoothBridge(input: XCTUnwrap(peerInput), output: XCTUnwrap(peerOutput), onClose: {})
        bridge.connect(to: await host.bluetoothEndpoint, authorize: { source in
            await host.authorizeBluetoothBridge(from: source)
        })
        let peerEndpoint = try await peerBridge.listen()
        async let pending = host.accept()
        let client = try await LANSession.connect(nearby: host.nearbyOffer(psm: 129), loopback: peerEndpoint)
        return try await (pending, client, bridge, peerBridge)
    }

    private func send(_ source: FilePhotoSource, on session: LANSession) async throws -> BackupProgress {
        let accepted = try await session.beginBatch(count: 1)
        XCTAssertTrue(accepted)
        let progress = await BackupRunner().run(items: source.itemIDs, source: source, receiver: session)
        XCTAssertFalse(progress.interrupted)
        XCTAssertTrue(progress.failures.isEmpty)
        try await session.finishBatch(failed: 0)
        return progress
    }
}
#endif
