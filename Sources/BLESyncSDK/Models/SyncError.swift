//
//  SyncError.swift
//  BLESyncSDK
//
//  Created by Devang on 04/12/26.
//

public enum SyncError: Error, Equatable, Sendable {
    case bluetoothUnavailable(BluetoothUnavailableReason)
    case connectionFailed
    case reconnectAttemptsExhausted
    case persistenceFailed
    case consumerAlreadyActive
    case invalidProcessedItem
    /// The storage directory belongs to a different device.
    case deviceMismatch
    /// `maxPendingItems` is below 1, or `storageDirectory` is not a file URL.
    case invalidConfiguration

    public enum BluetoothUnavailableReason: Equatable, Sendable {
        case poweredOff
        case unauthorized
        case unsupported
    }
}
