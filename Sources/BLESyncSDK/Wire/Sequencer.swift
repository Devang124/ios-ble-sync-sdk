//
//  Sequencer.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

/// Accepts records of the boot confirmed by the latest status, in strict sequence order.
/// `durablePosition` is never modified; it only seeds the baseline when its boot is confirmed.
/// A status raises the baseline to just below the oldest record the device holds, since records below
/// it that are not reported overwritten were acknowledged, possibly by another install or phone. While
/// the status reports a loss beyond the baseline, the baseline stays until `markLost(through:)`; until
/// there is one, records are rejected rather than taken as the start.
/// Sequences do not wrap: once `UInt32.max` is accepted, the boot is exhausted.
struct Sequencer {
    enum Decision: Equatable {
        case accept
        case duplicate
        case reject(WireFault)
    }

    let durablePosition: WirePosition?
    private(set) var activeBoot: BootID?
    private(set) var lastSequence: UInt32?

    init(durablePosition: WirePosition? = nil) {
        self.durablePosition = durablePosition
    }

    /// Makes the status's boot active. Returns `.bootChanged` when it differs from the previous boot,
    /// which is the active boot or, before any status, the durable position's boot.
    mutating func confirmBoot(_ status: DeviceStatus) -> WireEvent? {
        let bootID = status.bootID
        guard bootID != activeBoot else {
            lastSequence = Self.baseline(from: lastSequence, status)
            return nil
        }
        let previous = activeBoot ?? durablePosition?.bootID
        activeBoot = bootID
        lastSequence = Self.baseline(from: durablePosition?.bootID == bootID ? durablePosition?.sequence : nil, status)
        return previous == bootID ? nil : .bootChanged(previous: previous, current: bootID)
    }

    private static func baseline(from known: UInt32?, _ status: DeviceStatus) -> UInt32? {
        if let lost = ReferenceWireFormat.lostThrough(status), lost > known ?? 0 { return known }
        guard let oldest = status.available?.lowerBound else { return known }
        return max(known ?? 0, oldest - 1)
    }

    mutating func classify(_ record: BLERecord, sequence: UInt32) -> Decision {
        guard let activeBoot else { return .reject(.bootNotEstablished) }
        guard record.id.bootID == activeBoot else { return .reject(.unexpectedBoot) }
        guard let last = lastSequence else { return .reject(.baselineUnknown) }
        guard last != .max else { return sequence == .max ? .duplicate : .reject(.sequenceExhausted) }
        if sequence <= last { return .duplicate }
        guard sequence == last + 1 else { return .reject(.sequenceGap) }
        lastSequence = sequence
        return .accept
    }

    /// Moves the baseline past sequences the device reported lost, or sets it if there is none yet.
    /// Only for the active boot, only strictly forward; anything else is rejected and changes nothing.
    mutating func markLost(through position: WirePosition) -> Bool {
        guard let activeBoot, position.bootID == activeBoot,
              position.sequence > lastSequence ?? 0 else { return false }
        lastSequence = position.sequence
        return true
    }
}
