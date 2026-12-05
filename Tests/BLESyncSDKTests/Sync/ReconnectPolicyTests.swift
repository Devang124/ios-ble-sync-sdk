//
//  ReconnectPolicyTests.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

import XCTest
@testable import BLESyncSDK

final class ReconnectPolicyTests: XCTestCase {
    func testStandardDelaysDoubleUpToTheCap() {
        let delays = (0 ... 9).map { ReconnectPolicy.standard.delay(beforeAttempt: $0) }
        XCTAssertEqual(delays, [
            nil, 500_000_000, 1_000_000_000, 2_000_000_000, 4_000_000_000, 8_000_000_000,
            16_000_000_000, 30_000_000_000, 30_000_000_000, nil,
        ])
    }

    func testLargeAttemptNumbersAreCappedWithoutOverflow() {
        let policy = ReconnectPolicy(baseDelayNanoseconds: 3, maxDelayNanoseconds: .max, maxAttempts: .max)
        XCTAssertEqual(policy.delay(beforeAttempt: 63), 3 << 62)
        XCTAssertEqual(policy.delay(beforeAttempt: 64), .max)
        XCTAssertEqual(policy.delay(beforeAttempt: 65), .max)
        XCTAssertEqual(policy.delay(beforeAttempt: .max), .max)
        XCTAssertEqual(policy.delay(beforeAttempt: 2), 6)
        XCTAssertNil(policy.delay(beforeAttempt: .min))
    }
}
