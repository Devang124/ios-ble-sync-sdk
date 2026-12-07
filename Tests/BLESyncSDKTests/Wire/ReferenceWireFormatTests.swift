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
        XCTAssertNil(ReferenceWireFormat.encodeRecord(with(recordID: Data([0, 0, 0, 0]))))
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
        XCTAssertEqual(fault(body(sequence: 0)), .malformedRecord)
        let small = WireLimits(maxFrameLength: 244, maxPayloadLength: 4, maxFragmentCount: 8)!
        XCTAssertNil(fault(body(payload: [1, 2, 3, 4]), limits: small))
        XCTAssertEqual(fault(body(payload: [1, 2, 3, 4, 5]), limits: small), .payloadTooLarge)
    }

    // MARK: - Record frames

    func testRecordFramesMatchTheFragmentLayoutAndReassemble() throws {
        let record = wireRecord(4, payload: [UInt8](repeating: 0x5A, count: 120))
        let bodyLength = try XCTUnwrap(ReferenceWireFormat.encodeRecord(record)).count
        for chunkLength in [1, 16, 97, bodyLength, bodyLength + 5] {
            let frames = try XCTUnwrap(ReferenceWireFormat.recordFrames(for: record, chunkLength: chunkLength))
            XCTAssertEqual(frames, recordFrames(record, chunkLength: chunkLength), "chunk length \(chunkLength)")
            var receiver = WireReceiver(
                limits: WireLimits(maxFrameLength: 1_024, maxPayloadLength: 1_024, maxFragmentCount: 255)!,
                durablePosition: WirePosition(bootID: bootID(1), sequence: 3)
            )
            let events = ([statusFrame(boot: 1)] + frames).flatMap { receiver.receive(notification($0)) }
            XCTAssertEqual(events.last, .record(record), "chunk length \(chunkLength)")
        }
    }

    func testTheLargestChunkLengthGivesOneFragmentWithTheWholeBody() throws {
        let record = wireRecord(4, payload: [UInt8](repeating: 0x5A, count: 120))
        let body = try XCTUnwrap(ReferenceWireFormat.encodeRecord(record))
        let frames = try XCTUnwrap(ReferenceWireFormat.recordFrames(for: record, chunkLength: .max))
        XCTAssertEqual(frames.count, 1)
        let frame = try XCTUnwrap(frames.first)
        XCTAssertEqual(decode([UInt8](frame), limits: WireLimits(maxFrameLength: 2_048, maxPayloadLength: 1_024, maxFragmentCount: 1)!),
                       .success(.fragment(RecordFragment(sequence: 4, index: 0, count: 1, chunk: body))))
    }

    func testSequenceZeroIsNeverAFragment() {
        XCTAssertNil(ReferenceWireFormat.encodeFragment(RecordFragment(sequence: 0, index: 0, count: 1, chunk: [9])))
        XCTAssertEqual(ReferenceWireFormat.encodeFragment(RecordFragment(sequence: 1, index: 0, count: 1, chunk: [9])),
                       Data([1, 0x01, 1, 0, 0, 0, 0, 1, 9]))
        XCTAssertNil(ReferenceWireFormat.recordFrames(for: wireRecord(0), chunkLength: 16))
        XCTAssertEqual(decode([1, 0x01, 0, 0, 0, 0, 0, 1, 9]), .failure(.malformedFrame))
        XCTAssertEqual(try decode([1, 0x01, 1, 0, 0, 0, 0, 1, 9]).get(),
                       .fragment(RecordFragment(sequence: 1, index: 0, count: 1, chunk: [9])))
    }

    func testRecordFramesRejectWhatCannotBeSent() {
        XCTAssertNil(ReferenceWireFormat.recordFrames(for: wireRecord(1), chunkLength: 0))
        XCTAssertNil(ReferenceWireFormat.recordFrames(for: wireRecord(1), chunkLength: -1))
        let twoByteType = BLERecord(id: wireRecord(1).id, timestamp: wireRecord(1).timestamp, type: RecordType(rawValue: Data([1, 2])), payload: Data())
        XCTAssertNil(ReferenceWireFormat.recordFrames(for: twoByteType, chunkLength: 16))
        XCTAssertEqual(ReferenceWireFormat.recordFrames(for: wireRecord(1, payload: [UInt8](repeating: 1, count: 233)), chunkLength: 1)?.count, 255)
        XCTAssertNil(ReferenceWireFormat.recordFrames(for: wireRecord(1, payload: [UInt8](repeating: 1, count: 234)), chunkLength: 1))
    }

    // MARK: - Frames

    func testFrameRoundTrips() throws {
        let fragment = RecordFragment(sequence: .max, index: 2, count: 3, chunk: [1, 2, 3])
        XCTAssertEqual(try decode([UInt8](XCTUnwrap(ReferenceWireFormat.encodeFragment(fragment)))).get(), .fragment(fragment))
        for status in [
            DeviceStatus(bootID: bootID(1), available: nil),
            DeviceStatus(bootID: bootID(2), available: 1 ... .max),
            DeviceStatus(bootID: BootID(rawValue: Data(repeating: 3, count: 16)), available: 7 ... 7),
            DeviceStatus(bootID: bootID(6), available: 7 ... 9, overwrittenThrough: 1),
            DeviceStatus(bootID: bootID(7), available: .max ... .max, overwrittenThrough: .max - 1),
            DeviceStatus(bootID: bootID(4), available: nil, overwrittenThrough: 1),
            DeviceStatus(bootID: bootID(5), available: nil, overwrittenThrough: .max),
        ] {
            let data = try XCTUnwrap(ReferenceWireFormat.encodeStatus(status))
            XCTAssertEqual(try decode([UInt8](data)).get(), .status(status))
        }
        XCTAssertNil(ReferenceWireFormat.encodeStatus(DeviceStatus(bootID: BootID(rawValue: Data()), available: nil)))
    }

    func testStatusGoldenBytes() throws {
        func encoded(_ available: ClosedRange<UInt32>?, _ overwrittenThrough: UInt32? = nil) throws -> [UInt8] {
            try [UInt8](XCTUnwrap(ReferenceWireFormat.encodeStatus(
                DeviceStatus(bootID: bootID(5), available: available, overwrittenThrough: overwrittenThrough)
            )))
        }
        XCTAssertEqual(try encoded(nil), [1, 0x02, 2, 0x05, 0xB0, 0])
        XCTAssertEqual(try encoded(3 ... 0x0102), [1, 0x02, 2, 0x05, 0xB0, 1, 3, 0, 0, 0, 0x02, 0x01, 0, 0, 0, 0, 0, 0])
        XCTAssertEqual(try encoded(11 ... 12, 10), [1, 0x02, 2, 0x05, 0xB0, 1, 11, 0, 0, 0, 12, 0, 0, 0, 10, 0, 0, 0])
        XCTAssertEqual(try decode([1, 0x02, 2, 0x05, 0xB0, 1, 11, 0, 0, 0, 12, 0, 0, 0, 0, 0, 0, 0]).get(),
                       .status(DeviceStatus(bootID: bootID(5), available: 11 ... 12)))
        XCTAssertEqual(try decode([1, 0x02, 2, 0x05, 0xB0, 1, 11, 0, 0, 0, 12, 0, 0, 0, 10, 0, 0, 0]).get(),
                       .status(DeviceStatus(bootID: bootID(5), available: 11 ... 12, overwrittenThrough: 10)))
        XCTAssertEqual(try encoded(nil, 9), [1, 0x02, 2, 0x05, 0xB0, 2, 9, 0, 0, 0])
        XCTAssertEqual(try decode([1, 0x02, 2, 0x05, 0xB0, 2, 9, 0, 0, 0]).get(),
                       .status(DeviceStatus(bootID: bootID(5), available: nil, overwrittenThrough: 9)))
    }

    func testStatusWithSequenceZeroOrAnOverwriteNotBelowTheOldestIsNotEncoded() {
        for status in [
            DeviceStatus(bootID: bootID(1), available: 0 ... 5),
            DeviceStatus(bootID: bootID(1), available: nil, overwrittenThrough: 0),
            DeviceStatus(bootID: bootID(1), available: 4 ... 5, overwrittenThrough: 0),
            DeviceStatus(bootID: bootID(1), available: 4 ... 5, overwrittenThrough: 4),
            DeviceStatus(bootID: bootID(1), available: 1 ... 5, overwrittenThrough: 3),
        ] {
            XCTAssertNil(ReferenceWireFormat.encodeStatus(status))
        }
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
        let fragment = try XCTUnwrap(ReferenceWireFormat.encodeFragment(RecordFragment(sequence: 1, index: 0, count: 1, chunk: [1])))
        for length in 0 ..< ReferenceWireFormat.fragmentHeaderLength {
            XCTAssertEqual(decode(Array(fragment.prefix(length))), .failure(.malformedFrame), "length \(length)")
        }
    }

    func testMalformedStatusFrames() {
        XCTAssertEqual(decode([1, 0x02, 0, 0]), .failure(.malformedFrame))
        XCTAssertEqual(decode([1, 0x02, 17] + [UInt8](repeating: 1, count: 17) + [0]), .failure(.malformedFrame))
        XCTAssertEqual(decode([1, 0x02, 1, 5, 2]), .failure(.malformedFrame))
        XCTAssertEqual(decode([1, 0x02, 1, 5, 1, 9, 0, 0, 0, 8, 0, 0, 0, 0, 0, 0, 0]), .failure(.malformedFrame))
        XCTAssertEqual(decode([1, 0x02, 1, 5, 0, 0]), .failure(.malformedFrame))
        XCTAssertEqual(decode([1, 0x02, 1, 5, 1, 0, 0, 0, 0, 8, 0, 0, 0, 0, 0, 0, 0]), .failure(.malformedFrame))
    }

    func testFlagOneOverwriteMustBeBelowTheOldestAndTheBodyExactlyTwelveBytes() {
        let range: [UInt8] = [1, 0x02, 1, 5, 1, 11, 0, 0, 0, 12, 0, 0, 0]
        XCTAssertEqual(try decode(range + [10, 0, 0, 0]).get(),
                       .status(DeviceStatus(bootID: BootID(rawValue: Data([5])), available: 11 ... 12, overwrittenThrough: 10)))
        XCTAssertEqual(decode(range), .failure(.malformedFrame))
        XCTAssertEqual(decode(range + [11, 0, 0, 0]), .failure(.malformedFrame))
        XCTAssertEqual(decode(range + [12, 0, 0, 0]), .failure(.malformedFrame))
        XCTAssertEqual(decode(range + [0xFF, 0xFF, 0xFF, 0xFF]), .failure(.malformedFrame))
        XCTAssertEqual(decode(range + [10, 0, 0, 0, 0]), .failure(.malformedFrame))
        XCTAssertEqual(decode(range + [10, 0, 0]), .failure(.malformedFrame))
    }

    func testMalformedTombstonesAreRejected() {
        let tombstone: [UInt8] = [1, 0x02, 1, 5, 2, 9, 0, 0, 0]
        XCTAssertEqual(try decode(tombstone).get(), .status(DeviceStatus(bootID: BootID(rawValue: Data([5])), available: nil, overwrittenThrough: 9)))
        for length in 0 ..< tombstone.count {
            XCTAssertEqual(decode(Array(tombstone.prefix(length))), .failure(.malformedFrame), "length \(length)")
        }
        XCTAssertEqual(decode(tombstone + [0]), .failure(.malformedFrame))
        XCTAssertEqual(decode(tombstone + [8, 0, 0, 0]), .failure(.malformedFrame))
        XCTAssertEqual(decode([1, 0x02, 1, 5, 2, 0, 0, 0, 0]), .failure(.malformedFrame))
        XCTAssertEqual(decode([1, 0x02, 1, 5, 3, 9, 0, 0, 0]), .failure(.malformedFrame))
        XCTAssertEqual(decode([1, 0x02, 1, 5, 0xFF]), .failure(.malformedFrame))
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
        XCTAssertNil(ReferenceWireFormat.cursor(for: WirePosition(bootID: bootID(4), sequence: 0)))
        XCTAssertNil(ReferenceWireFormat.position(fromCursor: Data([2, 4, 0xB0, 0, 0, 0, 0])))
        XCTAssertNil(ReferenceWireFormat.cursor(for: wireRecord(0)))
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
    private func plan(_ durable: Data?, boot: UInt8 = 1, _ available: ClosedRange<UInt32>?, overwrittenThrough: UInt32? = nil,
                      record: BLERecord.ID?? = .none) -> ReferenceWireFormat.ResumePlan {
        let received = durable.flatMap(ReferenceWireFormat.position(fromCursor:)).map {
            BLERecord.ID(bootID: $0.bootID, recordID: ReferenceWireFormat.recordID($0.sequence))
        }
        return ReferenceWireFormat.resumePlan(durableCursor: durable, durableRecord: record ?? received,
                                              status: DeviceStatus(bootID: bootID(boot), available: available,
                                                                   overwrittenThrough: overwrittenThrough))
    }

    private func loss(after last: UInt32?, through: UInt32, boot: UInt8 = 1) -> ReferenceWireFormat.ResumePlan {
        let report = DataLossReport(lastRecordBeforeLoss: last.map { wireRecord($0, boot: boot).id })
        return .recordLoss(report, cursor: wireCursor(through, boot: boot),
                           through: WirePosition(bootID: bootID(boot), sequence: through))
    }

    func testWithoutADurableCursorForTheBootEverythingIsRequested() {
        XCTAssertEqual(plan(nil, nil), .requestAll)
        XCTAssertEqual(plan(nil, 1 ... 9), .requestAll)
        XCTAssertEqual(plan(Data([0xFF]), 1 ... 9), .requestAll)
        XCTAssertEqual(plan(Data([2, 1, 0xB0, 0, 0, 0, 0]), 1 ... 9), .requestAll)
        XCTAssertEqual(plan(wireCursor(10), boot: 2, nil), .requestAll)
        XCTAssertEqual(plan(wireCursor(10), boot: 2, 1 ... 3), .requestAll)
    }

    /// After a reinstall the store has no cursor while the device has freed records the earlier install
    /// acknowledged. Records missing below the oldest held are not reported unless the device says so.
    func testWithoutADurableCursorMissingRecordsAreNotLoss() {
        XCTAssertEqual(plan(nil, 11 ... 12), .requestAll)
        XCTAssertEqual(plan(nil, 2 ... 2), .requestAll)
        XCTAssertEqual(plan(nil, .max ... .max), .requestAll)
        XCTAssertEqual(plan(Data([0xFF]), 5 ... 9), .requestAll)
        XCTAssertEqual(plan(Data([2, 1, 0xB0, 0, 0, 0, 0]), 5 ... 9), .requestAll)
        XCTAssertEqual(plan(wireCursor(10), boot: 2, 50 ... 60), .requestAll)
    }

    func testWithoutADurableCursorDeviceReportedOverwriteIsLoss() {
        XCTAssertEqual(plan(nil, 11 ... 12, overwrittenThrough: 10), loss(after: nil, through: 10))
        XCTAssertEqual(plan(nil, 11 ... 12, overwrittenThrough: 6), loss(after: nil, through: 10))
        XCTAssertEqual(plan(nil, 2 ... 2, overwrittenThrough: 1), loss(after: nil, through: 1))
        XCTAssertEqual(plan(Data([0xFF]), 5 ... 9, overwrittenThrough: 4), loss(after: nil, through: 4))
        XCTAssertEqual(plan(wireCursor(10), boot: 2, 50 ... 60, overwrittenThrough: 49), .recordLoss(
            DataLossReport(lastRecordBeforeLoss: wireRecord(10).id), cursor: wireCursor(49, boot: 2),
            through: WirePosition(bootID: bootID(2), sequence: 49)
        ))
        XCTAssertEqual(plan(wireCursor(10), boot: 2, 50 ... 60, overwrittenThrough: 49, record: .some(nil)),
                       loss(after: nil, through: 49, boot: 2))
    }

    /// A store restored from a backup has a cursor behind what the device already freed.
    func testAStaleCursorContinuesUnlessTheDeviceReportsAnOverwrite() {
        let stale = wireCursor(5)
        XCTAssertEqual(plan(stale, 11 ... 12), .continueBoot(cursor: stale))
        XCTAssertEqual(plan(stale, 11 ... 12, overwrittenThrough: 5), .continueBoot(cursor: stale))
        XCTAssertEqual(plan(stale, 11 ... 12, overwrittenThrough: 10), loss(after: 5, through: 10))
        XCTAssertEqual(plan(stale, 11 ... 12, overwrittenThrough: 8), loss(after: 5, through: 10))
        XCTAssertEqual(plan(stale, 11 ... 12, overwrittenThrough: 8, record: .some(nil)), loss(after: nil, through: 10))
    }

    func testTombstoneLossIsReportedOnlyBeyondTheDurablePosition() {
        let durable = wireCursor(10)
        XCTAssertEqual(plan(durable, nil, overwrittenThrough: 9), .continueBoot(cursor: durable))
        XCTAssertEqual(plan(durable, nil, overwrittenThrough: 10), .continueBoot(cursor: durable))
        XCTAssertEqual(plan(durable, nil, overwrittenThrough: 11), loss(after: 10, through: 11))
        XCTAssertEqual(plan(durable, nil, overwrittenThrough: .max), loss(after: 10, through: .max))
        XCTAssertEqual(plan(nil, nil, overwrittenThrough: 4), loss(after: nil, through: 4))
        XCTAssertEqual(plan(durable, boot: 2, nil, overwrittenThrough: 3), .recordLoss(
            DataLossReport(lastRecordBeforeLoss: wireRecord(10).id), cursor: wireCursor(3, boot: 2),
            through: WirePosition(bootID: bootID(2), sequence: 3)
        ))
    }

    /// After a crash between committing a marker and its ACK, the device repeats the same status:
    /// the marker's cursor is durable, so the boot continues and no second marker is planned.
    func testAMarkerCommittedBeforeACrashIsNotPlannedAgain() {
        for (status, through) in [((nil, UInt32(20)) as (ClosedRange<UInt32>?, UInt32?), UInt32(20)), ((21 ... 30, 20), 20),
                                  ((21 ... 30, 15), 20)] {
            guard case let .recordLoss(_, cursor, _) = plan(wireCursor(10), status.0, overwrittenThrough: status.1) else {
                return XCTFail("expected a loss")
            }
            XCTAssertEqual(cursor, wireCursor(through))
            XCTAssertEqual(plan(cursor, status.0, overwrittenThrough: status.1, record: .some(nil)), .continueBoot(cursor: cursor))
        }
    }

    func testSameBootContinuesUnlessTheDeviceReportsAnOverwrite() {
        let durable = wireCursor(10)
        XCTAssertEqual(plan(durable, nil), .continueBoot(cursor: durable))
        XCTAssertEqual(plan(durable, 3 ... 20), .continueBoot(cursor: durable))
        XCTAssertEqual(plan(durable, 10 ... 20), .continueBoot(cursor: durable))
        XCTAssertEqual(plan(durable, 11 ... 20), .continueBoot(cursor: durable))
        XCTAssertEqual(plan(durable, 12 ... 20), .continueBoot(cursor: durable))
        XCTAssertEqual(plan(durable, 11 ... 20, overwrittenThrough: 10), .continueBoot(cursor: durable))
        XCTAssertEqual(plan(durable, 12 ... 20, overwrittenThrough: 11), loss(after: 10, through: 11))
        XCTAssertEqual(plan(durable, 30 ... 30, overwrittenThrough: 29), loss(after: 10, through: 29))
    }

    func testResumePlanAtSequenceBoundaries() {
        XCTAssertEqual(plan(nil, .max ... .max, overwrittenThrough: .max - 1), loss(after: nil, through: .max - 1))
        XCTAssertEqual(plan(wireCursor(.max - 2), .max ... .max, overwrittenThrough: .max - 1), loss(after: .max - 2, through: .max - 1))
        XCTAssertEqual(plan(wireCursor(.max - 1), .max ... .max, overwrittenThrough: .max - 1),
                       .continueBoot(cursor: wireCursor(.max - 1)))
        XCTAssertEqual(plan(wireCursor(.max - 1), .max ... .max), .continueBoot(cursor: wireCursor(.max - 1)))
        XCTAssertEqual(plan(wireCursor(.max), .max ... .max), .continueBoot(cursor: wireCursor(.max)))
        XCTAssertEqual(plan(wireCursor(.max), 1 ... 5), .continueBoot(cursor: wireCursor(.max)))
    }

    func testLossReportNamesOnlyTheReceivedRecordAtTheDurablePosition() {
        let durable = wireCursor(10)
        XCTAssertEqual(plan(durable, 12 ... 20, overwrittenThrough: 11), loss(after: 10, through: 11))
        XCTAssertEqual(plan(durable, 12 ... 20, overwrittenThrough: 11, record: .some(nil)), loss(after: nil, through: 11))
        XCTAssertEqual(plan(durable, 12 ... 20, overwrittenThrough: 11, record: wireRecord(9).id), loss(after: nil, through: 11))
        XCTAssertEqual(plan(durable, 12 ... 20, overwrittenThrough: 11, record: wireRecord(10, boot: 2).id),
                       loss(after: nil, through: 11))
        XCTAssertEqual(plan(durable, 12 ... 20, overwrittenThrough: 11, record: makeRecord(10).id), loss(after: nil, through: 11))
    }

    func testConsecutiveLossRangesDoNotNameAnUnreceivedRecord() {
        let first = plan(wireCursor(10), 15 ... 20, overwrittenThrough: 14)
        XCTAssertEqual(first, loss(after: 10, through: 14))
        guard case let .recordLoss(_, cursor, _) = first else { return XCTFail("expected a loss") }
        XCTAssertEqual(plan(cursor, 30 ... 40, overwrittenThrough: 29, record: .some(nil)), loss(after: nil, through: 29))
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
