//
//  SimulationConfiguration.swift
//  BLESyncSDK
//
//  Created by Devang on 07/12/26.
//

import BLESyncSDK

/// How the simulated device shapes its records. These are simulator choices within the reference wire
/// format, not hardware behaviour.
package struct SimulationConfiguration: Sendable {
    /// One-byte record types, chosen uniformly. Must not be empty.
    package var recordTypes: [UInt8] = [0x01]
    /// Payload length in bytes, chosen uniformly. Must lie within `0 ... WireLimits.reference.maxPayloadLength`.
    package var payloadLength: ClosedRange<Int> = 1 ... 64
    /// Timestamp of the first record, in milliseconds since 1970.
    package var firstTimestampMilliseconds: UInt64 = 1_700_000_000_000
    /// Added to the timestamp for each record generated.
    package var recordIntervalMilliseconds: UInt64 = 1_000
    /// Each timestamp gets between 0 and this many extra milliseconds, chosen uniformly. At most `UInt32.max`.
    package var timestampJitterMilliseconds: UInt64 = 0
    /// Unacknowledged records the simulated device holds, across all boots, before it overwrites the
    /// oldest. Counted in records, not bytes. At least 1.
    package var bufferCapacity = 1_000

    package init() {}

    var isValid: Bool {
        !recordTypes.isEmpty
            && payloadLength.lowerBound >= 0
            && payloadLength.upperBound <= WireLimits.reference.maxPayloadLength
            && timestampJitterMilliseconds <= UInt64(UInt32.max)
            && bufferCapacity >= 1
    }
}
