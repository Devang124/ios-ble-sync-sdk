//
//  BLEDevice.swift
//  BLESyncSDK
//
//  Created by Devang on 04/12/26.
//

import Foundation

public struct BLEDevice: Identifiable, Hashable, Sendable {
    // The CoreBluetooth peripheral identifier: stable for this app on this phone,
    // not a permanent hardware identity.
    public let id: UUID
    public let name: String?

    public init(id: UUID, name: String?) {
        self.id = id
        self.name = name
    }

    public static func == (lhs: BLEDevice, rhs: BLEDevice) -> Bool {
        lhs.id == rhs.id
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}
