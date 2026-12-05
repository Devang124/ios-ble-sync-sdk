//
//  WireReceiver.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

/// Turns transport notifications into validated, ordered records using the reference format.
/// Pure and deterministic: no I/O, clock, or logging. Duplicates are dropped and counted.
struct WireReceiver {
    private let limits: WireLimits
    private var reassembler: Reassembler
    private var sequencer: Sequencer
    private(set) var duplicatesDropped = 0

    init(limits: WireLimits = .reference, durablePosition: WirePosition? = nil) {
        self.limits = limits
        reassembler = Reassembler(limits: limits)
        sequencer = Sequencer(durablePosition: durablePosition)
    }

    var durablePosition: WirePosition? { sequencer.durablePosition }
    var activeBoot: BootID? { sequencer.activeBoot }
    var bufferedByteCount: Int { reassembler.bufferedByteCount }

    /// Discards any partial record, for example after a reconnect or a reassembly timeout.
    mutating func reset() {
        reassembler.reset()
    }

    /// See `Sequencer.markLost(through:)`.
    mutating func markLost(through position: WirePosition) -> Bool {
        sequencer.markLost(through: position)
    }

    mutating func receive(_ notification: TransportNotification) -> [WireEvent] {
        var events: [WireEvent] = []
        if notification.droppedBefore > 0 {
            reassembler.reset()
            events.append(.resyncNeeded(.notificationsDropped))
        }

        switch ReferenceWireFormat.decodeFrame(notification.data, limits: limits) {
        case let .failure(fault):
            events.append(.resyncNeeded(fault))
        case let .success(.status(status)):
            if status.bootID != sequencer.activeBoot {
                reassembler.reset()
            }
            if let change = sequencer.confirmBoot(status.bootID) {
                events.append(change)
            }
            events.append(.status(status))
        case let .success(.fragment(fragment)):
            for outcome in reassembler.accept(fragment) {
                switch outcome {
                case let .fault(fault):
                    events.append(.resyncNeeded(fault))
                case let .complete(body):
                    events += complete(body, fragmentSequence: fragment.sequence)
                }
            }
        }
        return events
    }

    private mutating func complete(_ body: [UInt8], fragmentSequence: UInt32) -> [WireEvent] {
        switch ReferenceWireFormat.decodeRecord(body, limits: limits) {
        case let .failure(fault):
            return [.resyncNeeded(fault)]
        case let .success((record, sequence)):
            guard sequence == fragmentSequence else { return [.resyncNeeded(.recordIDMismatch)] }
            switch sequencer.classify(record, sequence: sequence) {
            case .accept:
                return [.record(record)]
            case .duplicate:
                duplicatesDropped += 1
                return []
            case let .reject(fault):
                return [.resyncNeeded(fault)]
            }
        }
    }
}
