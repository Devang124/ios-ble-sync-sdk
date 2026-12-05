//
//  LogFormat.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

import Foundation

/// Storage log encoding. Little-endian.
/// File:  "BLSL" | version u16 | reserved u16
/// Entry: magic u16 | kind u8 | length u32 | body | crc32 u32 (StorageCRC32 over kind, length, body)
enum LogFormat {
    static let fileHeader: [UInt8] = [0x42, 0x4C, 0x53, 0x4C, 0x01, 0x00, 0x00, 0x00]
    static let entryMagic: UInt16 = 0xB1E5
    static let frameHeaderLength = 7
    static let checksumLength = 4
    static let defaultMaxBodyLength = 1 << 20

    enum Entry: Equatable, Sendable {
        case record(BLERecord, position: StorePosition)
        case lossMarker(DataLossReport, position: StorePosition)
        case commit(deviceCursor: Data?)
        case checkpoint(processedThrough: StorePosition)
        case snapshot(nextPosition: StorePosition, processedThrough: StorePosition?, deviceCursor: Data?)
    }

    enum ParseResult: Equatable {
        case entry(Entry, end: Int)
        case incomplete
        case corrupted
    }

    private enum Kind: UInt8 {
        case record = 1
        case lossMarker = 2
        case commit = 3
        case checkpoint = 4
        case snapshot = 5
    }

    static func encode(_ entry: Entry, maxBodyLength: Int) throws -> [UInt8] {
        var body = ByteWriter()
        let kind: Kind
        switch entry {
        case let .record(record, position):
            kind = .record
            body.append(position.rawValue)
            try body.appendShort(record.id.bootID.rawValue)
            try body.appendShort(record.id.recordID.rawValue)
            try body.appendShort(record.type.rawValue)
            body.append(record.timestamp.timeIntervalSinceReferenceDate.bitPattern)
            try body.appendLong(record.payload)
        case let .lossMarker(report, position):
            kind = .lossMarker
            body.append(position.rawValue)
            if let id = report.lastRecordBeforeLoss {
                body.append(UInt8(1))
                try body.appendShort(id.bootID.rawValue)
                try body.appendShort(id.recordID.rawValue)
            } else {
                body.append(UInt8(0))
            }
        case let .commit(deviceCursor):
            kind = .commit
            try body.appendOptional(deviceCursor)
        case let .checkpoint(position):
            kind = .checkpoint
            body.append(position.rawValue)
        case let .snapshot(nextPosition, processedThrough, deviceCursor):
            kind = .snapshot
            body.append(nextPosition.rawValue)
            body.append(processedThrough?.rawValue ?? 0)
            try body.appendOptional(deviceCursor)
        }
        guard body.bytes.count <= maxBodyLength else { throw StoreError.entryTooLarge }

        var frame = ByteWriter()
        frame.append(entryMagic)
        frame.append(kind.rawValue)
        frame.append(UInt32(body.bytes.count))
        frame.bytes += body.bytes
        frame.append(StorageCRC32.checksum(frame.bytes[2...]))
        return frame.bytes
    }

    /// Classifies the bytes at `offset`. Only a prefix of a valid entry, or an all-zero suffix,
    /// is `incomplete`; a complete entry that fails validation is always `corrupted`.
    static func parse(_ bytes: [UInt8], at offset: Int, maxBodyLength: Int) -> ParseResult {
        let remaining = bytes.count - offset
        guard remaining > 0 else { return .incomplete }
        if bytes[offset...].allSatisfy({ $0 == 0 }) { return .incomplete }
        guard remaining >= frameHeaderLength else {
            let isMagicPrefix = zip(bytes[offset...], [UInt8(0xE5), 0xB1]).allSatisfy { $0.0 == $0.1 }
            return isMagicPrefix ? .incomplete : .corrupted
        }

        var header = ByteReader(bytes[offset ..< offset + frameHeaderLength])
        guard header.uint16() == entryMagic, let kind = header.uint8(), let length = header.uint32(),
              Int(length) <= maxBodyLength else { return .corrupted }

        let bodyStart = offset + frameHeaderLength
        let bodyEnd = bodyStart + Int(length)
        let end = bodyEnd + checksumLength
        guard end <= bytes.count else { return .incomplete }

        var trailer = ByteReader(bytes[bodyEnd ..< end])
        guard trailer.uint32() == StorageCRC32.checksum(bytes[(offset + 2) ..< bodyEnd]),
              let entry = decodeBody(kind: kind, body: bytes[bodyStart ..< bodyEnd]) else { return .corrupted }
        return .entry(entry, end: end)
    }

    /// Whether the bytes at `offset` are non-empty and match the start of a snapshot frame
    /// (magic and kind) for as many bytes as are present.
    static func isSnapshotPrefix(_ bytes: [UInt8], at offset: Int) -> Bool {
        let present = bytes[offset...].prefix(3)
        return !present.isEmpty && present.elementsEqual([0xE5, 0xB1, Kind.snapshot.rawValue].prefix(present.count))
    }

