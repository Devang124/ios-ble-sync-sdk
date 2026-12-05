//
//  ReferenceWireFormatTests.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

import XCTest
@testable import BLESyncSDK

final class ReferenceWireFormatTests: XCTestCase {
    private let limits = WireLimits.reference

    private func decode(_ bytes: [UInt8], limits: WireLimits = .reference) -> Result<ReferenceWireFormat.Frame, WireFault> {
        ReferenceWireFormat.decodeFrame(Data(bytes), limits: limits)
    }

    /// Builds a record body with a valid CRC from raw fields, so malformed layouts can be tested.
    private func body(boot: [UInt8] = [1], sequence: UInt32 = 1, payloadLength: UInt16? = nil,
                      payload: [UInt8] = [9], trailing: [UInt8] = []) -> [UInt8] {
        var writer = ByteWriter()
        writer.append(UInt8(boot.count))
        writer.bytes += boot
        writer.append(sequence)
        writer.append(UInt64(1000))
        writer.append(UInt8(7))
        writer.append(payloadLength ?? UInt16(payload.count))
        writer.bytes += payload + trailing
        writer.append(CRC32.checksum(writer.bytes))
        return writer.bytes
    }

    // MARK: - Limits

    func testReferenceLimitsAreConsistent() {
        XCTAssertEqual(limits.maxRecordLength, limits.maxPayloadLength + ReferenceWireFormat.maxRecordOverhead)
        XCTAssertGreaterThanOrEqual(limits.maxFragmentCount * (limits.maxFrameLength - ReferenceWireFormat.fragmentHeaderLength), limits.maxRecordLength)
    }

    func testInconsistentLimitsAreRejected() {
        XCTAssertNil(WireLimits(maxFrameLength: 8, maxPayloadLength: 0, maxFragmentCount: 255))
        XCTAssertNil(WireLimits(maxFrameLength: 244, maxPayloadLength: -1, maxFragmentCount: 8))
        XCTAssertNil(WireLimits(maxFrameLength: 244, maxPayloadLength: Int(UInt16.max) + 1, maxFragmentCount: 255))
        XCTAssertNil(WireLimits(maxFrameLength: 244, maxPayloadLength: 16, maxFragmentCount: 0))
        XCTAssertNil(WireLimits(maxFrameLength: 244, maxPayloadLength: 16, maxFragmentCount: 256))
        XCTAssertNotNil(WireLimits(maxFrameLength: 108, maxPayloadLength: 64, maxFragmentCount: 1))
        XCTAssertNil(WireLimits(maxFrameLength: 108, maxPayloadLength: 65, maxFragmentCount: 1))
    }

    func testExtremeLimitValuesNeverTrap() {
        XCTAssertNil(WireLimits(maxFrameLength: .min, maxPayloadLength: 16, maxFragmentCount: 8))
        XCTAssertNil(WireLimits(maxFrameLength: 244, maxPayloadLength: .min, maxFragmentCount: 8))
        XCTAssertNil(WireLimits(maxFrameLength: 244, maxPayloadLength: .max, maxFragmentCount: 8))
        XCTAssertNil(WireLimits(maxFrameLength: 244, maxPayloadLength: 16, maxFragmentCount: .min))
        XCTAssertNil(WireLimits(maxFrameLength: 244, maxPayloadLength: 16, maxFragmentCount: .max))
        XCTAssertNil(WireLimits(maxFrameLength: .min, maxPayloadLength: .min, maxFragmentCount: .min))
        XCTAssertNil(WireLimits(maxFrameLength: .max, maxPayloadLength: .max, maxFragmentCount: .max))
        let widest = WireLimits(maxFrameLength: .max, maxPayloadLength: Int(UInt16.max), maxFragmentCount: Int(UInt8.max))
        XCTAssertEqual(widest?.maxRecordLength, Int(UInt16.max) + ReferenceWireFormat.maxRecordOverhead)
        XCTAssertNotNil(WireLimits(maxFrameLength: .max, maxPayloadLength: 0, maxFragmentCount: 1))
    }

    // MARK: - Records

