//
//  ReferenceWireFormat.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

import Foundation

/// Simulator-only reference format. This is not the device protocol: every layout, field size,
/// CRC, timestamp and cursor choice here is a placeholder until the hardware specification exists.
///
/// Little-endian. One notification carries one frame: `version u8 | type u8 | body`.
/// - Fragment `0x01`: sequence u32 | index u8 | count u8 | chunk (1+ bytes)
/// - Status `0x02`: bootID (u8 length, 1-16 bytes) | flag u8 | [oldest u32 | newest u32]
/// - Status request `0x81`, ACK `0x82`: cursor (u8 length + bytes),
///   RESUME `0x83`: flag u8 | [cursor (u8 length + bytes)]
/// Record body (reassembled): bootID (u8 length, 1-16 bytes) | recordID u32 | timestamp u64 ms since
/// 1970 | type u8 | payload (u16 length + bytes) | CRC-32/ISO-HDLC u32 over everything before it.
/// Record IDs are the sequence; sequences do not wrap within a boot. Cursor: bootID | sequence u32.
enum ReferenceWireFormat {
    static let version: UInt8 = 1
    static let fragmentHeaderLength = 8
    static let maxBootIDLength = 16
    static let maxRecordOverhead = 1 + maxBootIDLength + 4 + 8 + 1 + 2 + 4
    /// RESUME with a 255-byte cursor: version, type, flag, length, cursor.
    static let maxCommandLength = 4 + Int(UInt8.max)

    enum Frame: Equatable, Sendable {
        case fragment(RecordFragment)
        case status(DeviceStatus)
    }

    private enum MessageType: UInt8 {
        case fragment = 0x01
        case status = 0x02
        case statusRequest = 0x81
        case ack = 0x82
        case resume = 0x83
    }

    // MARK: - Device to phone

    static func decodeFrame(_ data: Data, limits: WireLimits) -> Result<Frame, WireFault> {
        guard data.count <= limits.maxFrameLength else { return .failure(.frameTooLarge) }
        let bytes = [UInt8](data)
        var reader = ByteReader(bytes[...])
        guard let version = reader.uint8(), let type = reader.uint8() else { return .failure(.malformedFrame) }
        guard version == Self.version else { return .failure(.unsupportedVersion) }

        switch MessageType(rawValue: type) {
        case .fragment:
            guard let sequence = reader.uint32(), let index = reader.uint8(), let count = reader.uint8() else {
                return .failure(.malformedFrame)
            }
            return .success(.fragment(RecordFragment(sequence: sequence, index: index, count: count, chunk: Array(reader.takeRest()))))
        case .status:
            guard let bootID = reader.bootID(), let flag = reader.uint8() else { return .failure(.malformedFrame) }
            var available: ClosedRange<UInt32>?
            switch flag {
            case 0:
                available = nil
            case 1:
                guard let oldest = reader.uint32(), let newest = reader.uint32(), oldest <= newest else {
                    return .failure(.malformedFrame)
                }
                available = oldest ... newest
            default:
                return .failure(.malformedFrame)
            }
            guard reader.isAtEnd else { return .failure(.malformedFrame) }
            return .success(.status(DeviceStatus(bootID: bootID, available: available)))
        default:
            return .failure(.unknownMessageType)
        }
    }

    /// Decodes a reassembled record body and returns the record with its sequence.
    static func decodeRecord(_ body: [UInt8], limits: WireLimits) -> Result<(record: BLERecord, sequence: UInt32), WireFault> {
        guard body.count >= 4 else { return .failure(.malformedRecord) }
        var trailer = ByteReader(body.suffix(4))
        let content = body.dropLast(4)
        guard trailer.uint32() == CRC32.checksum(content) else { return .failure(.checksumMismatch) }

        var reader = ByteReader(content)
        guard let bootID = reader.bootID(),
              let sequence = reader.uint32(),
              let milliseconds = reader.uint64(),
              let type = reader.uint8(),
              let payloadLength = reader.uint16() else { return .failure(.malformedRecord) }
        guard Int(payloadLength) <= limits.maxPayloadLength else { return .failure(.payloadTooLarge) }
        guard let payload = reader.take(Int(payloadLength)), reader.isAtEnd else { return .failure(.malformedRecord) }

        let record = BLERecord(
            id: BLERecord.ID(bootID: bootID, recordID: recordID(sequence)),
            timestamp: Date(timeIntervalSince1970: Double(milliseconds) / 1000),
            type: RecordType(rawValue: Data([type])),
            payload: Data(payload)
        )
        return .success((record, sequence))
    }