    /// Total entry length from a frame header, or nil if the magic is wrong.
    static func entryLength(frameHeader: [UInt8]) -> Int? {
        var reader = ByteReader(frameHeader[...])
        guard reader.uint16() == entryMagic, reader.uint8() != nil, let length = reader.uint32() else { return nil }
        return frameHeaderLength + Int(length) + checksumLength
    }

    private static func decodeBody(kind: UInt8, body: ArraySlice<UInt8>) -> Entry? {
        var reader = ByteReader(body)
        let entry: Entry
        switch Kind(rawValue: kind) {
        case .record:
            guard let position = reader.position(),
                  let bootID = reader.shortBytes(),
                  let recordID = reader.shortBytes(),
                  let type = reader.shortBytes(),
                  let timestamp = reader.uint64(),
                  let payload = reader.longBytes() else { return nil }
            let record = BLERecord(
                id: BLERecord.ID(bootID: BootID(rawValue: bootID), recordID: RecordID(rawValue: recordID)),
                timestamp: Date(timeIntervalSinceReferenceDate: Double(bitPattern: timestamp)),
                type: RecordType(rawValue: type),
                payload: payload
            )
            entry = .record(record, position: position)
        case .lossMarker:
            guard let position = reader.position(), let flag = reader.uint8() else { return nil }
            var lastRecord: BLERecord.ID?
            switch flag {
            case 0:
                lastRecord = nil
            case 1:
                guard let bootID = reader.shortBytes(), let recordID = reader.shortBytes() else { return nil }
                lastRecord = BLERecord.ID(bootID: BootID(rawValue: bootID), recordID: RecordID(rawValue: recordID))
            default:
                return nil
            }
            entry = .lossMarker(DataLossReport(lastRecordBeforeLoss: lastRecord), position: position)
        case .commit:
            guard let cursor = reader.optionalShortBytes() else { return nil }
            entry = .commit(deviceCursor: cursor)
        case .checkpoint:
            guard let position = reader.position() else { return nil }
            entry = .checkpoint(processedThrough: position)
        case .snapshot:
            guard let next = reader.position(), let processed = reader.uint64(), processed < next.rawValue,
                  let cursor = reader.optionalShortBytes() else { return nil }
            entry = .snapshot(
                nextPosition: next,
                processedThrough: processed == 0 ? nil : StorePosition(rawValue: processed),
                deviceCursor: cursor
            )
        case nil:
            return nil
        }
        return reader.isAtEnd ? entry : nil
    }
}

private struct ByteWriter {
    var bytes: [UInt8] = []

    mutating func append<Value: FixedWidthInteger>(_ value: Value) {
        withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
    }

    mutating func appendShort(_ data: Data) throws {
        guard data.count <= UInt16.max else { throw StoreError.entryTooLarge }
        append(UInt16(data.count))
        bytes.append(contentsOf: data)
    }

    mutating func appendOptional(_ data: Data?) throws {
        if let data {
            append(UInt8(1))
            try appendShort(data)
        } else {
            append(UInt8(0))
        }
    }

    mutating func appendLong(_ data: Data) throws {
        guard data.count <= UInt32.max else { throw StoreError.entryTooLarge }
        append(UInt32(data.count))
        bytes.append(contentsOf: data)
    }
}

private struct ByteReader {
    private var remaining: ArraySlice<UInt8>

    init(_ bytes: ArraySlice<UInt8>) {
        remaining = bytes
    }

    var isAtEnd: Bool { remaining.isEmpty }

    mutating func uint8() -> UInt8? { integer() }
    mutating func uint16() -> UInt16? { integer() }
    mutating func uint32() -> UInt32? { integer() }
    mutating func uint64() -> UInt64? { integer() }

    mutating func position() -> StorePosition? {
        guard let value = uint64(), value > 0 else { return nil }
        return StorePosition(rawValue: value)
    }

    mutating func shortBytes() -> Data? {
        guard let count = uint16() else { return nil }
        return take(Int(count)).map { Data($0) }
    }

    /// `.some(nil)` for an absent value, `nil` for malformed input.
    mutating func optionalShortBytes() -> Data?? {
        switch uint8() {
        case 0: return .some(nil)
        case 1: return shortBytes().map { .some($0) }
        default: return nil
        }
    }

    mutating func longBytes() -> Data? {
        guard let count = uint32() else { return nil }
        return take(Int(count)).map { Data($0) }
    }

    private mutating func integer<Value: FixedWidthInteger>() -> Value? {
        guard let bytes = take(MemoryLayout<Value>.size) else { return nil }
        return bytes.enumerated().reduce(Value.zero) { $0 | Value($1.element) << (8 * $1.offset) }
    }

    private mutating func take(_ count: Int) -> ArraySlice<UInt8>? {
        guard remaining.count >= count else { return nil }
        defer { remaining = remaining.dropFirst(count) }
        return remaining.prefix(count)
    }
}