    func testRecordRoundTrip() throws {
        let record = wireRecord(42)
        let body = try XCTUnwrap(ReferenceWireFormat.encodeRecord(record))
        let decoded = try ReferenceWireFormat.decodeRecord(body, limits: limits).get()
        XCTAssertEqual(decoded.record, record)
        XCTAssertEqual(decoded.sequence, 42)
    }

    func testLargestRecordFitsTheLimits() throws {
        let record = BLERecord(
            id: BLERecord.ID(bootID: BootID(rawValue: Data(repeating: 1, count: 16)), recordID: ReferenceWireFormat.recordID(.max)),
            timestamp: Date(timeIntervalSince1970: 0),
            type: RecordType(rawValue: Data([0xFF])),
            payload: Data(repeating: 0x5A, count: limits.maxPayloadLength)
        )
        let body = try XCTUnwrap(ReferenceWireFormat.encodeRecord(record))
        XCTAssertEqual(body.count, limits.maxRecordLength)
        let decoded = try ReferenceWireFormat.decodeRecord(body, limits: limits).get()
        XCTAssertEqual(decoded.record, record)
        XCTAssertEqual(decoded.sequence, .max)
    }

    func testRecordsOutsideTheReferenceLayoutAreNotEncoded() {
        let base = wireRecord(1)
        func with(boot: Data = Data([1]), recordID: Data? = nil, type: Data = Data([7]), time: Double = 1) -> BLERecord {
            BLERecord(id: BLERecord.ID(bootID: BootID(rawValue: boot), recordID: RecordID(rawValue: recordID ?? base.id.recordID.rawValue)),
                      timestamp: Date(timeIntervalSince1970: time), type: RecordType(rawValue: type), payload: Data())
        }
        XCTAssertNotNil(ReferenceWireFormat.encodeRecord(with()))
        XCTAssertNil(ReferenceWireFormat.encodeRecord(with(boot: Data())))
        XCTAssertNil(ReferenceWireFormat.encodeRecord(with(boot: Data(count: 17))))
        XCTAssertNil(ReferenceWireFormat.encodeRecord(with(recordID: Data([1, 2, 3]))))
        XCTAssertNil(ReferenceWireFormat.encodeRecord(with(type: Data([1, 2]))))
        XCTAssertNil(ReferenceWireFormat.encodeRecord(with(time: -1)))
    }

    func testEveryCorruptedRecordByteFailsTheChecksum() throws {
        let body = try XCTUnwrap(ReferenceWireFormat.encodeRecord(wireRecord(3)))
        for index in body.indices {
            var corrupted = body
            corrupted[index] ^= 0x40
            guard case .failure(.checksumMismatch) = ReferenceWireFormat.decodeRecord(corrupted, limits: limits) else {
                return XCTFail("byte \(index) not detected")
            }
        }
    }

    func testMalformedRecordsWithValidChecksum() {
        func fault(_ body: [UInt8], limits: WireLimits = .reference) -> WireFault? {
            if case let .failure(fault) = ReferenceWireFormat.decodeRecord(body, limits: limits) { return fault }
            return nil
        }
        XCTAssertNil(fault(body()))
        XCTAssertEqual(fault([1, 2, 3]), .malformedRecord)
        XCTAssertEqual(fault(body(boot: [])), .malformedRecord)
        XCTAssertEqual(fault(body(boot: [UInt8](repeating: 1, count: 17))), .malformedRecord)
        XCTAssertEqual(fault(body(payloadLength: 2)), .malformedRecord)
        XCTAssertEqual(fault(body(payloadLength: 0)), .malformedRecord)
        XCTAssertEqual(fault(body(trailing: [0])), .malformedRecord)
        let small = WireLimits(maxFrameLength: 244, maxPayloadLength: 4, maxFragmentCount: 8)!
        XCTAssertNil(fault(body(payload: [1, 2, 3, 4]), limits: small))
        XCTAssertEqual(fault(body(payload: [1, 2, 3, 4, 5]), limits: small), .payloadTooLarge)
    }

    // MARK: - Frames

