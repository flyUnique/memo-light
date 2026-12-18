import BackupLAN
import CoreBluetooth
import Foundation
import Network
import Observation

struct NearbyBluetoothDevice: Identifiable, Equatable {
    let id: UUID
    let hint: NearbyOffer.Advertisement
}

@MainActor
@Observable
final class NearbyBluetoothScanner: NSObject, @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    enum Status {
        case idle
        case starting
        case scanning
        case connecting
        case selected
        case failed
    }

    private(set) var devices: [NearbyBluetoothDevice] = []
    private(set) var status: Status = .idle
    private(set) var failure: NearbyBluetoothError?

    private enum Operation {
        case selecting(UUID, NearbyOffer.Advertisement, CheckedContinuation<NearbyOffer, any Error>)
        case opening(UUID, CBL2CAPPSM, CheckedContinuation<NWEndpoint, any Error>)

        var id: UUID {
            switch self {
            case .selecting(let id, _, _), .opening(let id, _, _): id
            }
        }

        func fail(with error: any Error) {
            switch self {
            case .selecting(_, _, let reply): reply.resume(throwing: error)
            case .opening(_, _, let reply): reply.resume(throwing: error)
            }
        }
    }

    private struct Lookup {
        let peripheral: CBPeripheral
        var hint: NearbyOffer.Advertisement?
    }

    @ObservationIgnored private var manager: CBCentralManager?
    @ObservationIgnored private var discovered: [UUID: CBPeripheral] = [:]
    @ObservationIgnored private var pendingLookups: [CBPeripheral] = []
    @ObservationIgnored private var lookup: Lookup?
    @ObservationIgnored private var lookupDeadline: Task<Void, Never>?
    @ObservationIgnored private var selected: CBPeripheral?
    @ObservationIgnored private var readRetry = NearbyReadRetry()
    @ObservationIgnored private var firstReadDeadline: Task<Void, Never>?
    @ObservationIgnored private var selectionID: UUID?
    @ObservationIgnored private var operation: Operation?
    @ObservationIgnored private var deadline: Task<Void, Never>?
    @ObservationIgnored private var scanDeadline: Task<Void, Never>?
    @ObservationIgnored private var bridge: NearbyBluetoothBridge?
    @ObservationIgnored private var bridgeID: UUID?
    @ObservationIgnored private var wantsScan = false

    isolated deinit { reset(with: CancellationError()) }

    func start() {
        guard operation == nil, bridge == nil, !wantsScan else { return }
        reset(with: CancellationError())
        failure = nil
        status = .starting
        wantsScan = true
        manager = CBCentralManager(delegate: self, queue: .main, options: [CBCentralManagerOptionShowPowerAlertKey: false])
        scanDeadline = NearbyBluetooth.deadline(after: .seconds(15)) { [weak self] in
            guard let self, self.wantsScan else { return }
            if self.devices.isEmpty { self.reset(with: NearbyBluetoothError.noDevices) }
            else { self.stop() }
        }
    }

    /// Pauses discovery while keeping the selected peer and its channel.
    func stop() {
        wantsScan = false
        scanDeadline?.cancel()
        scanDeadline = nil
        if manager?.state == .poweredOn { manager?.stopScan() }
        pendingLookups.removeAll()
        cancelLookup()
        if status == .starting || status == .scanning { status = .idle }
    }

    func cancel() { reset(with: CancellationError()) }

    func select(_ id: UUID) async throws -> NearbyOffer {
        try Task.checkCancellation()
        guard operation == nil, bridge == nil, let manager, manager.state == .poweredOn,
              let peripheral = discovered[id], let device = devices.first(where: { $0.id == id }) else {
            throw NearbyBluetoothError.connectionFailed
        }
        stop()
        if let selected, selected !== peripheral {
            selected.delegate = nil
            manager.cancelPeripheralConnection(selected)
        }
        selected = peripheral
        peripheral.delegate = self
        status = .connecting
        failure = nil
        let operationID = UUID()
        selectionID = operationID
        return try await withTaskCancellationHandler {
            let offer = try await withCheckedThrowingContinuation { reply in
                operation = .selecting(operationID, device.hint, reply)
                scheduleTimeout(for: operationID, after: .seconds(12))
                readRetry = NearbyReadRetry()
                firstReadDeadline = NearbyBluetooth.deadline(after: .seconds(6)) { [weak self] in
                    guard let self, self.operation?.id == operationID, let peer = self.selected else { return }
                    self.failRead(from: peer, error: NearbyBluetoothError.timedOut)
                }
                if peripheral.state == .connected {
                    peripheral.discoverServices([NearbyBluetooth.serviceUUID])
                } else {
                    manager.connect(peripheral)
                }
            }
            try Task.checkCancellation()
            return offer
        } onCancel: {
            Task { @MainActor [weak self] in self?.failOperation(operationID, with: CancellationError()) }
        }
    }

    func openL2CAP(_ psm: UInt16) async throws -> NWEndpoint {
        try Task.checkCancellation()
        guard psm != 0, operation == nil, bridge == nil, let selected, selected.state == .connected else {
            throw NearbyBluetoothError.connectionFailed
        }
        status = .connecting
        selectionID = nil
        let id = UUID()
        return try await withTaskCancellationHandler {
            let endpoint = try await withCheckedThrowingContinuation { reply in
                operation = .opening(id, psm, reply)
                scheduleTimeout(for: id, after: .seconds(18))
                selected.openL2CAPChannel(psm)
            }
            try Task.checkCancellation()
            return endpoint
        } onCancel: {
            Task { @MainActor [weak self] in self?.failOperation(id, with: CancellationError()) }
        }
    }

    private func scheduleTimeout(for id: UUID, after duration: Duration) {
        deadline = NearbyBluetooth.deadline(after: duration) { [weak self] in
            self?.failOperation(id, with: NearbyBluetoothError.timedOut)
        }
    }

    private func clearOperation() {
        firstReadDeadline?.cancel()
        firstReadDeadline = nil
        deadline?.cancel()
        deadline = nil
        operation = nil
    }

    private func failOperation(_ id: UUID, with error: any Error) {
        if operation?.id == id || selectionID == id || bridgeID == id { reset(with: error) }
    }

    private func startNextLookup() {
        guard wantsScan, lookup == nil, !pendingLookups.isEmpty, let manager else { return }
        let peripheral = pendingLookups.removeFirst()
        lookup = Lookup(peripheral: peripheral)
        peripheral.delegate = self
        lookupDeadline = NearbyBluetooth.deadline(after: .seconds(4)) { [weak self, weak peripheral] in
            guard let self, let peripheral, self.lookup?.peripheral === peripheral else { return }
            self.cancelLookup()
            self.startNextLookup()
        }
        if peripheral.state == .connected {
            peripheral.discoverServices([NearbyBluetooth.serviceUUID])
        } else {
            manager.connect(peripheral)
        }
    }

    private func cancelLookup() {
        lookupDeadline?.cancel()
        lookupDeadline = nil
        let peripheral = lookup?.peripheral
        lookup = nil
        if let peripheral {
            peripheral.delegate = nil
            if manager?.state == .poweredOn, peripheral.state != .disconnected {
                manager?.cancelPeripheralConnection(peripheral)
            }
        }
    }

    private func lookupDisconnected(_ peripheral: CBPeripheral) {
        if let hint = lookup?.hint {
            devices.append(.init(id: peripheral.identifier, hint: hint))
        }
        cancelLookup()
        startNextLookup()
    }

    private func isReadingOffer(from peripheral: CBPeripheral) -> Bool {
        if peripheral === lookup?.peripheral { return lookup?.hint == nil }
        if peripheral === selected, case .selecting = operation { return readRetry.isReading }
        return false
    }

    private func failRead(from peripheral: CBPeripheral, error: any Error) {
        if peripheral === lookup?.peripheral {
            cancelLookup()
            startNextLookup()
            return
        }
        guard peripheral === selected, case .selecting = operation else { return }
        if let failure = error as? LANError, failure != .invalidInvitation {
            reset(with: failure)
            return
        }
        guard let manager, manager.state == .poweredOn else {
            reset(with: error)
            return
        }
        firstReadDeadline?.cancel()
        switch readRetry.fail() {
        case .disconnect:
            manager.cancelPeripheralConnection(peripheral)
        case .stop: reset(with: error)
        case .ignore, .connect: break
        }
    }

    private func peerDisconnected(_ peripheral: CBPeripheral) {
        if peripheral === lookup?.peripheral { lookupDisconnected(peripheral); return }
        guard peripheral === selected else { return }
        guard case .selecting = operation, let manager, manager.state == .poweredOn,
              readRetry.disconnected() == .connect else {
            reset(with: NearbyBluetoothError.connectionFailed)
            return
        }
        firstReadDeadline?.cancel()
        manager.connect(peripheral)
    }

    private func reset(with error: any Error) {
        let previousOperation = operation
        clearOperation()
        bridge?.cancel()
        bridge = nil
        bridgeID = nil
        stop()
        if let selected {
            selected.delegate = nil
            if manager?.state == .poweredOn { manager?.cancelPeripheralConnection(selected) }
        }
        selected = nil
        selectionID = nil
        manager?.delegate = nil
        manager = nil
        discovered.removeAll()
        devices.removeAll()
        failure = error as? NearbyBluetoothError
        status = failure == nil ? .idle : .failed
        previousOperation?.fail(with: error)
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central === manager else { return }
        if let error = NearbyBluetoothError(state: central.state) {
            reset(with: error)
            return
        }
        if central.state == .resetting, selected != nil {
            reset(with: NearbyBluetoothError.connectionFailed)
            return
        }
        guard central.state == .poweredOn, wantsScan else { return }
        status = .scanning
        central.scanForPeripherals(withServices: [NearbyBluetooth.serviceUUID])
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let id = peripheral.identifier
        guard central === manager, wantsScan, discovered[id] == nil, discovered.count < 32 else { return }
        discovered[id] = peripheral
        let serviceData = advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data]
        let serviceHint = serviceData?[NearbyBluetooth.serviceUUID]
            .flatMap { String(data: $0, encoding: .ascii) }
            .flatMap { NearbyOffer.Advertisement(name: $0) }
        let localNameHint = (advertisementData[CBAdvertisementDataLocalNameKey] as? String)
            .flatMap { NearbyOffer.Advertisement(name: $0) }
        if let hint = serviceHint ?? localNameHint {
            devices.append(.init(id: id, hint: hint))
        } else {
            // Older or abbreviated advertisements still expose the same label in GATT.
            pendingLookups.append(peripheral)
            startNextLookup()
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard central === manager, isReadingOffer(from: peripheral) else { return }
        peripheral.discoverServices([NearbyBluetooth.serviceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: (any Error)?) {
        guard central === manager else { return }
        peerDisconnected(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                        error: (any Error)?) {
        guard central === manager else { return }
        peerDisconnected(peripheral)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: (any Error)?) {
        guard isReadingOffer(from: peripheral) else { return }
        guard error == nil, let service = peripheral.services?.first(where: { $0.uuid == NearbyBluetooth.serviceUUID }) else {
            failRead(from: peripheral, error: NearbyBluetoothError.invalidOffer)
            return
        }
        peripheral.discoverCharacteristics([NearbyBluetooth.offerUUID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: (any Error)?) {
        guard isReadingOffer(from: peripheral), service.uuid == NearbyBluetooth.serviceUUID else { return }
        guard error == nil, let characteristic = service.characteristics?.first(where: { $0.uuid == NearbyBluetooth.offerUUID }),
              characteristic.properties.contains(.read) else {
            failRead(from: peripheral, error: NearbyBluetoothError.invalidOffer)
            return
        }
        peripheral.readValue(for: characteristic)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: (any Error)?) {
        guard isReadingOffer(from: peripheral), characteristic.uuid == NearbyBluetooth.offerUUID else { return }
        if let failure = error as? CBATTError,
           [.readNotPermitted, .insufficientAuthentication, .insufficientAuthorization,
            .insufficientEncryptionKeySize, .insufficientEncryption].contains(failure.code) {
            if peripheral === selected { reset(with: NearbyBluetoothError.connectionFailed) }
            else { failRead(from: peripheral, error: NearbyBluetoothError.invalidOffer) }
            return
        }
        guard error == nil, let value = characteristic.value, NearbyBluetooth.isValidOfferData(value),
              let encoded = String(data: value, encoding: .ascii) else {
            failRead(from: peripheral, error: NearbyBluetoothError.invalidOffer)
            return
        }
        let offer: NearbyOffer
        do {
            offer = try NearbyOffer.forJoin(encoded)
        } catch {
            failRead(from: peripheral, error: error)
            return
        }
        if peripheral === lookup?.peripheral {
            lookup?.hint = offer.advertisement
            manager?.cancelPeripheralConnection(peripheral)
            return
        }
        guard case .selecting(_, let hint, let reply) = operation else { return }
        guard hint == offer.advertisement else { reset(with: LANError.invitationExpired); return }
        clearOperation()
        status = .selected
        reply.resume(returning: offer)
    }

    func peripheral(_ peripheral: CBPeripheral, didOpen channel: CBL2CAPChannel?, error: (any Error)?) {
        guard peripheral === selected, case .opening(let id, let psm, _) = operation, bridge == nil else {
            if let channel { NearbyBluetoothBridge.reject(channel) }
            return
        }
        guard error == nil, let channel, channel.psm == psm else {
            if let channel { NearbyBluetoothBridge.reject(channel) }
            reset(with: NearbyBluetoothError.connectionFailed)
            return
        }
        guard let bridge = NearbyBluetoothBridge(channel: channel, onClose: { [weak self] in
            self?.failOperation(id, with: NearbyBluetoothError.connectionFailed)
        }) else {
            reset(with: NearbyBluetoothError.connectionFailed)
            return
        }
        self.bridge = bridge
        bridgeID = id
        Task { [weak self, weak bridge] in
            guard let bridge else { return }
            do {
                let endpoint = try await bridge.listen()
                guard let self, case .opening(id, _, let reply) = self.operation else { return }
                self.clearOperation()
                self.status = .selected
                reply.resume(returning: endpoint)
            } catch {
                self?.failOperation(id, with: NearbyBluetoothError.connectionFailed)
            }
        }
    }
}