    static func encodeFragment(_ fragment: RecordFragment) -> Data {
        var writer = header(.fragment)
        writer.append(fragment.sequence)
        writer.append(fragment.index)
        writer.append(fragment.count)
        writer.bytes += fragment.chunk
        return Data(writer.bytes)
    }

    static func encodeStatus(_ status: DeviceStatus) -> Data? {
        var writer = header(.status)
        guard writer.appendBootID(status.bootID) else { return nil }
        if let available = status.available {
            writer.append(UInt8(1))
            writer.append(available.lowerBound)
            writer.append(available.upperBound)
        } else {
            writer.append(UInt8(0))
        }
        return Data(writer.bytes)
    }

    /// Returns nil if the record does not fit the reference layout: a 1-16 byte boot ID, a 4-byte
    /// record ID, a 1-byte type, a payload up to `UInt16.max`, and a whole-millisecond time since 1970.
    static func encodeRecord(_ record: BLERecord) -> [UInt8]? {
        let milliseconds = (record.timestamp.timeIntervalSince1970 * 1000).rounded()
        guard let sequence = sequence(of: record.id.recordID),
              record.type.rawValue.count == 1,
              record.payload.count <= Int(UInt16.max),
              milliseconds >= 0, let timestamp = UInt64(exactly: milliseconds) else { return nil }
        var writer = ByteWriter()
        guard writer.appendBootID(record.id.bootID) else { return nil }
        writer.append(sequence)
        writer.append(timestamp)
        writer.bytes += record.type.rawValue
        writer.append(UInt16(record.payload.count))
        writer.bytes += record.payload
        writer.append(CRC32.checksum(writer.bytes))
        return writer.bytes
    }

    // MARK: - Phone to device

    /// Returns nil for a cursor longer than 255 bytes.
    static func encodeCommand(_ command: DeviceCommand) -> Data? {
        switch command {
        case .statusRequest:
            return Data(header(.statusRequest).bytes)
        case let .ack(cursor):
            var writer = header(.ack)
            guard writer.appendTiny(cursor) else { return nil }
            return Data(writer.bytes)
        case let .resume(cursor):
            var writer = header(.resume)
            if let cursor {
                writer.append(UInt8(1))
                guard writer.appendTiny(cursor) else { return nil }
            } else {
                writer.append(UInt8(0))
            }
            return Data(writer.bytes)
        }
    }

    static func decodeCommand(_ data: Data) -> DeviceCommand? {
        guard data.count <= maxCommandLength else { return nil }
        let bytes = [UInt8](data)
        var reader = ByteReader(bytes[...])
        guard reader.uint8() == version, let type = reader.uint8() else { return nil }
        let command: DeviceCommand
        switch MessageType(rawValue: type) {
        case .statusRequest:
            command = .statusRequest
        case .ack:
            guard let cursor = reader.tiny() else { return nil }
            command = .ack(cursor: cursor)
        case .resume:
            switch reader.uint8() {
            case 0:
                command = .resume(after: nil)
            case 1:
                guard let cursor = reader.tiny() else { return nil }
                command = .resume(after: cursor)
            default:
                return nil
            }
        default:
            return nil
        }
        return reader.isAtEnd ? command : nil
    }

    // MARK: - Resume rules

    /// What to send after a status, under reference rules: a cursor is only ever sent to the boot
    /// it belongs to, and loss is reported only when the device's own range shows it.
    enum ResumePlan: Equatable, Sendable {
        /// ACK and RESUME from the durable cursor.
        case continueBoot(cursor: Data)
        /// Commit the loss marker with `cursor`, move the receiver past `through`, then ACK and RESUME.
        case recordLoss(DataLossReport, cursor: Data, through: WirePosition)
        /// No durable cursor for this boot: RESUME(nil) without an ACK.
        case requestAll
    }

