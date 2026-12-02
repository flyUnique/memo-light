import BackupLAN
import CoreBluetooth
import Foundation
import Network

@MainActor
final class NearbyBluetoothPublisher: NSObject, @preconcurrency CBPeripheralManagerDelegate {
    // The central discovers one Memolight service per device. An established
    // channel may outlive its advertisement while another window advertises.
    private static weak var advertiser: NearbyBluetoothPublisher?

    private var manager: CBPeripheralManager?
    private var endpoint: NWEndpoint?
    private var authorizeBridge: (@MainActor (NWEndpoint) async -> Bool)?
    private var makeOffer: (@MainActor (UInt16) -> NearbyOffer)?
    private var offerData: Data?
    private var advertisementName: String?
    private var onUnavailable: (@MainActor (NearbyBluetoothError) -> Void)?
    private var psm: CBL2CAPPSM?
    private var bridge: NearbyBluetoothBridge?
    private var requestedService = false
    private var startID: UUID?
    private var readiness: CheckedContinuation<Void, any Error>?
    private var startDeadline: Task<Void, Never>?
    private var candidateDeadline: Task<Void, Never>?

    isolated deinit { cancel() }

    func start(endpoint: NWEndpoint?, authorizeBridge: @escaping @MainActor (NWEndpoint) async -> Bool,
               offer: @escaping @MainActor (UInt16) -> NearbyOffer,
               onUnavailable: @escaping @MainActor (NearbyBluetoothError) -> Void) async throws {
        try Task.checkCancellation()
        guard manager == nil, Self.advertiser == nil else { throw NearbyBluetoothError.busy }
        if let endpoint, !NearbyBluetoothBridge.isLoopback(endpoint) {
            throw NearbyBluetoothError.connectionFailed
        }
        let id = UUID()
        Self.advertiser = self
        self.endpoint = endpoint
        self.authorizeBridge = endpoint == nil ? nil : authorizeBridge
        makeOffer = offer
        self.onUnavailable = onUnavailable
        startID = id
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { reply in
                readiness = reply
                manager = CBPeripheralManager(delegate: self, queue: .main, options: [
                    CBPeripheralManagerOptionShowPowerAlertKey: false
                ])
                startDeadline = NearbyBluetooth.deadline(after: .seconds(12)) { [weak self] in
                    self?.failStart(id, with: NearbyBluetoothError.timedOut)
                }
            }
            try Task.checkCancellation()
        } onCancel: {
            Task { @MainActor [weak self] in self?.failStart(id, with: CancellationError()) }
        }
    }

    func stopAdvertising() {
        if readiness != nil {
            cancel()
            return
        }
        hideOffer()
        if bridge == nil {
            cancel()
        }
        // Unpublishing a PSM also closes its existing L2CAP channel.
    }

    func cancel() { finish(with: CancellationError()) }

    private func hideOffer() {
        offerData = nil
        advertisementName = nil
        makeOffer = nil
        authorizeBridge = nil
        onUnavailable = nil
        candidateDeadline?.cancel()
        candidateDeadline = nil
        if manager?.state == .poweredOn {
            manager?.stopAdvertising()
            manager?.removeAllServices()
        }
        if Self.advertiser === self { Self.advertiser = nil }
    }

    private func failStart(_ id: UUID, with error: any Error) {
        if startID == id { finish(with: error) }
    }

    private func finish(with error: any Error) {
        let reportLoss = readiness == nil ? onUnavailable : nil
        hideOffer()
        startDeadline?.cancel()
        startDeadline = nil
        bridge?.cancel()
        bridge = nil
        if let psm, manager?.state == .poweredOn { manager?.unpublishL2CAPChannel(psm) }
        manager?.delegate = nil
        manager = nil
        psm = nil
        endpoint = nil
        startID = nil
        requestedService = false

        let reply = readiness
        readiness = nil
        reply?.resume(throwing: error)
        if let failure = error as? NearbyBluetoothError { reportLoss?(failure) }
    }

    private func registerOffer(on peripheral: CBPeripheralManager, psm: CBL2CAPPSM) {
        guard let makeOffer else { return }
        let offer = makeOffer(psm)
        let value = Data(offer.encoded.utf8)
        guard NearbyBluetooth.isValidOfferData(value) else {
            finish(with: NearbyBluetoothError.invalidOffer)
            return
        }
        self.makeOffer = nil
        offerData = value
        advertisementName = offer.advertisement.name
        let characteristic = CBMutableCharacteristic(type: NearbyBluetooth.offerUUID, properties: .read,
                                                      value: nil, permissions: .readable)
        let service = CBMutableService(type: NearbyBluetooth.serviceUUID, primary: true)
        service.characteristics = [characteristic]
        peripheral.add(service)
    }

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        guard peripheral === manager else { return }
        if let error = NearbyBluetoothError(state: peripheral.state) {
            finish(with: error)
            return
        }
        if peripheral.state == .resetting, requestedService {
            finish(with: NearbyBluetoothError.connectionFailed)
            return
        }
        guard peripheral.state == .poweredOn, !requestedService else { return }
        requestedService = true
        if endpoint != nil {
            // The Android CoC uses the same mode. The only bytes sent here are
            // from the end-to-end TLS connection.
            peripheral.publishL2CAPChannel(withEncryption: false)
        } else {
            registerOffer(on: peripheral, psm: 0)
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didPublishL2CAPChannel psm: CBL2CAPPSM,
                           error: (any Error)?) {
        guard peripheral === manager, readiness != nil else { return }
        guard error == nil, psm != 0 else { finish(with: NearbyBluetoothError.connectionFailed); return }
        self.psm = psm
        registerOffer(on: peripheral, psm: psm)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: (any Error)?) {
        guard peripheral === manager, readiness != nil, service.uuid == NearbyBluetooth.serviceUUID else { return }
        guard error == nil, let advertisementName else { finish(with: NearbyBluetoothError.connectionFailed); return }
        peripheral.startAdvertising([
            CBAdvertisementDataServiceUUIDsKey: [NearbyBluetooth.serviceUUID],
            CBAdvertisementDataLocalNameKey: advertisementName
        ])
    }

    func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: (any Error)?) {
        guard peripheral === manager, let readiness else { return }
        guard error == nil else { finish(with: NearbyBluetoothError.connectionFailed); return }
        startDeadline?.cancel()
        startDeadline = nil
        self.readiness = nil
        readiness.resume()
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        guard peripheral === manager, request.characteristic.uuid == NearbyBluetooth.offerUUID, let offerData else {
            peripheral.respond(to: request, withResult: .attributeNotFound)
            return
        }
        guard (0...offerData.count).contains(request.offset) else {
            peripheral.respond(to: request, withResult: .invalidOffset)
            return
        }
        request.value = Data(offerData.dropFirst(request.offset))
        peripheral.respond(to: request, withResult: .success)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didOpen channel: CBL2CAPChannel?, error: (any Error)?) {
        guard let channel else { return }
        guard peripheral === manager, error == nil, channel.psm == psm, offerData != nil,
              let endpoint, let authorizeBridge, bridge == nil else {
            NearbyBluetoothBridge.reject(channel)
            return
        }
        guard let bridge = NearbyBluetoothBridge(channel: channel, onClose: { [weak self] in self?.bridgeClosed() }) else {
            return
        }
        self.bridge = bridge
        candidateDeadline = NearbyBluetooth.deadline(after: .seconds(10)) { [weak self] in
            self?.bridge?.cancel()
            self?.bridgeClosed()
        }
        bridge.connect(to: endpoint, authorize: authorizeBridge)
    }

    private func bridgeClosed() {
        candidateDeadline?.cancel()
        candidateDeadline = nil
        bridge = nil
        if offerData == nil { cancel() }
    }
}
