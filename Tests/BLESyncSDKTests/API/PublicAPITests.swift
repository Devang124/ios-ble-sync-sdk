//
//  PublicAPITests.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

import BLESyncSDK
import Foundation
import XCTest

/// Compiled against the public API only: this file does not use `@testable`.
final class PublicAPITests: XCTestCase {
    func testConfigurationDefaults() {
        let configuration = SyncConfiguration(serviceUUID: UUID(), notifyCharacteristicUUID: UUID(), writeCharacteristicUUID: UUID())
        XCTAssertEqual(configuration.maxPendingItems, 1_000)
        XCTAssertEqual(configuration.storageDirectory, SyncConfiguration.defaultStorageDirectory)
        XCTAssertEqual(SyncConfiguration.defaultStorageDirectory.lastPathComponent, "BLESyncSDK")
    }

    func testDocumentedUsageCompiles() {
        let usage: (BLESyncClient, UUID) async throws -> Void = { client, savedID in
            for try await device in client.discoverDevices() where device.name == "Sensor" {
                try await client.start(device: device)
                break
            }
            do {
                try await client.start(device: BLEDevice(id: savedID, name: nil))
            } catch SyncError.deviceMismatch {
                return
            }
            for await state in await client.states where state == .syncing {
                break
            }
            let items = client.items
            for try await item in items {
                switch item.content {
                case .record(let record): _ = record.id
                case .recordsLost(let loss): _ = loss.lastRecordBeforeLoss
                }
                try await items.markProcessed(through: item)
            }
            _ = await client.state
            await client.stop()
        }
        _ = usage
    }
}
