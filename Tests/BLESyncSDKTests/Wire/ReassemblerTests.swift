//
//  ReassemblerTests.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

import XCTest
@testable import BLESyncSDK

final class ReassemblerTests: XCTestCase {
    /// Records up to 100 bytes, at most 4 fragments.
    private let limits = WireLimits(maxFrameLength: 108, maxPayloadLength: 64, maxFragmentCount: 4)!

    private func fragment(_ sequence: UInt32, _ index: UInt8, of count: UInt8, _ chunk: [UInt8]) -> RecordFragment {
        RecordFragment(sequence: sequence, index: index, count: count, chunk: chunk)
    }

    func testSingleFragmentCompletesImmediately() {
        var reassembler = Reassembler(limits: limits)
        XCTAssertEqual(reassembler.accept(fragment(1, 0, of: 1, [1, 2])), [.complete([1, 2])])
        XCTAssertTrue(reassembler.isIdle)
    }

    func testFragmentsCompleteInOrderAndRecordsFollowEachOther() {
        var reassembler = Reassembler(limits: limits)
        XCTAssertEqual(reassembler.accept(fragment(1, 0, of: 3, [1])), [])
        XCTAssertEqual(reassembler.accept(fragment(1, 1, of: 3, [2, 3])), [])
        XCTAssertEqual(reassembler.bufferedByteCount, 3)
        XCTAssertEqual(reassembler.accept(fragment(1, 2, of: 3, [4])), [.complete([1, 2, 3, 4])])
        XCTAssertTrue(reassembler.isIdle)
        XCTAssertEqual(reassembler.accept(fragment(2, 0, of: 2, [5])), [])
        XCTAssertEqual(reassembler.accept(fragment(2, 1, of: 2, [6])), [.complete([5, 6])])
    }

    func testIdenticalRepeatedFragmentsAreIgnored() {
        var reassembler = Reassembler(limits: limits)
        _ = reassembler.accept(fragment(1, 0, of: 3, [1]))
        XCTAssertEqual(reassembler.accept(fragment(1, 0, of: 3, [1])), [])
        _ = reassembler.accept(fragment(1, 1, of: 3, [2, 3]))
        XCTAssertEqual(reassembler.accept(fragment(1, 0, of: 3, [1])), [])
        XCTAssertEqual(reassembler.accept(fragment(1, 1, of: 3, [2, 3])), [])
        XCTAssertEqual(reassembler.accept(fragment(1, 2, of: 3, [4])), [.complete([1, 2, 3, 4])])
    }

    func testRepeatedFragmentWithDifferentBytesIsAFault() {
        var reassembler = Reassembler(limits: limits)
        _ = reassembler.accept(fragment(1, 0, of: 3, [1]))
        _ = reassembler.accept(fragment(1, 1, of: 3, [2]))
        XCTAssertEqual(reassembler.accept(fragment(1, 1, of: 3, [9])), [.fault(.fragmentMismatch)])
        XCTAssertTrue(reassembler.isIdle)

        _ = reassembler.accept(fragment(1, 0, of: 2, [1]))
        XCTAssertEqual(reassembler.accept(fragment(1, 0, of: 2, [1, 1])), [.fault(.fragmentMismatch)])
        XCTAssertTrue(reassembler.isIdle)
    }

    func testMissingFragmentDiscardsTheRecord() {
        var reassembler = Reassembler(limits: limits)
        _ = reassembler.accept(fragment(1, 0, of: 3, [1]))
        XCTAssertEqual(reassembler.accept(fragment(1, 2, of: 3, [3])), [.fault(.missingFragment)])
        XCTAssertTrue(reassembler.isIdle)
        XCTAssertEqual(reassembler.accept(fragment(1, 1, of: 3, [2])), [.fault(.unexpectedFragment)])
    }

    func testFragmentWithoutAStartIsUnexpected() {
        var reassembler = Reassembler(limits: limits)
        XCTAssertEqual(reassembler.accept(fragment(1, 1, of: 2, [2])), [.fault(.unexpectedFragment)])
        XCTAssertTrue(reassembler.isIdle)
    }

