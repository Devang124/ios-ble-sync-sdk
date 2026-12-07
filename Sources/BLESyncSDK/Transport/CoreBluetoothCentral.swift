//
//  CoreBluetoothCentral.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

import CoreBluetooth
import Foundation

/// `CentralDriver` over `CBCentralManager`. Created on the transport's queue, which is also the
/// manager's callback queue, so every member runs there. `CBPeripheralDelegate` callbacks arrive on the same
/// queue, and every callback is forwarded synchronously without deciding anything. This keeps the order Apple
/// documents: after `centralManager(_:didDisconnectPeripheral:error:)` executes, the peripheral's
/// `CBPeripheralDelegate` receives no further method calls.
final class CoreBluetoothCentral: NSObject, CentralDriver, @unchecked Sendable {
    private let service: CBUUID
    private let notifyCharacteristic: CBUUID
    private let writeCharacteristic: CBUUID
    private let queue: DispatchQueue
    private let handler: @Sendable (CentralEvent) -> Void
    private var peripherals: [UUID: CBPeripheral] = [:]
    private lazy var manager = CBCentralManager(
        delegate: self,
        queue: queue,
        options: [CBCentralManagerOptionShowPowerAlertKey: false]
    )

    init(configuration: SyncConfiguration, queue: DispatchQueue, handler: @escaping @Sendable (CentralEvent) -> Void) {
        service = CBUUID(nsuuid: configuration.serviceUUID)
        notifyCharacteristic = CBUUID(nsuuid: configuration.notifyCharacteristicUUID)
        writeCharacteristic = CBUUID(nsuuid: configuration.writeCharacteristicUUID)
        self.queue = queue
        self.handler = handler
        super.init()
        _ = manager
    }

    var state: CentralState {
        switch manager.state {
        case .resetting: return .resetting
        case .unsupported: return .unsupported
        case .unauthorized: return .unauthorized
        case .poweredOff: return .poweredOff
        case .poweredOn: return .poweredOn
        case .unknown: return .unknown
        @unknown default: return .unknown
        }
    }

    func scan() {
        manager.scanForPeripherals(withServices: [service], options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
    }

    func stopScan() {
        manager.stopScan()
    }

    func knowsPeripheral(_ id: UUID) -> Bool {
        if peripherals[id] != nil { return true }
        guard let peripheral = manager.retrievePeripherals(withIdentifiers: [id]).first else { return false }
        peripherals[id] = peripheral
        return true
    }

    func connect(_ id: UUID) {
        guard let peripheral = peripherals[id] else { return }
        peripheral.delegate = self
        manager.connect(peripheral)
    }

    func cancelConnection(_ id: UUID) {
        guard let peripheral = peripherals[id] else { return }
        manager.cancelPeripheralConnection(peripheral)
    }

    func discoverService(_ id: UUID) {
        peripherals[id]?.discoverServices([service])
    }

    func discoverCharacteristics(_ id: UUID) {
        guard let peripheral = peripherals[id], let service = syncService(of: peripheral) else {
            queue.async { [handler] in handler(.characteristicsDiscovered(id, writeType: nil, notifiable: false)) }
            return
        }
        peripheral.discoverCharacteristics([notifyCharacteristic, writeCharacteristic], for: service)
    }

    func enableNotifications(_ id: UUID) {
        guard let peripheral = peripherals[id], let characteristic = characteristic(notifyCharacteristic, of: peripheral) else {
            queue.async { [handler] in handler(.notificationsEnabled(id, false)) }
            return
        }
        peripheral.setNotifyValue(true, for: characteristic)
    }

    func write(_ data: Data, to id: UUID, type: WriteType) {
        guard let peripheral = peripherals[id], let characteristic = characteristic(writeCharacteristic, of: peripheral) else { return }
        peripheral.writeValue(data, for: characteristic, type: type == .withResponse ? .withResponse : .withoutResponse)
    }

    func maximumWriteLength(for id: UUID, type: WriteType) -> Int {
        peripherals[id]?.maximumWriteValueLength(for: type == .withResponse ? .withResponse : .withoutResponse) ?? 0
    }

    func canSendWithoutResponse(_ id: UUID) -> Bool {
        peripherals[id]?.canSendWriteWithoutResponse ?? false
    }

    private func syncService(of peripheral: CBPeripheral) -> CBService? {
        peripheral.services?.first { $0.uuid == service }
    }

    private func characteristic(_ uuid: CBUUID, of peripheral: CBPeripheral) -> CBCharacteristic? {
        syncService(of: peripheral)?.characteristics?.first { $0.uuid == uuid }
    }
}

extension CoreBluetoothCentral: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .resetting {
            peripherals.removeAll()
        }
        handler(.stateChanged(state))
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        peripherals[peripheral.identifier] = peripheral
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name
        handler(.discovered(BLEDevice(id: peripheral.identifier, name: name)))
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        handler(.connected(peripheral.identifier))
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        handler(.failedToConnect(peripheral.identifier))
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        handler(.disconnected(peripheral.identifier))
    }
}

extension CoreBluetoothCentral: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        handler(.serviceDiscovered(peripheral.identifier, found: error == nil && syncService(of: peripheral) != nil))
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard service.uuid == self.service else { return }
        let notify = error == nil ? characteristic(notifyCharacteristic, of: peripheral) : nil
        let write = error == nil ? characteristic(writeCharacteristic, of: peripheral) : nil
        let writeType: WriteType?
        if write?.properties.contains(.write) == true {
            writeType = .withResponse
        } else if write?.properties.contains(.writeWithoutResponse) == true {
            writeType = .withoutResponse
        } else {
            writeType = nil
        }
        let notifiable = notify.map { !$0.properties.isDisjoint(with: [.notify, .indicate]) } ?? false
        handler(.characteristicsDiscovered(peripheral.identifier, writeType: writeType, notifiable: notifiable))
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == notifyCharacteristic else { return }
        handler(.notificationsEnabled(peripheral.identifier, error == nil && characteristic.isNotifying))
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == notifyCharacteristic else { return }
        handler(.valueUpdated(peripheral.identifier, error == nil ? characteristic.value : nil))
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == writeCharacteristic else { return }
        handler(.wrote(peripheral.identifier, success: error == nil))
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        handler(.readyToSendWithoutResponse(peripheral.identifier))
    }

    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        guard invalidatedServices.contains(where: { $0.uuid == service }) else { return }
        handler(.servicesInvalidated(peripheral.identifier))
    }
}
