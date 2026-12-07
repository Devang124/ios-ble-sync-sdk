//
//  WireReceiverTests.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

import XCTest
@testable import BLESyncSDK

final class WireReceiverTests: XCTestCase {
    private func receive(_ receiver: inout WireReceiver, _ frames: [Data]) -> [WireEvent] {
        frames.flatMap { receiver.receive(notification($0)) }
    }

    func testStatusThenFragmentedRecords() {
        var receiver = WireReceiver()
        let records = (1 ... 3).map { wireRecord($0, payload: [UInt8](repeating: UInt8($0), count: 40)) }
        let events = receive(&receiver, [statusFrame(boot: 1, available: 1 ... 3)] + records.flatMap { recordFrames($0) })
        XCTAssertEqual(events, [
            .bootChanged(previous: nil, current: bootID(1)),
            .status(DeviceStatus(bootID: bootID(1), available: 1 ... 3)),
        ] + records.map(WireEvent.record))
        XCTAssertEqual(receiver.bufferedByteCount, 0)
    }

    func testFragmentSizeDoesNotChangeTheResult() throws {
        let records = (1 ... 5).map { wireRecord($0, payload: [UInt8](repeating: UInt8($0), count: Int($0) * 30)) }
        var results: [[WireEvent]] = []
        for chunkLength in [236, 97, 40, 25] {
            var receiver = WireReceiver()
            results.append(receive(&receiver, [statusFrame(boot: 1, available: 1 ... 5)] + records.flatMap { recordFrames($0, chunkLength: chunkLength) }))
        }
        XCTAssertEqual(results.first?.count, 7)
        XCTAssertTrue(results.allSatisfy { $0 == results[0] })
    }

    func testStatusOfTheSameBootDoesNotInterruptARecord() {
        var receiver = WireReceiver()
        let frames = recordFrames(wireRecord(1), chunkLength: 10)
        _ = receive(&receiver, [statusFrame(boot: 1, available: 1 ... 1)])
        let events = receive(&receiver, [frames[0], statusFrame(boot: 1)] + frames.dropFirst())
        XCTAssertEqual(events, [.status(DeviceStatus(bootID: bootID(1), available: nil)), .record(wireRecord(1))])
    }

    func testRetransmittedRecordsAreDuplicates() {
        let durable = WirePosition(bootID: bootID(1), sequence: 2)
        var receiver = WireReceiver(durablePosition: durable)
        let frames = (1 ... 4).flatMap { recordFrames(wireRecord($0), chunkLength: 10) }
        let events = receive(&receiver, [statusFrame(boot: 1)] + frames + recordFrames(wireRecord(4), chunkLength: 10))
        XCTAssertEqual(events, [
            .status(DeviceStatus(bootID: bootID(1), available: nil)),
            .record(wireRecord(3)),
            .record(wireRecord(4)),
        ])
        XCTAssertEqual(receiver.duplicatesDropped, 3)
    }

    func testChecksumFailureRequestsResyncAndRecovers() {
        var receiver = WireReceiver()
        var corrupted = recordFrames(wireRecord(2), chunkLength: 10)
        corrupted[corrupted.count - 1][9] ^= 0x01
        let events = receive(&receiver, [statusFrame(boot: 1, available: 1 ... 3)] + recordFrames(wireRecord(1)) + corrupted + recordFrames(wireRecord(3)))
        XCTAssertEqual(Array(events.dropFirst(2)), [
            .record(wireRecord(1)), .resyncNeeded(.checksumMismatch), .resyncNeeded(.sequenceGap),
        ])
        let resent = receive(&receiver, recordFrames(wireRecord(2)) + recordFrames(wireRecord(3)))
        XCTAssertEqual(resent, [.record(wireRecord(2)), .record(wireRecord(3))])
    }

    func testDroppedNotificationsResetReassembly() {
        var receiver = WireReceiver()
        let frames = recordFrames(wireRecord(1), chunkLength: 10)
        _ = receive(&receiver, [statusFrame(boot: 1), frames[0]])
        XCTAssertGreaterThan(receiver.bufferedByteCount, 0)
        let events = receiver.receive(notification(frames[1], droppedBefore: 2))
        XCTAssertEqual(events, [.resyncNeeded(.notificationsDropped), .resyncNeeded(.unexpectedFragment)])
        XCTAssertEqual(receiver.bufferedByteCount, 0)
    }

    func testBootChangeDiscardsThePartialRecordAndKeepsTheDurablePosition() {
        let durable = WirePosition(bootID: bootID(1), sequence: 7)
        var receiver = WireReceiver(durablePosition: durable)
        let frames = recordFrames(wireRecord(8), chunkLength: 10)
        _ = receive(&receiver, [statusFrame(boot: 1), frames[0]])

        let events = receive(&receiver, [statusFrame(boot: 2, available: 1 ... 1)] + frames.dropFirst())
        XCTAssertEqual(Array(events.prefix(3)), [
            .bootChanged(previous: bootID(1), current: bootID(2)),
            .status(DeviceStatus(bootID: bootID(2), available: 1 ... 1)),
            .resyncNeeded(.unexpectedFragment),
        ])
        XCTAssertEqual(receiver.durablePosition, durable)
        XCTAssertEqual(receiver.activeBoot, bootID(2))

        let mixed = receive(&receiver, recordFrames(wireRecord(8)) + recordFrames(wireRecord(1, boot: 2)))
        XCTAssertEqual(mixed, [.resyncNeeded(.unexpectedBoot), .record(wireRecord(1, boot: 2))])
    }

