//
//  RecordGenerator.swift
//  BLESyncSDK
//
//  Created by Devang on 07/12/26.
//

import BLESyncSDK
import Foundation

/// Deterministic record contents. For each record it draws, in this order, the type, the payload length,
/// the payload bytes and the timestamp jitter from its own generator, so the same seed and configuration
/// always give the same records.
package struct RecordGenerator: Sendable {
    /// Timestamps stop growing here, where milliseconds still convert to and from `Date` exactly.
    static let maxTimestampMilliseconds: UInt64 = 1 << 50

    private let configuration: SimulationConfiguration
    private var random: SeededRandomNumberGenerator
    private var index: UInt64 = 0

    /// Returns nil if `configuration` is invalid.
    package init?(configuration: SimulationConfiguration, random: SeededRandomNumberGenerator) {
        guard configuration.isValid else { return nil }
        self.configuration = configuration
        self.random = random
    }

    /// The next record, identified by `bootID` (1–16 bytes in the reference format) and `sequence`.
    /// Timestamps follow generation order across boots: the first timestamp plus one interval per record.
    package mutating func next(bootID: BootID, sequence: UInt32) -> BLERecord {
        let type = configuration.recordTypes[Int(random.next(below: UInt64(configuration.recordTypes.count)))]
        let length = random.next(in: configuration.payloadLength)
        var payload: [UInt8] = []
        payload.reserveCapacity(length)
        while payload.count < length {
            var word = random.next()
            for _ in 0 ..< min(8, length - payload.count) {
                payload.append(UInt8(truncatingIfNeeded: word))
                word >>= 8
            }
        }
        let jitter = random.next(below: configuration.timestampJitterMilliseconds + 1)

        let (offset, offsetOverflow) = index.multipliedReportingOverflow(by: configuration.recordIntervalMilliseconds)
        let (base, baseOverflow) = configuration.firstTimestampMilliseconds.addingReportingOverflow(offset)
        let (milliseconds, overflow) = base.addingReportingOverflow(jitter)
        let timestamp = offsetOverflow || baseOverflow || overflow
            ? Self.maxTimestampMilliseconds
            : min(milliseconds, Self.maxTimestampMilliseconds)
        index += 1

        return BLERecord(
            id: BLERecord.ID(bootID: bootID, recordID: ReferenceWireFormat.recordID(sequence)),
            timestamp: Date(timeIntervalSince1970: Double(timestamp) / 1000),
            type: RecordType(rawValue: Data([type])),
            payload: Data(payload)
        )
    }
}
