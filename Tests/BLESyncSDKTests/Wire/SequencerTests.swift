//
//  SequencerTests.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

import XCTest
@testable import BLESyncSDK

final class SequencerTests: XCTestCase {
    private func classify(_ sequencer: inout Sequencer, _ sequences: [UInt32], boot: UInt8 = 1) -> [Sequencer.Decision] {
        sequences.map { sequencer.classify(wireRecord($0, boot: boot), sequence: $0) }
    }

    func testRecordsNeedAConfirmedBoot() {
        var sequencer = Sequencer()
        XCTAssertEqual(classify(&sequencer, [1]), [.reject(.bootNotEstablished)])
    }

    func testOrderingWithinABoot() {
        var sequencer = Sequencer()
        XCTAssertEqual(sequencer.confirmBoot(bootID(1)), .bootChanged(previous: nil, current: bootID(1)))
        XCTAssertEqual(classify(&sequencer, [5, 6, 6, 3, 8, 7, 8]), [
            .accept, .accept, .duplicate, .duplicate, .reject(.sequenceGap), .accept, .accept,
        ])
        XCTAssertEqual(sequencer.lastSequence, 8)
    }

    func testRecordsFromAnotherBootAreRejected() {
        var sequencer = Sequencer()
        _ = sequencer.confirmBoot(bootID(1))
        XCTAssertEqual(classify(&sequencer, [1, 2], boot: 2), [.reject(.unexpectedBoot), .reject(.unexpectedBoot)])
        XCTAssertNil(sequencer.lastSequence)
    }

    func testDurableBootContinuesFromTheDurablePosition() {
        let durable = WirePosition(bootID: bootID(1), sequence: 10)
        var sequencer = Sequencer(durablePosition: durable)
        XCTAssertNil(sequencer.confirmBoot(bootID(1)))
        XCTAssertEqual(classify(&sequencer, [9, 10, 12, 11]), [.duplicate, .duplicate, .reject(.sequenceGap), .accept])
        XCTAssertNil(sequencer.confirmBoot(bootID(1)))
        XCTAssertEqual(sequencer.lastSequence, 11)
        XCTAssertEqual(sequencer.durablePosition, durable)
    }

    func testNewBootIsObservableAndKeepsTheDurablePosition() {
        let durable = WirePosition(bootID: bootID(1), sequence: 10)
        var sequencer = Sequencer(durablePosition: durable)
        XCTAssertEqual(sequencer.confirmBoot(bootID(2)), .bootChanged(previous: bootID(1), current: bootID(2)))
        XCTAssertEqual(sequencer.durablePosition, durable)
        XCTAssertNil(sequencer.lastSequence)
        XCTAssertEqual(classify(&sequencer, [0, 1], boot: 2), [.accept, .accept])
        XCTAssertEqual(classify(&sequencer, [11], boot: 1), [.reject(.unexpectedBoot)])

        XCTAssertEqual(sequencer.confirmBoot(bootID(1)), .bootChanged(previous: bootID(2), current: bootID(1)))
        XCTAssertEqual(classify(&sequencer, [10, 11]), [.duplicate, .accept])
        XCTAssertEqual(sequencer.durablePosition, durable)
    }

    func testSequenceExhaustionNeverWraps() {
        var sequencer = Sequencer()
        _ = sequencer.confirmBoot(bootID(1))
        XCTAssertEqual(classify(&sequencer, [.max - 1, .max, .max, 0, 5, .max - 1]), [
            .accept, .accept, .duplicate, .reject(.sequenceExhausted), .reject(.sequenceExhausted), .reject(.sequenceExhausted),
        ])
        XCTAssertEqual(sequencer.confirmBoot(bootID(2)), .bootChanged(previous: bootID(1), current: bootID(2)))
        XCTAssertEqual(classify(&sequencer, [0, 1], boot: 2), [.accept, .accept])
    }

    func testExhaustedDurablePosition() {
        var sequencer = Sequencer(durablePosition: WirePosition(bootID: bootID(1), sequence: .max))
        _ = sequencer.confirmBoot(bootID(1))
        XCTAssertEqual(classify(&sequencer, [.max, 0]), [.duplicate, .reject(.sequenceExhausted)])
    }
}
