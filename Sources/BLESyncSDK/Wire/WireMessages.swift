//
//  WireMessages.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

import Foundation

struct RecordFragment: Equatable, Sendable {
    let sequence: UInt32
    let index: UInt8
    let count: UInt8
    let chunk: [UInt8]
}

struct DeviceStatus: Equatable, Sendable {
    let bootID: BootID
    /// Sequences the device still holds for `bootID`, or nil if it holds none.
    let available: ClosedRange<UInt32>?
}

enum DeviceCommand: Equatable, Sendable {
    case statusRequest
    case ack(cursor: Data)
    /// `nil` asks for everything the device still holds.
    case resume(after: Data?)
}

/// A record's place in the device's stream: its boot and its sequence within that boot.
struct WirePosition: Equatable, Sendable {
    let bootID: BootID
    let sequence: UInt32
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
struct WireLimits: Equatable, Sendable {
    let maxFrameLength: Int
    let maxPayloadLength: Int
    let maxFragmentCount: Int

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

    static let reference = WireLimits(maxFrameLength: 244, maxPayloadLength: 1024, maxFragmentCount: 8)!
}
