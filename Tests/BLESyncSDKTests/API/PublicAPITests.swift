//
//  PublicAPITests.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

import BLESyncSDK
import Foundation
import XCTest

/// Compiled against the public API only: this file does not use `@testable` and does not import CoreBluetooth.
final class PublicAPITests: XCTestCase {
    func testPublicInitializerCreatesAnIdleClientAndItsStorageDirectory() async throws {
        let directory = temporaryDirectory()
        let client = try BLESyncClient(configuration: configuration(storageDirectory: directory))

        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
        let state = await client.state
        XCTAssertEqual(state, .idle)
        await client.stop()
    }

    func testPublicInitializerRejectsInvalidConfiguration() {
        let directory = temporaryDirectory()
        for maxPendingItems in [0, -1] {
            XCTAssertThrowsError(try BLESyncClient(configuration: configuration(storageDirectory: directory, maxPendingItems: maxPendingItems))) {
                XCTAssertEqual($0 as? SyncError, .invalidConfiguration)
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))

        let remote = URL(string: "https://example.com/storage")!
        XCTAssertThrowsError(try BLESyncClient(configuration: configuration(storageDirectory: remote))) {
            XCTAssertEqual($0 as? SyncError, .invalidConfiguration)
        }
    }

    func testPublicInitializerReportsAStorageDirectoryThatCannotBeCreated() throws {
        let file = temporaryDirectory().appendingPathExtension("file")
        try Data().write(to: file)
        addTeardownBlock { try? FileManager.default.removeItem(at: file) }

        XCTAssertThrowsError(try BLESyncClient(configuration: configuration(storageDirectory: file.appendingPathComponent("storage")))) {
            XCTAssertEqual($0 as? SyncError, .persistenceFailed)
        }
    }

    func testPublicClientIsUsableWithoutImportingCoreBluetooth() async throws {
        let client = try BLESyncClient(configuration: configuration(storageDirectory: temporaryDirectory()))
        var states = await client.states.makeAsyncIterator()
        let first = await states.next()
        XCTAssertEqual(first, .idle)
        _ = client.items
        await client.stop()
        let state = await client.state
        XCTAssertEqual(state, .idle)
    }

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

private extension PublicAPITests {
    func configuration(storageDirectory: URL, maxPendingItems: Int = 1_000) -> SyncConfiguration {
        SyncConfiguration(
            serviceUUID: UUID(),
            notifyCharacteristicUUID: UUID(),
            writeCharacteristicUUID: UUID(),
            storageDirectory: storageDirectory,
            maxPendingItems: maxPendingItems
        )
    }

    /// A path that does not exist yet and is removed when the test ends.
    func temporaryDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }
}
