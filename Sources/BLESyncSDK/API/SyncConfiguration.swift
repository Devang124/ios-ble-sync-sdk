//
//  SyncConfiguration.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

import Foundation

public struct SyncConfiguration: Sendable {
    public var serviceUUID: UUID
    public var notifyCharacteristicUUID: UUID
    public var writeCharacteristicUUID: UUID
    /// Belongs to the first device synced into it. Use a separate client and storage directory for each device.
    public var storageDirectory: URL
    /// Must be at least 1. Intake pauses at this many unprocessed items and resumes once half of them are processed.
    public var maxPendingItems: Int

    public init(
        serviceUUID: UUID,
        notifyCharacteristicUUID: UUID,
        writeCharacteristicUUID: UUID,
        storageDirectory: URL = SyncConfiguration.defaultStorageDirectory,
        maxPendingItems: Int = 1_000
    ) {
        self.serviceUUID = serviceUUID
        self.notifyCharacteristicUUID = notifyCharacteristicUUID
        self.writeCharacteristicUUID = writeCharacteristicUUID
        self.storageDirectory = storageDirectory
        self.maxPendingItems = maxPendingItems
    }

    /// Application Support/BLESyncSDK.
    public static var defaultStorageDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BLESyncSDK", isDirectory: true)
    }

    var isValid: Bool {
        maxPendingItems >= 1 && storageDirectory.isFileURL
    }
}
