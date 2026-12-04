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

    init(content: Content, position: StorePosition) {
        self.content = content
        self.position = position
    }
}
