//
//  SyncItem.swift
//  BLESyncSDK
//
//  Created by Devang on 04/12/26.
//

public struct SyncItem: Equatable, Sendable {
    public enum Content: Equatable, Sendable {
        case record(BLERecord)
        case recordsLost(DataLossReport)
    }

    public let content: Content
    let position: StorePosition
    /// Set when `next()` returns the item; nil for items read directly from a store.
    let stamp: DeliveryStamp?

    init(content: Content, position: StorePosition, stamp: DeliveryStamp? = nil) {
        self.content = content
        self.position = position
        self.stamp = stamp
    }
}