    func testFrameRoundTrips() throws {
        let fragment = RecordFragment(sequence: .max, index: 2, count: 3, chunk: [1, 2, 3])
        XCTAssertEqual(try decode([UInt8](ReferenceWireFormat.encodeFragment(fragment))).get(), .fragment(fragment))
        for status in [
            DeviceStatus(bootID: bootID(1), available: nil),
            DeviceStatus(bootID: bootID(2), available: 0 ... .max),
            DeviceStatus(bootID: BootID(rawValue: Data(repeating: 3, count: 16)), available: 7 ... 7),
        ] {
            let data = try XCTUnwrap(ReferenceWireFormat.encodeStatus(status))
            XCTAssertEqual(try decode([UInt8](data)).get(), .status(status))
        }
        XCTAssertNil(ReferenceWireFormat.encodeStatus(DeviceStatus(bootID: BootID(rawValue: Data()), available: nil)))
    }

    func testFrameSizeIsCheckedBeforeDecoding() throws {
        let header: [UInt8] = [1, 0x01, 1, 0, 0, 0, 0, 1]
        let maximum = header + [UInt8](repeating: 0xEE, count: limits.maxFrameLength - header.count)
        guard case let .fragment(fragment) = try decode(maximum).get() else { return XCTFail() }
        XCTAssertEqual(fragment.chunk.count, limits.maxFrameLength - ReferenceWireFormat.fragmentHeaderLength)
        XCTAssertEqual(decode(maximum + [0]), .failure(.frameTooLarge))
        XCTAssertEqual(ReferenceWireFormat.decodeFrame(Data(count: 1 << 20), limits: limits), .failure(.frameTooLarge))
    }

    func testVersionAndTypeAreChecked() {
        XCTAssertEqual(decode([]), .failure(.malformedFrame))
        XCTAssertEqual(decode([1]), .failure(.malformedFrame))
        XCTAssertEqual(decode([2, 0x01, 1, 0, 0, 0, 0, 1, 9]), .failure(.unsupportedVersion))
        XCTAssertEqual(decode([1, 0x7F]), .failure(.unknownMessageType))
        XCTAssertEqual(decode([1, 0x82, 0]), .failure(.unknownMessageType))
    }

    func testTruncatedFramesAreMalformed() throws {
        let status = try XCTUnwrap(ReferenceWireFormat.encodeStatus(DeviceStatus(bootID: bootID(1), available: 1 ... 9)))
        for length in 0 ..< status.count {
            XCTAssertEqual(decode(Array(status.prefix(length))), .failure(.malformedFrame), "length \(length)")
        }
        let fragment = ReferenceWireFormat.encodeFragment(RecordFragment(sequence: 1, index: 0, count: 1, chunk: [1]))
        for length in 0 ..< ReferenceWireFormat.fragmentHeaderLength {
            XCTAssertEqual(decode(Array(fragment.prefix(length))), .failure(.malformedFrame), "length \(length)")
        }
    }

    func testMalformedStatusFrames() {
        XCTAssertEqual(decode([1, 0x02, 0, 0]), .failure(.malformedFrame))
        XCTAssertEqual(decode([1, 0x02, 17] + [UInt8](repeating: 1, count: 17) + [0]), .failure(.malformedFrame))
        XCTAssertEqual(decode([1, 0x02, 1, 5, 2]), .failure(.malformedFrame))
        XCTAssertEqual(decode([1, 0x02, 1, 5, 1, 9, 0, 0, 0, 8, 0, 0, 0]), .failure(.malformedFrame))
        XCTAssertEqual(decode([1, 0x02, 1, 5, 0, 0]), .failure(.malformedFrame))
    }

    // MARK: - Commands and cursors

    func testCommandRoundTrips() throws {
        for command in [DeviceCommand.statusRequest, .ack(cursor: Data([1, 2])), .resume(after: nil),
                        .resume(after: Data([3])), .ack(cursor: Data(count: 255)), .resume(after: Data(count: 255))] {
            let data = try XCTUnwrap(ReferenceWireFormat.encodeCommand(command))
            XCTAssertEqual(ReferenceWireFormat.decodeCommand(data), command)
            XCTAssertNil(ReferenceWireFormat.decodeCommand(data + [0]))
        }
        XCTAssertNil(ReferenceWireFormat.encodeCommand(.ack(cursor: Data(count: 256))))
        XCTAssertNil(ReferenceWireFormat.encodeCommand(.resume(after: Data(count: 256))))
        XCTAssertNil(ReferenceWireFormat.decodeCommand(Data([1, 0x83, 2])))
        XCTAssertNil(ReferenceWireFormat.decodeCommand(Data([1, 0x01])))
    }

