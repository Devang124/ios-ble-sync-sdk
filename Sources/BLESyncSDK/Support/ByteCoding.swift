//
//  ByteCoding.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

import Foundation

/// Little-endian byte writer and bounds-checked reader shared by the storage log and wire formats.
struct ByteWriter {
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

struct ByteReader {
    private var remaining: ArraySlice<UInt8>

    init(_ bytes: ArraySlice<UInt8>) {
        remaining = bytes
    }

    var isAtEnd: Bool { remaining.isEmpty }

    mutating func uint8() -> UInt8? { integer() }
    mutating func uint16() -> UInt16? { integer() }
    mutating func uint32() -> UInt32? { integer() }
    mutating func uint64() -> UInt64? { integer() }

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

    mutating func take(_ count: Int) -> ArraySlice<UInt8>? {
        guard remaining.count >= count else { return nil }
        defer { remaining = remaining.dropFirst(count) }
        return remaining.prefix(count)
    }

    mutating func takeRest() -> ArraySlice<UInt8> {
        defer { remaining = [] }
        return remaining
    }
}
