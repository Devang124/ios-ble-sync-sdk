//
//  Sequencer.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

/// Accepts records of the boot confirmed by the latest status, in strict sequence order.
/// `durablePosition` is never modified; it only seeds the baseline when its boot is confirmed.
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

    /// Makes `bootID` active. Returns `.bootChanged` when it differs from the previous boot,
    /// which is the active boot or, before any status, the durable position's boot.
    mutating func confirmBoot(_ bootID: BootID) -> WireEvent? {
        guard bootID != activeBoot else { return nil }
        let previous = activeBoot ?? durablePosition?.bootID
        activeBoot = bootID
        lastSequence = durablePosition?.bootID == bootID ? durablePosition?.sequence : nil
        return previous == bootID ? nil : .bootChanged(previous: previous, current: bootID)
    }

    mutating func classify(_ record: BLERecord, sequence: UInt32) -> Decision {
        guard let activeBoot else { return .reject(.bootNotEstablished) }
        guard record.id.bootID == activeBoot else { return .reject(.unexpectedBoot) }
        guard let last = lastSequence else {
            lastSequence = sequence
            return .accept
        }
        guard last != .max else { return sequence == .max ? .duplicate : .reject(.sequenceExhausted) }
        if sequence <= last { return .duplicate }
        guard sequence == last + 1 else { return .reject(.sequenceGap) }
        lastSequence = sequence
        return .accept
    }

    /// Moves the baseline past sequences the device reported lost. Only for the active boot, only
    /// strictly forward from an existing baseline; anything else is rejected and changes nothing.
    mutating func markLost(through position: WirePosition) -> Bool {
        guard let activeBoot, position.bootID == activeBoot,
              let last = lastSequence, position.sequence > last else { return false }
        lastSequence = position.sequence
        return true
    }
}