    func testOversizedCommandsAreRejected() throws {
        let largest = try XCTUnwrap(ReferenceWireFormat.encodeCommand(.resume(after: Data(count: 255))))
        XCTAssertEqual(largest.count, ReferenceWireFormat.maxCommandLength)
        XCTAssertEqual(ReferenceWireFormat.decodeCommand(largest), .resume(after: Data(count: 255)))
        XCTAssertNil(ReferenceWireFormat.decodeCommand(largest + [0]))
        XCTAssertNil(ReferenceWireFormat.decodeCommand(Data([1, 0x82, 0]) + Data(count: 1 << 20)))
    }

    func testCursorRoundTrip() throws {
        let position = WirePosition(bootID: bootID(4), sequence: .max)
        let cursor = try XCTUnwrap(ReferenceWireFormat.cursor(for: position))
        XCTAssertEqual(ReferenceWireFormat.position(fromCursor: cursor), position)
        XCTAssertNil(ReferenceWireFormat.position(fromCursor: cursor + [0]))
        XCTAssertNil(ReferenceWireFormat.position(fromCursor: cursor.dropLast()))
        XCTAssertNil(ReferenceWireFormat.cursor(for: WirePosition(bootID: BootID(rawValue: Data()), sequence: 1)))
        XCTAssertEqual(ReferenceWireFormat.sequence(of: ReferenceWireFormat.recordID(0x0102_0304)), 0x0102_0304)
        XCTAssertNil(ReferenceWireFormat.sequence(of: RecordID(rawValue: Data([1, 2]))))
    }

    func testRecordCursorUsesTheRecordsBootAndSequence() {
        XCTAssertEqual(ReferenceWireFormat.cursor(for: wireRecord(7, boot: 3)), wireCursor(7, boot: 3))
        let foreign = BLERecord(id: BLERecord.ID(bootID: bootID(1), recordID: RecordID(rawValue: Data([1, 2]))),
                                timestamp: Date(), type: RecordType(rawValue: Data([7])), payload: Data())
        XCTAssertNil(ReferenceWireFormat.cursor(for: foreign))
    }

    // MARK: - Resume rules

    /// By default the durable position is a received record, as after a record commit.
    private func plan(_ durable: Data?, boot: UInt8 = 1, _ available: ClosedRange<UInt32>?,
                      record: BLERecord.ID?? = .none) -> ReferenceWireFormat.ResumePlan {
        let received = durable.flatMap(ReferenceWireFormat.position(fromCursor:)).map {
            BLERecord.ID(bootID: $0.bootID, recordID: ReferenceWireFormat.recordID($0.sequence))
        }
        return ReferenceWireFormat.resumePlan(durableCursor: durable, durableRecord: record ?? received,
                                              status: DeviceStatus(bootID: bootID(boot), available: available))
    }

    private func loss(after last: UInt32?, through: UInt32, boot: UInt8 = 1) -> ReferenceWireFormat.ResumePlan {
        let report = DataLossReport(lastRecordBeforeLoss: last.map { wireRecord($0, boot: boot).id })
        return .recordLoss(report, cursor: wireCursor(through, boot: boot),
                           through: WirePosition(bootID: bootID(boot), sequence: through))
    }

    func testWithoutADurableCursorForTheBootEverythingIsRequested() {
        XCTAssertEqual(plan(nil, nil), .requestAll)
        XCTAssertEqual(plan(nil, 5 ... 9), .requestAll)
        XCTAssertEqual(plan(Data([0xFF]), 5 ... 9), .requestAll)
        XCTAssertEqual(plan(wireCursor(10), boot: 2, nil), .requestAll)
        XCTAssertEqual(plan(wireCursor(10), boot: 2, 0 ... 3), .requestAll)
        XCTAssertEqual(plan(wireCursor(10), boot: 2, 50 ... 60), .requestAll)
    }

