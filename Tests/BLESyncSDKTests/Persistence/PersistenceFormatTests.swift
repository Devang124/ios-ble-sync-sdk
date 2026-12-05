//
//  PersistenceFormatTests.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

import XCTest
@testable import BLESyncSDK

final class PersistenceFormatTests: XCTestCase {
    private let maxBody = LogFormat.defaultMaxBodyLength

    private var sampleEntries: [LogFormat.Entry] {
        [
            .record(makeRecord(1, payload: [0x01, 0x02, 0x03]), position: position(1)),
            .record(makeRecord(2, payload: []), position: position(2)),
            .lossMarker(DataLossReport(lastRecordBeforeLoss: makeRecord(2).id), position: position(3)),
            .lossMarker(DataLossReport(lastRecordBeforeLoss: nil), position: position(4)),
            .commit(deviceCursor: Data([0xC0, 0xFF])),
            .commit(deviceCursor: Data()),
            .commit(deviceCursor: nil),
            .checkpoint(processedThrough: position(4)),
            .snapshot(nextPosition: position(1), processedThrough: nil, deviceCursor: nil),
            .snapshot(nextPosition: position(9), processedThrough: position(8), deviceCursor: Data([0xC0])),
        ]
    }

    func testStorageCRC32CheckValues() {
        XCTAssertEqual(StorageCRC32.checksum(Array("123456789".utf8)), 0xCBF4_3926)
        XCTAssertEqual(StorageCRC32.checksum([UInt8]()), 0)
    }

    func testEntriesRoundTrip() throws {
        for entry in sampleEntries {
            let bytes = try LogFormat.encode(entry, maxBodyLength: maxBody)
            XCTAssertEqual(LogFormat.parse(bytes, at: 0, maxBodyLength: maxBody), .entry(entry, end: bytes.count))
            XCTAssertEqual(LogFormat.entryLength(frameHeader: Array(bytes.prefix(LogFormat.frameHeaderLength))), bytes.count)
        }
    }

    func testParseAtOffsetWithinLog() throws {
        let first = try LogFormat.encode(sampleEntries[0], maxBodyLength: maxBody)
        let second = try LogFormat.encode(sampleEntries[4], maxBodyLength: maxBody)
        let log = first + second
        XCTAssertEqual(LogFormat.parse(log, at: first.count, maxBodyLength: maxBody), .entry(sampleEntries[4], end: log.count))
    }

    func testEveryStrictPrefixIsIncomplete() throws {
        for entry in sampleEntries {
            let bytes = try LogFormat.encode(entry, maxBodyLength: maxBody)
            for length in 0 ..< bytes.count {
                XCTAssertEqual(LogFormat.parse(Array(bytes.prefix(length)), at: 0, maxBodyLength: maxBody), .incomplete)
            }
        }
    }

    func testAllZeroSuffixIsIncomplete() {
        XCTAssertEqual(LogFormat.parse([UInt8](repeating: 0, count: 64), at: 0, maxBodyLength: maxBody), .incomplete)
    }

    func testCompleteEntryWithBadChecksumIsCorrupted() throws {
        var bytes = try LogFormat.encode(sampleEntries[0], maxBodyLength: maxBody)
        bytes[LogFormat.frameHeaderLength] ^= 0x01
        XCTAssertEqual(LogFormat.parse(bytes, at: 0, maxBodyLength: maxBody), .corrupted)
    }

    func testNonEntryBytesAreCorrupted() {
        XCTAssertEqual(LogFormat.parse([0x01, 0x02, 0x03], at: 0, maxBodyLength: maxBody), .corrupted)
        XCTAssertEqual(LogFormat.parse([0xE5, 0xB2], at: 0, maxBodyLength: maxBody), .corrupted)
        XCTAssertEqual(LogFormat.parse([UInt8](repeating: 0xFF, count: 32), at: 0, maxBodyLength: maxBody), .corrupted)
    }

    func testOversizedLengthIsCorrupted() throws {
        let bytes = try LogFormat.encode(sampleEntries[0], maxBodyLength: maxBody)
        XCTAssertEqual(LogFormat.parse(bytes, at: 0, maxBodyLength: 8), .corrupted)
    }

    func testValidChecksumWithInvalidBodyIsCorrupted() {
        XCTAssertEqual(LogFormat.parse(Self.frame(kind: 9, body: []), at: 0, maxBodyLength: maxBody), .corrupted)
        XCTAssertEqual(LogFormat.parse(Self.frame(kind: 4, body: [UInt8](repeating: 0, count: 8)), at: 0, maxBodyLength: maxBody), .corrupted)
        XCTAssertEqual(LogFormat.parse(Self.frame(kind: 3, body: [2]), at: 0, maxBodyLength: maxBody), .corrupted)
        XCTAssertEqual(LogFormat.parse(Self.frame(kind: 3, body: [0, 0]), at: 0, maxBodyLength: maxBody), .corrupted)
        XCTAssertEqual(LogFormat.parse(Self.frame(kind: 4, body: [1, 0, 0]), at: 0, maxBodyLength: maxBody), .corrupted)
    }

