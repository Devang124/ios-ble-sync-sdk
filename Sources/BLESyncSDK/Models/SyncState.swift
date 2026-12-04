//
//  SyncState.swift
//  BLESyncSDK
//
//  Created by Devang on 04/12/26.
//

public enum SyncState: Equatable, Sendable {
    case idle
    case connecting
    case syncing
    case paused
    case reconnecting(attempt: Int)
    case failed(SyncError)
}
