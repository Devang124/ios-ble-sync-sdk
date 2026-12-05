//
//  ProductionSupportTests.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

import XCTest
@testable import BLESyncSDK

final class ProductionSupportTests: XCTestCase {
    func testTaskSleeperThrowsWhenCancelled() async {
        let sleep = Task { try await TaskSleeper().sleep(nanoseconds: 60_000_000_000) }
        sleep.cancel()
        do {
            try await sleep.value
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testLogMessageContainsOnlyEventAndFields() {
        let message = OSLogSink.message("committed", [
            LogField(key: "pending", value: .int(3)),
            LogField(key: "resumed", value: .bool(true)),
            LogField(key: "reason", value: .label("timeout"))
        ])
        XCTAssertEqual(message, "committed pending=3 resumed=true reason=timeout")
        OSLogSink().log(.warning, .sync, "committed", [LogField(key: "pending", value: .int(3))])
    }
}