    func testInvalidSnapshotBodiesAreCorrupted() {
        func snapshot(next: UInt64, processed: UInt64, cursor: [UInt8]) -> [UInt8] {
            Self.frame(kind: 5, body: Self.littleEndian(next) + Self.littleEndian(processed) + cursor)
        }
        XCTAssertEqual(LogFormat.parse(snapshot(next: 0, processed: 0, cursor: [0]), at: 0, maxBodyLength: maxBody), .corrupted)
        XCTAssertEqual(LogFormat.parse(snapshot(next: 2, processed: 2, cursor: [0]), at: 0, maxBodyLength: maxBody), .corrupted)
        XCTAssertEqual(LogFormat.parse(snapshot(next: 2, processed: 1, cursor: [2]), at: 0, maxBodyLength: maxBody), .corrupted)
        XCTAssertEqual(LogFormat.parse(snapshot(next: 2, processed: 1, cursor: [1, 2, 0, 7]), at: 0, maxBodyLength: maxBody), .corrupted)
        XCTAssertEqual(LogFormat.parse(snapshot(next: 2, processed: 1, cursor: [0, 0]), at: 0, maxBodyLength: maxBody), .corrupted)
    }

    func testSnapshotPrefixIsRecognized() throws {
        let snapshot = try LogFormat.encode(sampleEntries[9], maxBodyLength: maxBody)
        for length in 1 ... snapshot.count {
            XCTAssertTrue(LogFormat.isSnapshotPrefix(Array(snapshot.prefix(length)), at: 0), "length \(length)")
        }
        XCTAssertTrue(LogFormat.isSnapshotPrefix([0x00, 0xE5, 0xB1], at: 1))
        XCTAssertFalse(LogFormat.isSnapshotPrefix([], at: 0))
        XCTAssertFalse(LogFormat.isSnapshotPrefix([0xE5, 0xB1, 0x05], at: 3))
        XCTAssertFalse(LogFormat.isSnapshotPrefix([0xE6], at: 0))
        XCTAssertFalse(LogFormat.isSnapshotPrefix([0xE5, 0xB2], at: 0))
        XCTAssertFalse(LogFormat.isSnapshotPrefix(try LogFormat.encode(sampleEntries[0], maxBodyLength: maxBody), at: 0))
        XCTAssertFalse(LogFormat.isSnapshotPrefix(try LogFormat.encode(sampleEntries[4], maxBodyLength: maxBody), at: 0))
    }

    func testEncodeRejectsOversizedEntries() {
        XCTAssertThrowsError(try LogFormat.encode(.record(makeRecord(1, payload: [UInt8](repeating: 1, count: 64)), position: position(1)), maxBodyLength: 32)) {
            XCTAssertEqual($0 as? StoreError, .entryTooLarge)
        }
        XCTAssertThrowsError(try LogFormat.encode(.commit(deviceCursor: Data(count: Int(UInt16.max) + 1)), maxBodyLength: maxBody)) {
            XCTAssertEqual($0 as? StoreError, .entryTooLarge)
        }
    }

    func testSeededMutationsNeverYieldADifferentEntry() throws {
        var random = SplitMix64(seed: 0x5EED)
        let encoded = try sampleEntries.map { try LogFormat.encode($0, maxBodyLength: maxBody) }
        for _ in 0 ..< 2_000 {
            var bytes = encoded[Int(random.next() % UInt64(encoded.count))]
            let index = Int(random.next() % UInt64(bytes.count))
            bytes[index] ^= UInt8(truncatingIfNeeded: random.next() % 255 + 1)
            if case .entry = LogFormat.parse(bytes, at: 0, maxBodyLength: maxBody) {
                XCTFail("Mutated byte \(index) parsed as an entry")
            }
        }
        for _ in 0 ..< 2_000 {
            let count = Int(random.next() % 64)
            let bytes = (0 ..< count).map { _ in UInt8(truncatingIfNeeded: random.next()) }
            if case let .entry(_, end) = LogFormat.parse(bytes, at: 0, maxBodyLength: maxBody) {
                XCTAssertLessThanOrEqual(end, bytes.count)
            }
        }
    }

    func testAdvancingDetectsOverflow() throws {
        XCTAssertEqual(try StorePosition.advancing(5, by: 0), 5)
        XCTAssertEqual(try StorePosition.advancing(UInt64.max - 1, by: 1), UInt64.max)
        XCTAssertThrowsError(try StorePosition.advancing(UInt64.max, by: 1)) {
            XCTAssertEqual($0 as? StoreError, .positionOverflow)
        }
    }

    private static func littleEndian(_ value: UInt64) -> [UInt8] {
        (0 ..< 8).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
    }

    private static func frame(kind: UInt8, body: [UInt8]) -> [UInt8] {
        let length = UInt32(body.count)
        var bytes: [UInt8] = [0xE5, 0xB1, kind]
        bytes += (0 ..< 4).map { UInt8(truncatingIfNeeded: length >> (8 * $0)) }
        bytes += body
        let crc = StorageCRC32.checksum(bytes[2...])
        bytes += (0 ..< 4).map { UInt8(truncatingIfNeeded: crc >> (8 * $0)) }
        return bytes
    }
}
