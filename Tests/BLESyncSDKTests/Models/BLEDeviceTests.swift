//
//  BLEDeviceTests.swift
//  BLESyncSDK
//
//  Created by Devang on 04/12/26.
//

import XCTest
@testable import BLESyncSDK

final class BLEDeviceTests: XCTestCase {
    func testInitializerStoresFields() {
        let id = UUID()
        let device = BLEDevice(id: id, name: nil)

        XCTAssertEqual(device.id, id)
        XCTAssertNil(device.name)
    }

    func testEqualityAndHashingIgnoreName() {
        let id = UUID()
        let original = BLEDevice(id: id, name: "Band")
        let renamed = BLEDevice(id: id, name: "Band 2")

        XCTAssertEqual(original, renamed)
        XCTAssertEqual(original.hashValue, renamed.hashValue)
        XCTAssertEqual(Set([original, renamed]).count, 1)
    }

    func testDifferentIdentifiersAreNotEqual() {
        XCTAssertNotEqual(BLEDevice(id: UUID(), name: "Band"), BLEDevice(id: UUID(), name: "Band"))
    }
}