    func testSameBootContinuesUnlessTheDeviceShowsAGap() {
        let durable = wireCursor(10)
        XCTAssertEqual(plan(durable, nil), .continueBoot(cursor: durable))
        XCTAssertEqual(plan(durable, 3 ... 20), .continueBoot(cursor: durable))
        XCTAssertEqual(plan(durable, 10 ... 20), .continueBoot(cursor: durable))
        XCTAssertEqual(plan(durable, 11 ... 20), .continueBoot(cursor: durable))
        XCTAssertEqual(plan(durable, 12 ... 20), loss(after: 10, through: 11))
        XCTAssertEqual(plan(durable, 30 ... 30), loss(after: 10, through: 29))
    }

    func testResumePlanAtSequenceBoundaries() {
        XCTAssertEqual(plan(wireCursor(0), .max ... .max), loss(after: 0, through: .max - 1))
        XCTAssertEqual(plan(wireCursor(.max - 2), .max ... .max), loss(after: .max - 2, through: .max - 1))
        XCTAssertEqual(plan(wireCursor(.max - 1), .max ... .max), .continueBoot(cursor: wireCursor(.max - 1)))
        XCTAssertEqual(plan(wireCursor(.max), .max ... .max), .continueBoot(cursor: wireCursor(.max)))
        XCTAssertEqual(plan(wireCursor(.max), 0 ... 5), .continueBoot(cursor: wireCursor(.max)))
    }

    func testLossReportNamesOnlyTheReceivedRecordAtTheDurablePosition() {
        let durable = wireCursor(10)
        XCTAssertEqual(plan(durable, 12 ... 20), loss(after: 10, through: 11))
        XCTAssertEqual(plan(durable, 12 ... 20, record: .some(nil)), loss(after: nil, through: 11))
        XCTAssertEqual(plan(durable, 12 ... 20, record: wireRecord(9).id), loss(after: nil, through: 11))
        XCTAssertEqual(plan(durable, 12 ... 20, record: wireRecord(10, boot: 2).id), loss(after: nil, through: 11))
        XCTAssertEqual(plan(durable, 12 ... 20, record: makeRecord(10).id), loss(after: nil, through: 11))
    }

    func testConsecutiveLossRangesDoNotNameAnUnreceivedRecord() {
        let first = plan(wireCursor(10), 15 ... 20)
        XCTAssertEqual(first, loss(after: 10, through: 14))
        guard case let .recordLoss(_, cursor, _) = first else { return XCTFail("expected a loss") }
        XCTAssertEqual(plan(cursor, 30 ... 40, record: .some(nil)), loss(after: nil, through: 29))
    }

    func testFaultResumeCursorOnlyForTheActiveBoot() {
        let durable = wireCursor(10)
        XCTAssertEqual(ReferenceWireFormat.resumeCursor(durableCursor: durable, activeBoot: bootID(1)), durable)
        XCTAssertNil(ReferenceWireFormat.resumeCursor(durableCursor: durable, activeBoot: bootID(2)))
        XCTAssertNil(ReferenceWireFormat.resumeCursor(durableCursor: durable, activeBoot: nil))
        XCTAssertNil(ReferenceWireFormat.resumeCursor(durableCursor: nil, activeBoot: bootID(1)))
        XCTAssertNil(ReferenceWireFormat.resumeCursor(durableCursor: Data([0xFF]), activeBoot: bootID(1)))
    }

    // MARK: - Robustness

    func testSeededRandomInputNeverTraps() {
        var random = SplitMix64(seed: 0xB1E)
        for _ in 0 ..< 5_000 {
            let length = Int(random.next() % 300)
            var bytes = (0 ..< length).map { _ in UInt8(truncatingIfNeeded: random.next()) }
            if length > 1, random.next() % 2 == 0 {
                bytes[0] = 1
            }
            _ = decode(bytes)
            _ = ReferenceWireFormat.decodeCommand(Data(bytes))
            _ = ReferenceWireFormat.position(fromCursor: Data(bytes))
            if case .success = ReferenceWireFormat.decodeRecord(bytes, limits: limits) {
                XCTFail("random bytes decoded as a record")
            }
        }
    }
}
