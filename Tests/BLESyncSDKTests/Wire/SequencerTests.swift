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

    // MARK: - Device-reported loss

    private func established(at sequence: UInt32?, boot: UInt8 = 1) -> Sequencer {
        var sequencer = Sequencer(durablePosition: sequence.map { WirePosition(bootID: bootID(boot), sequence: $0) })
        _ = sequencer.confirmBoot(bootID(boot))
        return sequencer
    }

    private func lost(_ sequence: UInt32, boot: UInt8 = 1) -> WirePosition {
        WirePosition(bootID: bootID(boot), sequence: sequence)
    }

    func testMarkLostMovesTheBaselineForward() {
        var sequencer = established(at: 10)
        XCTAssertTrue(sequencer.markLost(through: lost(14)))
        XCTAssertEqual(sequencer.lastSequence, 14)
        XCTAssertEqual(classify(&sequencer, [12, 14, 16, 15]), [.duplicate, .duplicate, .reject(.sequenceGap), .accept])
        XCTAssertEqual(sequencer.durablePosition, lost(10))
    }

    func testMarkLostRejectsAnythingButForwardInTheActiveBoot() {
        var withoutBoot = Sequencer(durablePosition: lost(10))
        XCTAssertFalse(withoutBoot.markLost(through: lost(14)))
        XCTAssertNil(withoutBoot.activeBoot)
        XCTAssertNil(withoutBoot.lastSequence)

        var withoutBaseline = established(at: nil)
        XCTAssertFalse(withoutBaseline.markLost(through: lost(14)))
        XCTAssertNil(withoutBaseline.lastSequence)

        var sequencer = established(at: 10)
        for position in [lost(14, boot: 2), lost(10), lost(9), lost(0)] {
            XCTAssertFalse(sequencer.markLost(through: position))
            XCTAssertEqual(sequencer.lastSequence, 10)
            XCTAssertEqual(sequencer.activeBoot, bootID(1))
        }
        XCTAssertEqual(classify(&sequencer, [11]), [.accept])
    }

    func testMarkLostNeverWraps() {
        var sequencer = established(at: .max - 1)
        XCTAssertTrue(sequencer.markLost(through: lost(.max)))
        XCTAssertEqual(sequencer.lastSequence, .max)
        XCTAssertEqual(classify(&sequencer, [.max, 0]), [.duplicate, .reject(.sequenceExhausted)])

        var exhausted = established(at: .max)
        for sequence: UInt32 in [0, 1, .max - 1, .max] {
            XCTAssertFalse(exhausted.markLost(through: lost(sequence)))
            XCTAssertEqual(exhausted.lastSequence, .max)
        }
        XCTAssertEqual(classify(&exhausted, [0]), [.reject(.sequenceExhausted)])
    }
}
