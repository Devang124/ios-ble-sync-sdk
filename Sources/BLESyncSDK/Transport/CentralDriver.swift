//
//  CentralDriver.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

import Foundation

/// The CoreBluetooth operations `CoreBluetoothTransport` uses. Called only on the transport's queue;
/// results arrive later as `CentralEvent`s on that queue, never from inside a call.
protocol CentralDriver: Sendable {
    var state: CentralState { get }
    func scan()
    func stopScan()
    /// Whether the peripheral was discovered or can be retrieved by identifier.
    func knowsPeripheral(_ id: UUID) -> Bool
    func connect(_ id: UUID)
    func cancelConnection(_ id: UUID)
    func discoverService(_ id: UUID)
    func discoverCharacteristics(_ id: UUID)
    func enableNotifications(_ id: UUID)
    func write(_ data: Data, to id: UUID, type: WriteType)
    func maximumWriteLength(for id: UUID, type: WriteType) -> Int
    func canSendWithoutResponse(_ id: UUID) -> Bool
}

enum CentralState: Sendable, Equatable {
    case unknown
    case resetting
    case unsupported
    case unauthorized
    case poweredOff
    case poweredOn
}

enum WriteType: Sendable, Equatable {
    case withResponse
    case withoutResponse
}

enum CentralEvent: Sendable, Equatable {
    case stateChanged(CentralState)
    case discovered(BLEDevice)
    case connected(UUID)
    case failedToConnect(UUID)
    case disconnected(UUID)
    case serviceDiscovered(UUID, found: Bool)
    /// `writeType` is nil when the write characteristic is missing or not writable.
    case characteristicsDiscovered(UUID, writeType: WriteType?, notifiable: Bool)
    case notificationsEnabled(UUID, Bool)
    /// `nil` when the update carried an error.
    case valueUpdated(UUID, Data?)
    case servicesInvalidated(UUID)
    case wrote(UUID, success: Bool)
    case readyToSendWithoutResponse(UUID)
}
