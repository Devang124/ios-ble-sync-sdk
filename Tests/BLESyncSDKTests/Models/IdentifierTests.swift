//
//  IdentifierTests.swift
//  BLESyncSDK
//
//  Created by Devang on 04/12/26.
//

import XCTest
@testable import BLESyncSDK

final class IdentifierTests: XCTestCase {
    func testEqualBytesAreEqualAndHashEqually() {
        XCTAssertEqual(BootID(rawValue: Data([1, 2])), BootID(rawValue: Data([1, 2])))
        XCTAssertEqual(RecordID(rawValue: Data([3])).hashValue, RecordID(rawValue: Data([3])).hashValue)
        XCTAssertEqual(RecordType(rawValue: Data([4])), RecordType(rawValue: Data([4])))
    }

    func testDifferentBytesAreNotEqual() {
        XCTAssertNotEqual(BootID(rawValue: Data([1])), BootID(rawValue: Data([2])))
        XCTAssertNotEqual(RecordID(rawValue: Data([1])), RecordID(rawValue: Data([2])))
        XCTAssertNotEqual(RecordType(rawValue: Data([1])), RecordType(rawValue: Data([2])))
    }

    func testDifferentLengthsAreNotEqual() {
        XCTAssertNotEqual(RecordID(rawValue: Data([0, 1])), RecordID(rawValue: Data([1])))
        XCTAssertNotEqual(BootID(rawValue: Data()), BootID(rawValue: Data([0])))
    }

    func testRawValueIsPreserved() {
        let bytes = Data([0xDE, 0xAD, 0xBE, 0xEF])
        XCTAssertEqual(BootID(rawValue: bytes).rawValue, bytes)
        XCTAssertEqual(RecordID(rawValue: bytes).rawValue, bytes)
        XCTAssertEqual(RecordType(rawValue: bytes).rawValue, bytes)
    }

    func testRecordIDIsUniqueOnlyWithinABoot() {
        let recordID = RecordID(rawValue: Data([7]))
        let first = BLERecord.ID(bootID: BootID(rawValue: Data([1])), recordID: recordID)
        let second = BLERecord.ID(bootID: BootID(rawValue: Data([2])), recordID: recordID)

        XCTAssertNotEqual(first, second)
        XCTAssertEqual(Set([first, second, first]).count, 2)
    }

    func testSameBootDifferentRecordAreNotEqual() {
        let bootID = BootID(rawValue: Data([1]))
        XCTAssertNotEqual(
            BLERecord.ID(bootID: bootID, recordID: RecordID(rawValue: Data([1]))),
            BLERecord.ID(bootID: bootID, recordID: RecordID(rawValue: Data([2])))
        )
    }
}
