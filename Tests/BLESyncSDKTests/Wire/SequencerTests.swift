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

    private func status(_ boot: UInt8, _ available: ClosedRange<UInt32>? = nil, overwrittenThrough: UInt32? = nil) -> DeviceStatus {
        DeviceStatus(bootID: bootID(boot), available: available, overwrittenThrough: overwrittenThrough)
    }

    func testRecordsNeedAConfirmedBoot() {
        var sequencer = Sequencer()
        XCTAssertEqual(classify(&sequencer, [1]), [.reject(.bootNotEstablished)])
    }

    func testOrderingWithinABoot() {
        var sequencer = Sequencer()
        XCTAssertEqual(sequencer.confirmBoot(status(1, 1 ... 8)), .bootChanged(previous: nil, current: bootID(1)))
        XCTAssertEqual(sequencer.lastSequence, 0)
        XCTAssertEqual(classify(&sequencer, [1, 2, 2, 1, 4, 3, 4]), [
            .accept, .accept, .duplicate, .duplicate, .reject(.sequenceGap), .accept, .accept,
        ])
        XCTAssertEqual(sequencer.lastSequence, 4)
    }

    func testRecordsFromAnotherBootAreRejected() {
        var sequencer = Sequencer()
        _ = sequencer.confirmBoot(status(1, 1 ... 2))
        XCTAssertEqual(classify(&sequencer, [1, 2], boot: 2), [.reject(.unexpectedBoot), .reject(.unexpectedBoot)])
        XCTAssertEqual(sequencer.lastSequence, 0)
    }

    func testDurableBootContinuesFromTheDurablePosition() {
        let durable = WirePosition(bootID: bootID(1), sequence: 10)
        var sequencer = Sequencer(durablePosition: durable)
        XCTAssertNil(sequencer.confirmBoot(status(1, 9 ... 20)))
        XCTAssertEqual(classify(&sequencer, [9, 10, 12, 11]), [.duplicate, .duplicate, .reject(.sequenceGap), .accept])
        XCTAssertNil(sequencer.confirmBoot(status(1, 1 ... 20)))
        XCTAssertEqual(sequencer.lastSequence, 11)
        XCTAssertEqual(sequencer.durablePosition, durable)
    }

    func testNewBootIsObservableAndKeepsTheDurablePosition() {
        let durable = WirePosition(bootID: bootID(1), sequence: 10)
        var sequencer = Sequencer(durablePosition: durable)
        XCTAssertEqual(sequencer.confirmBoot(status(2, 1 ... 5)), .bootChanged(previous: bootID(1), current: bootID(2)))
        XCTAssertEqual(sequencer.durablePosition, durable)
        XCTAssertEqual(sequencer.lastSequence, 0)
        XCTAssertEqual(classify(&sequencer, [1, 2], boot: 2), [.accept, .accept])
        XCTAssertEqual(classify(&sequencer, [11], boot: 1), [.reject(.unexpectedBoot)])

        XCTAssertEqual(sequencer.confirmBoot(status(1, 10 ... 11)), .bootChanged(previous: bootID(2), current: bootID(1)))
        XCTAssertEqual(classify(&sequencer, [10, 11]), [.duplicate, .accept])
        XCTAssertEqual(sequencer.durablePosition, durable)
    }

    func testSequenceExhaustionNeverWraps() {
        var sequencer = Sequencer(durablePosition: WirePosition(bootID: bootID(1), sequence: .max - 2))
        _ = sequencer.confirmBoot(status(1, 1 ... .max))
        XCTAssertEqual(classify(&sequencer, [.max - 1, .max, .max, 1, 5, .max - 1]), [
            .accept, .accept, .duplicate, .reject(.sequenceExhausted), .reject(.sequenceExhausted), .reject(.sequenceExhausted),
        ])
        XCTAssertEqual(sequencer.confirmBoot(status(2, 1 ... 1)), .bootChanged(previous: bootID(1), current: bootID(2)))
        XCTAssertEqual(classify(&sequencer, [1, 2], boot: 2), [.accept, .accept])
    }

    func testExhaustedDurablePosition() {
        var sequencer = Sequencer(durablePosition: WirePosition(bootID: bootID(1), sequence: .max))
        _ = sequencer.confirmBoot(status(1))
        XCTAssertEqual(classify(&sequencer, [.max, 1]), [.duplicate, .reject(.sequenceExhausted)])
    }

    // MARK: - Baseline

    func testABaselineNeedsHeldRecordsAndNoUnmarkedLoss() {
        for (name, unknown) in [
            ("empty", status(1)),
            ("overwrite below the oldest", status(1, 5 ... 7, overwrittenThrough: 4)),
            ("tombstone", status(1, overwrittenThrough: 4)),
        ] {
            var sequencer = Sequencer()
            _ = sequencer.confirmBoot(unknown)
            XCTAssertNil(sequencer.lastSequence, name)
            XCTAssertEqual(classify(&sequencer, [3, 1]), [.reject(.baselineUnknown), .reject(.baselineUnknown)], name)
            XCTAssertNil(sequencer.lastSequence, name)
        }
    }

    /// After a reinstall, records below the oldest held were acknowledged by the earlier install.
    func testWithoutADurablePositionTheBaselineIsJustBelowTheOldestHeld() {
        for (available, baseline) in [(1 ... 5, UInt32(0)), (11 ... 12, 10), (UInt32.max ... .max, .max - 1)] {
            var sequencer = Sequencer()
            _ = sequencer.confirmBoot(status(1, available))
            XCTAssertEqual(sequencer.lastSequence, baseline)
        }
        var sequencer = Sequencer()
        _ = sequencer.confirmBoot(status(1, 11 ... 12))
        XCTAssertEqual(classify(&sequencer, [10, 12, 11, 12]), [.duplicate, .reject(.sequenceGap), .accept, .accept])
    }

    /// After a backup restore, the durable position is behind what the device already freed.
    func testAStaleDurablePositionIsRaisedToJustBelowTheOldestHeld() {
        var sequencer = Sequencer(durablePosition: WirePosition(bootID: bootID(1), sequence: 5))
        XCTAssertNil(sequencer.confirmBoot(status(1, 11 ... 12)))
        XCTAssertEqual(sequencer.lastSequence, 10)
        XCTAssertEqual(classify(&sequencer, [6, 11]), [.duplicate, .accept])
        XCTAssertEqual(sequencer.durablePosition, WirePosition(bootID: bootID(1), sequence: 5))
    }

    /// A reported overwrite beyond the position keeps the baseline until the loss is marked; the marked
    /// position then covers the acknowledged records between the overwrite and the oldest held.
    func testAStaleDurablePositionWithAnOverwriteWaitsForTheLoss() {
        var sequencer = Sequencer(durablePosition: WirePosition(bootID: bootID(1), sequence: 5))
        _ = sequencer.confirmBoot(status(1, 11 ... 12, overwrittenThrough: 8))
        XCTAssertEqual(sequencer.lastSequence, 5)
        XCTAssertTrue(sequencer.markLost(through: WirePosition(bootID: bootID(1), sequence: 10)))
        XCTAssertEqual(classify(&sequencer, [10, 11]), [.duplicate, .accept])

        var withoutPosition = Sequencer()
        _ = withoutPosition.confirmBoot(status(1, 11 ... 12, overwrittenThrough: 10))
        XCTAssertNil(withoutPosition.lastSequence)
        XCTAssertTrue(withoutPosition.markLost(through: WirePosition(bootID: bootID(1), sequence: 10)))
        XCTAssertEqual(classify(&withoutPosition, [11]), [.accept])
    }

    func testAnOverwriteAtOrBelowTheDurablePositionDoesNotHoldTheBaseline() {
        var sequencer = Sequencer(durablePosition: WirePosition(bootID: bootID(1), sequence: 10))
        _ = sequencer.confirmBoot(status(1, 11 ... 12, overwrittenThrough: 10))
        XCTAssertEqual(sequencer.lastSequence, 10)
        XCTAssertEqual(classify(&sequencer, [11]), [.accept])
    }

    func testAMissingFirstRecordIsAGapNotTheStart() {
        var sequencer = Sequencer()
        _ = sequencer.confirmBoot(status(1, 1 ... 5))
        XCTAssertEqual(classify(&sequencer, [2, 1, 2]), [.reject(.sequenceGap), .accept, .accept])
    }

    func testALaterStatusOfTheSameBootCanEstablishTheBaseline() {
        var sequencer = Sequencer()
        _ = sequencer.confirmBoot(status(1))
        XCTAssertNil(sequencer.confirmBoot(status(1, 2 ... 4, overwrittenThrough: 1)))
        XCTAssertNil(sequencer.lastSequence)
        XCTAssertNil(sequencer.confirmBoot(status(1, 2 ... 4)))
        XCTAssertEqual(sequencer.lastSequence, 1)
        XCTAssertEqual(classify(&sequencer, [2]), [.accept])

        XCTAssertNil(sequencer.confirmBoot(status(1, 1 ... 4)))
        XCTAssertNil(sequencer.confirmBoot(status(1)))
        XCTAssertNil(sequencer.confirmBoot(status(1, 3 ... 4, overwrittenThrough: 2)))
        XCTAssertEqual(sequencer.lastSequence, 2)
        XCTAssertNil(sequencer.confirmBoot(status(1, 6 ... 8)))
        XCTAssertEqual(sequencer.lastSequence, 5)
    }

    // MARK: - Device-reported loss

    private func established(at sequence: UInt32?, boot: UInt8 = 1) -> Sequencer {
        var sequencer = Sequencer(durablePosition: sequence.map { WirePosition(bootID: bootID(boot), sequence: $0) })
        _ = sequencer.confirmBoot(status(boot))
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

    func testMarkLostEstablishesTheInitialBaseline() {
        var sequencer = established(at: nil)
        for position in [lost(0), lost(4, boot: 2)] {
            XCTAssertFalse(sequencer.markLost(through: position))
            XCTAssertNil(sequencer.lastSequence)
        }
        XCTAssertTrue(sequencer.markLost(through: lost(4)))
        XCTAssertEqual(sequencer.lastSequence, 4)
        XCTAssertEqual(classify(&sequencer, [4, 6, 5]), [.duplicate, .reject(.sequenceGap), .accept])
    }

    func testMarkLostRejectsAnythingButForwardInTheActiveBoot() {
        var withoutBoot = Sequencer(durablePosition: lost(10))
        XCTAssertFalse(withoutBoot.markLost(through: lost(14)))
        XCTAssertNil(withoutBoot.activeBoot)
        XCTAssertNil(withoutBoot.lastSequence)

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
        XCTAssertEqual(classify(&sequencer, [.max, 1]), [.duplicate, .reject(.sequenceExhausted)])

        var exhausted = established(at: .max)
        for sequence: UInt32 in [0, 1, .max - 1, .max] {
            XCTAssertFalse(exhausted.markLost(through: lost(sequence)))
            XCTAssertEqual(exhausted.lastSequence, .max)
        }
        XCTAssertEqual(classify(&exhausted, [1]), [.reject(.sequenceExhausted)])
    }
}