    func testNewRecordInterruptsAPartialOne() {
        var reassembler = Reassembler(limits: limits)
        _ = reassembler.accept(fragment(1, 0, of: 2, [1]))
        XCTAssertEqual(reassembler.accept(fragment(2, 0, of: 2, [7])), [.fault(.interruptedRecord)])
        XCTAssertEqual(reassembler.bufferedByteCount, 1)
        XCTAssertEqual(reassembler.accept(fragment(2, 1, of: 2, [8])), [.complete([7, 8])])

        _ = reassembler.accept(fragment(3, 0, of: 2, [1]))
        XCTAssertEqual(reassembler.accept(fragment(4, 0, of: 1, [5])), [.fault(.interruptedRecord), .complete([5])])
    }

    func testOtherFragmentOfADifferentRecordDiscardsThePartialOne() {
        var reassembler = Reassembler(limits: limits)
        _ = reassembler.accept(fragment(1, 0, of: 2, [1]))
        XCTAssertEqual(reassembler.accept(fragment(2, 1, of: 2, [2])), [.fault(.unexpectedFragment)])
        XCTAssertTrue(reassembler.isIdle)
    }

    func testInvalidFragmentFieldsAreRejected() {
        let invalid = [
            fragment(1, 0, of: 0, [1]),
            fragment(1, 2, of: 2, [1]),
            fragment(1, 0, of: 1, []),
            fragment(1, 0, of: 5, [1]),
        ]
        for bad in invalid {
            var reassembler = Reassembler(limits: limits)
            _ = reassembler.accept(fragment(1, 0, of: 2, [1]))
            XCTAssertEqual(reassembler.accept(bad), [.fault(.invalidFragment)])
            XCTAssertTrue(reassembler.isIdle)
        }

        var reassembler = Reassembler(limits: limits)
        _ = reassembler.accept(fragment(1, 0, of: 2, [1]))
        XCTAssertEqual(reassembler.accept(fragment(1, 1, of: 3, [2])), [.fault(.invalidFragment)])
        XCTAssertTrue(reassembler.isIdle)
    }

    func testRecordSizeLimitIsExact() {
        var reassembler = Reassembler(limits: limits)
        _ = reassembler.accept(fragment(1, 0, of: 2, [UInt8](repeating: 1, count: 60)))
        let result = reassembler.accept(fragment(1, 1, of: 2, [UInt8](repeating: 2, count: 40)))
        XCTAssertEqual(result, [.complete([UInt8](repeating: 1, count: 60) + [UInt8](repeating: 2, count: 40))])

        _ = reassembler.accept(fragment(2, 0, of: 2, [UInt8](repeating: 1, count: 60)))
        XCTAssertEqual(reassembler.accept(fragment(2, 1, of: 2, [UInt8](repeating: 2, count: 41))), [.fault(.recordTooLarge)])
        XCTAssertTrue(reassembler.isIdle)
    }

    func testResetDiscardsThePartialRecord() {
        var reassembler = Reassembler(limits: limits)
        _ = reassembler.accept(fragment(1, 0, of: 2, [1]))
        reassembler.reset()
        XCTAssertTrue(reassembler.isIdle)
        XCTAssertEqual(reassembler.accept(fragment(1, 1, of: 2, [2])), [.fault(.unexpectedFragment)])
    }

    func testRandomFragmentStreamsStayBounded() {
        var random = SplitMix64(seed: 0xF4A9)
        var reassembler = Reassembler(limits: limits)
        for _ in 0 ..< 20_000 {
            let count = UInt8(random.next() % 6)
            let chunk = [UInt8](repeating: 0, count: Int(random.next() % 70))
            let incoming = fragment(UInt32(random.next() % 3), UInt8(random.next() % 6), of: count, chunk)
            for case let .complete(body) in reassembler.accept(incoming) {
                XCTAssertLessThanOrEqual(body.count, limits.maxRecordLength)
            }
            XCTAssertLessThanOrEqual(reassembler.bufferedByteCount, limits.maxRecordLength)
        }
    }
}
