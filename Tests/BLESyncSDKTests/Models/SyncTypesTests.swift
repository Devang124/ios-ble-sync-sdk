//
//  SyncTypesTests.swift
//  BLESyncSDK
//
//  Created by Devang on 04/12/26.
//

import XCTest
@testable import BLESyncSDK

final class SyncTypesTests: XCTestCase {
    private let recordID = BLERecord.ID(bootID: BootID(rawValue: Data([1])), recordID: RecordID(rawValue: Data([2])))

    func testStorePositionOrdering() {
        let first = StorePosition(rawValue: 1)
        let second = StorePosition(rawValue: 2)

        XCTAssertLessThan(first, second)
        XCTAssertEqual([second, first].sorted(), [first, second])
        XCTAssertEqual(StorePosition(rawValue: 5), StorePosition(rawValue: 5))
    }

    func testSyncItemStoresContentAndPosition() {
        let report = DataLossReport(lastRecordBeforeLoss: recordID)
        let item = SyncItem(content: .recordsLost(report), position: StorePosition(rawValue: 3))

        XCTAssertEqual(item.content, .recordsLost(report))
        XCTAssertEqual(item.position, StorePosition(rawValue: 3))
    }

    func testSyncItemEqualityIncludesPosition() {
        let report = DataLossReport(lastRecordBeforeLoss: nil)

        XCTAssertNotEqual(
            SyncItem(content: .recordsLost(report), position: StorePosition(rawValue: 1)),
            SyncItem(content: .recordsLost(report), position: StorePosition(rawValue: 2))
        )
    }

    func testDataLossReportBeforeAnyRecord() {
        XCTAssertNil(DataLossReport(lastRecordBeforeLoss: nil).lastRecordBeforeLoss)
        XCTAssertNotEqual(DataLossReport(lastRecordBeforeLoss: nil), DataLossReport(lastRecordBeforeLoss: recordID))
    }

    func testSyncStateEqualityIncludesAssociatedValues() {
        XCTAssertEqual(SyncState.reconnecting(attempt: 1), .reconnecting(attempt: 1))
        XCTAssertNotEqual(SyncState.reconnecting(attempt: 1), .reconnecting(attempt: 2))
        XCTAssertNotEqual(SyncState.failed(.connectionFailed), .failed(.persistenceFailed))
    }

    func testSyncErrorEqualityIncludesReason() {
        XCTAssertEqual(SyncError.bluetoothUnavailable(.poweredOff), .bluetoothUnavailable(.poweredOff))
        XCTAssertNotEqual(SyncError.bluetoothUnavailable(.poweredOff), .bluetoothUnavailable(.unauthorized))
    }

    func testSyncErrorRoundTripsThroughError() {
        let error: Error = SyncError.consumerAlreadyActive
        XCTAssertEqual(error as? SyncError, .consumerAlreadyActive)
    }
}