    func testAStatusHoldingRecordsWithoutAnOverwriteEstablishesTheBaseline() {
        for (name, status) in [
            ("empty", statusFrame(boot: 1)),
            ("overwrite", statusFrame(boot: 1, available: 2 ... 3, overwrittenThrough: 1)),
            ("tombstone", statusFrame(boot: 1, overwrittenThrough: 1)),
        ] {
            var receiver = WireReceiver()
            let unknown = receive(&receiver, [status] + recordFrames(wireRecord(2)) + recordFrames(wireRecord(1)))
            XCTAssertEqual(Array(unknown.dropFirst(2)), [.resyncNeeded(.baselineUnknown), .resyncNeeded(.baselineUnknown)], name)

            let events = receive(&receiver, [statusFrame(boot: 1, available: 1 ... 3)] + recordFrames(wireRecord(2)) + recordFrames(wireRecord(1)))
            XCTAssertEqual(events, [
                .status(DeviceStatus(bootID: bootID(1), available: 1 ... 3)), .resyncNeeded(.sequenceGap), .record(wireRecord(1)),
            ], name)
        }
    }

    func testMarkLostEstablishesTheBaselineAfterAnOverwriteOrTombstone() {
        for status in [statusFrame(boot: 1, available: 4 ... 5, overwrittenThrough: 3), statusFrame(boot: 1, overwrittenThrough: 3)] {
            var receiver = WireReceiver()
            let tombstone = receive(&receiver, [status])
            XCTAssertEqual(tombstone.count, 2)
            XCTAssertFalse(receiver.markLost(through: WirePosition(bootID: bootID(2), sequence: 3)))
            XCTAssertTrue(receiver.markLost(through: WirePosition(bootID: bootID(1), sequence: 3)))
            XCTAssertFalse(receiver.markLost(through: WirePosition(bootID: bootID(1), sequence: 3)))
            XCTAssertEqual(receive(&receiver, recordFrames(wireRecord(3)) + recordFrames(wireRecord(4))), [.record(wireRecord(4))])
            XCTAssertEqual(receiver.duplicatesDropped, 1)
        }
    }

    func testMalformedTombstonesAreRejectedWithoutChangingTheBoot() {
        var receiver = WireReceiver(durablePosition: WirePosition(bootID: bootID(1), sequence: 2))
        _ = receive(&receiver, [statusFrame(boot: 1)])
        let tombstone = [UInt8](statusFrame(boot: 2, overwrittenThrough: 9))
        for frame in [Array(tombstone.dropLast()), tombstone + [0], Array(tombstone.dropLast(4)) + [0, 0, 0, 0]] {
            XCTAssertEqual(receiver.receive(notification(Data(frame))), [.resyncNeeded(.malformedFrame)])
            XCTAssertEqual(receiver.activeBoot, bootID(1))
        }
        XCTAssertEqual(receive(&receiver, recordFrames(wireRecord(3))), [.record(wireRecord(3))])
    }

    func testAStatusAboveTheFirstSequenceWithoutAnOverwriteStartsBelowTheOldest() {
        var receiver = WireReceiver()
        let events = receive(&receiver, [statusFrame(boot: 1, available: 11 ... 12)] + recordFrames(wireRecord(11)) + recordFrames(wireRecord(12)))
        XCTAssertEqual(events, [
            .bootChanged(previous: nil, current: bootID(1)), .status(DeviceStatus(bootID: bootID(1), available: 11 ... 12)),
            .record(wireRecord(11)), .record(wireRecord(12)),
        ])
    }

    func testRecordsBeforeStatusAreRejected() {
        var receiver = WireReceiver()
        XCTAssertEqual(receive(&receiver, recordFrames(wireRecord(1))), [.resyncNeeded(.bootNotEstablished)])
    }

    func testRecordIDMustMatchTheFragmentSequence() throws {
        var receiver = WireReceiver()
        let body = try XCTUnwrap(ReferenceWireFormat.encodeRecord(wireRecord(6)))
        let frames = fragments(of: body, sequence: 5, chunkLength: 50).map { ReferenceWireFormat.encodeFragment($0)! }
        let events = receive(&receiver, [statusFrame(boot: 1)] + frames)
        XCTAssertEqual(events.last, .resyncNeeded(.recordIDMismatch))
    }

    func testFrameFaultsAreReported() {
        var receiver = WireReceiver()
        XCTAssertEqual(receiver.receive(notification(Data(count: 245))), [.resyncNeeded(.frameTooLarge)])
        XCTAssertEqual(receiver.receive(notification(Data([1, 0x7F]))), [.resyncNeeded(.unknownMessageType)])
        XCTAssertEqual(receiver.receive(notification(Data())), [.resyncNeeded(.malformedFrame)])
        XCTAssertEqual(receiver.bufferedByteCount, 0)
    }

    func testRandomNotificationsStayBoundedAndDeterministic() {
        func run() -> [WireEvent] {
            var random = SplitMix64(seed: 0x5EED_0004)
            var receiver = WireReceiver()
            var events: [WireEvent] = []
            let valid = [statusFrame(boot: 1, available: 1 ... 4)] + (1 ... 4).flatMap { recordFrames(wireRecord($0), chunkLength: 8) }
            for _ in 0 ..< 5_000 {
                var data = valid[Int(random.next() % UInt64(valid.count))]
                if random.next() % 3 == 0, !data.isEmpty {
                    data[Int(random.next() % UInt64(data.count))] ^= UInt8(truncatingIfNeeded: random.next() | 1)
                }
                events += receiver.receive(notification(data, droppedBefore: Int(random.next() % 10 == 0 ? 1 : 0)))
                XCTAssertLessThanOrEqual(receiver.bufferedByteCount, WireLimits.reference.maxRecordLength)
            }
            return events
        }
        let first = run()
        XCTAssertFalse(first.isEmpty)
        XCTAssertEqual(first, run())
    }
}
