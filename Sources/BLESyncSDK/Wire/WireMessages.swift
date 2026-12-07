//
//  WireMessages.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

import Foundation

package struct RecordFragment: Equatable, Sendable {
    package let sequence: UInt32
    package let index: UInt8
    package let count: UInt8
    package let chunk: [UInt8]

    package init(sequence: UInt32, index: UInt8, count: UInt8, chunk: [UInt8]) {
        self.sequence = sequence
        self.index = index
        self.count = count
        self.chunk = chunk
    }
}

package struct DeviceStatus: Equatable, Sendable {
    package let bootID: BootID
    /// Sequences the device still holds for `bootID`, or nil if it holds none.
    package let available: ClosedRange<UInt32>?
    /// The last sequence of `bootID` overwritten before it was acknowledged, if the device reports one.
    /// With `available` nil, every unacknowledged record of the boot was overwritten (a tombstone).
    package let overwrittenThrough: UInt32?

    package init(bootID: BootID, available: ClosedRange<UInt32>?, overwrittenThrough: UInt32? = nil) {
        self.bootID = bootID
        self.available = available
        self.overwrittenThrough = overwrittenThrough
    }
}

package enum DeviceCommand: Equatable, Sendable {
    case statusRequest
    case ack(cursor: Data)
    /// `nil` asks for everything the device still holds.
    case resume(after: Data?)
}

/// A record's place in the device's stream: its boot and its sequence within that boot.
package struct WirePosition: Equatable, Sendable {
    package let bootID: BootID
    package let sequence: UInt32

    package init(bootID: BootID, sequence: UInt32) {
        self.bootID = bootID
        self.sequence = sequence
    }
}

/// Why incoming data was rejected. Carries no identifiers or payload bytes, so it is safe to log.
enum WireFault: Error, Equatable, Sendable {
    case frameTooLarge
    case malformedFrame
    case unsupportedVersion
    case unknownMessageType
    case invalidFragment
    case unexpectedFragment
    case missingFragment
    case fragmentMismatch
    case interruptedRecord
    case recordTooLarge
    case malformedRecord
    case checksumMismatch
    case payloadTooLarge
    case recordIDMismatch
    case bootNotEstablished
    /// A record arrived before a status established where its boot starts.
    case baselineUnknown
    case unexpectedBoot
    case sequenceGap
    case sequenceExhausted
    case notificationsDropped
}

enum WireEvent: Equatable, Sendable {
    case record(BLERecord)
    case status(DeviceStatus)
    /// A status confirmed a boot other than the previous one (the active boot, else the durable
    /// position's boot). Sequence ordering across the change is not inferred.
    case bootChanged(previous: BootID?, current: BootID)
    case resyncNeeded(WireFault)
}

/// Size limits for incoming data. The record limit follows from the payload limit, and
/// initialization fails unless a maximum-size record can be carried in `maxFragmentCount` frames.
package struct WireLimits: Equatable, Sendable {
    package let maxFrameLength: Int
    package let maxPayloadLength: Int
    package let maxFragmentCount: Int

    var maxRecordLength: Int { maxPayloadLength + ReferenceWireFormat.maxRecordOverhead }

    init?(maxFrameLength: Int, maxPayloadLength: Int, maxFragmentCount: Int) {
        guard maxFrameLength >= ReferenceWireFormat.fragmentHeaderLength + 1,
              (0 ... Int(UInt16.max)).contains(maxPayloadLength),
              (1 ... Int(UInt8.max)).contains(maxFragmentCount) else { return nil }
        let chunkLength = maxFrameLength - ReferenceWireFormat.fragmentHeaderLength
        let (capacity, overflow) = maxFragmentCount.multipliedReportingOverflow(by: chunkLength)
        guard overflow || capacity >= maxPayloadLength + ReferenceWireFormat.maxRecordOverhead else { return nil }
        self.maxFrameLength = maxFrameLength
        self.maxPayloadLength = maxPayloadLength
        self.maxFragmentCount = maxFragmentCount
    }

    package static let reference = WireLimits(maxFrameLength: 244, maxPayloadLength: 1024, maxFragmentCount: 8)!
}
