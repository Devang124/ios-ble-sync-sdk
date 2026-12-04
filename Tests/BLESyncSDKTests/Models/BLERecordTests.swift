//
//  BLERecordTests.swift
//  BLESyncSDK
//
//  Created by Devang on 04/12/26.
//

import XCTest
@testable import BLESyncSDK

final class BLERecordTests: XCTestCase {
    private let id = BLERecord.ID(bootID: BootID(rawValue: Data([1])), recordID: RecordID(rawValue: Data([2])))
    private let timestamp = Date(timeIntervalSinceReferenceDate: 1_000)
    private let type = RecordType(rawValue: Data([3]))

    func testInitializerStoresAllFields() {
        let record = BLERecord(id: id, timestamp: timestamp, type: type, payload: Data([4, 5]))

        XCTAssertEqual(record.id, id)
        XCTAssertEqual(record.timestamp, timestamp)
        XCTAssertEqual(record.type, type)
        XCTAssertEqual(record.payload, Data([4, 5]))
    }

    func testEmptyPayloadIsAllowed() {
        XCTAssertEqual(BLERecord(id: id, timestamp: timestamp, type: type, payload: Data()).payload, Data())
    }

    func testRecordsWithSameFieldsAreEqual() {
        XCTAssertEqual(
            BLERecord(id: id, timestamp: timestamp, type: type, payload: Data([4])),
            BLERecord(id: id, timestamp: timestamp, type: type, payload: Data([4]))
        )
    }

    func testSameIDWithDifferentContentIsNotEqual() {
        let original = BLERecord(id: id, timestamp: timestamp, type: type, payload: Data([4]))
        let changed = BLERecord(id: id, timestamp: timestamp, type: type, payload: Data([5]))

        XCTAssertEqual(original.id, changed.id)
        XCTAssertNotEqual(original, changed)
    }
}
