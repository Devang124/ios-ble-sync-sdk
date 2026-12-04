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

    public enum BluetoothUnavailableReason: Equatable, Sendable {
        case poweredOff
        case unauthorized
        case unsupported
    }
}