    /// `durableRecord` is the received record whose commit set `durableCursor`, if known. A durable
    /// position can also be the end of an earlier reported loss, so the loss report names a record only
    /// when `durableRecord` sits exactly at the durable position; otherwise `lastRecordBeforeLoss` is nil.
    static func resumePlan(durableCursor: Data?, durableRecord: BLERecord.ID?, status: DeviceStatus) -> ResumePlan {
        guard let durable = durableCursor.flatMap(position(fromCursor:)), durable.bootID == status.bootID,
              let durableCursor else { return .requestAll }
        guard let lowest = status.available?.lowerBound, lowest > durable.sequence,
              lowest - durable.sequence > 1 else { return .continueBoot(cursor: durableCursor) }
        let through = WirePosition(bootID: durable.bootID, sequence: lowest - 1)
        guard let cursor = cursor(for: through) else { return .requestAll }
        let lastRecord = durableRecord.flatMap {
            $0.bootID == durable.bootID && sequence(of: $0.recordID) == durable.sequence ? $0 : nil
        }
        return .recordLoss(DataLossReport(lastRecordBeforeLoss: lastRecord), cursor: cursor, through: through)
    }

    /// The cursor for a RESUME after a wire fault: the durable cursor only if it belongs to the active boot.
    static func resumeCursor(durableCursor: Data?, activeBoot: BootID?) -> Data? {
        guard let durableCursor, let durable = position(fromCursor: durableCursor),
              durable.bootID == activeBoot else { return nil }
        return durableCursor
    }

    // MARK: - Cursor and identifiers

    static func cursor(for record: BLERecord) -> Data? {
        guard let sequence = sequence(of: record.id.recordID) else { return nil }
        return cursor(for: WirePosition(bootID: record.id.bootID, sequence: sequence))
    }

    static func cursor(for position: WirePosition) -> Data? {
        var writer = ByteWriter()
        guard writer.appendBootID(position.bootID) else { return nil }
        writer.append(position.sequence)
        return Data(writer.bytes)
    }

    static func position(fromCursor cursor: Data) -> WirePosition? {
        let bytes = [UInt8](cursor)
        var reader = ByteReader(bytes[...])
        guard let bootID = reader.bootID(), let sequence = reader.uint32(), reader.isAtEnd else { return nil }
        return WirePosition(bootID: bootID, sequence: sequence)
    }

    static func recordID(_ sequence: UInt32) -> RecordID {
        var writer = ByteWriter()
        writer.append(sequence)
        return RecordID(rawValue: Data(writer.bytes))
    }

    static func sequence(of recordID: RecordID) -> UInt32? {
        let bytes = [UInt8](recordID.rawValue)
        var reader = ByteReader(bytes[...])
        guard let sequence = reader.uint32(), reader.isAtEnd else { return nil }
        return sequence
    }

    private static func header(_ type: MessageType) -> ByteWriter {
        var writer = ByteWriter()
        writer.append(version)
        writer.append(type.rawValue)
        return writer
    }
}

private extension ByteWriter {
    mutating func appendTiny(_ data: Data) -> Bool {
        guard data.count <= Int(UInt8.max) else { return false }
        append(UInt8(data.count))
        bytes += data
        return true
    }

    mutating func appendBootID(_ bootID: BootID) -> Bool {
        guard (1 ... ReferenceWireFormat.maxBootIDLength).contains(bootID.rawValue.count) else { return false }
        return appendTiny(bootID.rawValue)
    }
}

private extension ByteReader {
    mutating func tiny() -> Data? {
        guard let count = uint8() else { return nil }
        return take(Int(count)).map { Data($0) }
    }

    mutating func bootID() -> BootID? {
        guard let data = tiny(), (1 ... ReferenceWireFormat.maxBootIDLength).contains(data.count) else { return nil }
        return BootID(rawValue: data)
    }
}
