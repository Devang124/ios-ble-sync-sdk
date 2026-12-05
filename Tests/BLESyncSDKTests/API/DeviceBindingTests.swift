//
//  DeviceBindingTests.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

import Foundation
import XCTest
@testable import BLESyncSDK

final class DeviceBindingTests: XCTestCase {
    private let deviceA = UUID()
    private let deviceB = UUID()

    private func directory() throws -> URL {
        let directory = try makeTemporaryDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func binding(in directory: URL) throws -> String? {
        let url = directory.appendingPathComponent(DeviceBinding.fileName)
        return FileManager.default.fileExists(atPath: url.path) ? String(decoding: try Data(contentsOf: url), as: UTF8.self) : nil
    }

    private func assertBind(_ deviceID: UUID, in directory: URL, throws expected: SyncError, line: UInt = #line) {
        XCTAssertThrowsError(try DeviceBinding.bind(deviceID, in: directory), line: line) {
            XCTAssertEqual($0 as? SyncError, expected, line: line)
        }
    }

    func testFirstDeviceBindsTheDirectory() throws {
        let directory = try directory()
        XCTAssertNil(try binding(in: directory))

        try DeviceBinding.bind(deviceA, in: directory)

        XCTAssertEqual(try binding(in: directory), deviceA.uuidString)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(DeviceBinding.temporaryFileName).path))
    }

    func testBoundDeviceIsAcceptedAndOthersAreRejected() throws {
        let directory = try directory()
        try DeviceBinding.bind(deviceA, in: directory)

        try DeviceBinding.bind(deviceA, in: directory)
        assertBind(deviceB, in: directory, throws: .deviceMismatch)
        XCTAssertEqual(try binding(in: directory), deviceA.uuidString)
    }

    func testUnreadableBindingFailsWithoutRebinding() throws {
        let directory = try directory()
        try Data("not a device".utf8).write(to: directory.appendingPathComponent(DeviceBinding.fileName))

        assertBind(deviceA, in: directory, throws: .persistenceFailed)
        XCTAssertEqual(try binding(in: directory), "not a device")
    }

    func testMissingDirectoryFails() throws {
        let directory = try directory().appendingPathComponent("missing", isDirectory: true)
        assertBind(deviceA, in: directory, throws: .persistenceFailed)
    }
}
