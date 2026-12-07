//
//  SimulatedDevice.swift
//  BLESyncSDK
//
//  Created by Devang on 07/12/26.
//

import BLESyncSDK
import Foundation

/// The device side of the reference protocol, as a value with no concurrency or timing. It follows the
/// provisional assumptions P3 and P9-P15, which are simulator choices, not confirmed hardware behaviour.
///
/// The unacknowledged records of every boot share one buffer of `bufferCapacity` records, in generation
/// order. When it is full, a new record overwrites the oldest one, whichever boot it belongs to, and that
/// boot's `overwrittenThrough` becomes the overwritten sequence. A boot whose unacknowledged records were
/// all overwritten is a tombstone. Records freed by an ACK are never reported overwritten.
///
/// The status describes the oldest boot with unacknowledged history, or else the current boot with flag 0.
/// ACK and RESUME apply only to that boot. A RESUME sends the boot's held records after its cursor; records
/// generated later for that boot follow live until the link drops. A reboot starts a boot ID never used
/// before by this device and keeps every boot's unacknowledged records.
package struct SimulatedDevice: Sendable {
    package enum Output: Equatable, Sendable {
        case status(DeviceStatus)
        case record(BLERecord)
    }

    private struct Boot: Sendable {
        let id: BootID
        var nextSequence: UInt32 = 1
        var acknowledged: UInt32 = 0
        /// The last sequence overwritten before it was acknowledged, or 0.
        var overwrittenThrough: UInt32 = 0
    }

    private struct Held: Sendable {
        let boot: Int
        let sequence: UInt32
        let record: BLERecord
    }

    package let configuration: SimulationConfiguration
    private var generator: RecordGenerator
    private var bootIDs: SeededRandomNumberGenerator
    private var boots: [Boot] = []
    private var buffer: [Held] = []
    /// The boot and last sequence sent since the latest RESUME; later records of that boot are sent live.
    private var streaming: WirePosition?
    /// ACKs and RESUMEs that had no effect because they named another boot, a sequence beyond what the
    /// boot has sent or below what it has had acknowledged, or a cursor that is not a reference cursor.
    /// Repeating the last ACK is not listed.
    package private(set) var ignoredCommands: [DeviceCommand] = []
    /// Every record overwritten before it was acknowledged, in overwrite order.
    package private(set) var overwrittenRecords: [BLERecord.ID] = []

    /// Returns nil if `configuration` is invalid.
    package init?(configuration: SimulationConfiguration, seed: UInt64) {
        var random = SeededRandomNumberGenerator(seed: seed)
        guard let generator = RecordGenerator(configuration: configuration, random: random.derive()) else { return nil }
        self.configuration = configuration
        self.generator = generator
        bootIDs = random.derive()
        boots = [Boot(id: newBootID())]
    }

    package var bootID: BootID {
        boots[boots.count - 1].id
    }

    package var status: DeviceStatus {
        status(of: statusBoot)
    }

    /// Unacknowledged records still held, oldest first.
    package var heldRecords: [BLERecord] {
        buffer.map(\.record)
    }

    /// The overwrite `bootID` still reports, if any.
    package func overwrittenThrough(for bootID: BootID) -> UInt32? {
        guard let boot = boots.first(where: { $0.id == bootID }), boot.overwrittenThrough > 0 else { return nil }
        return boot.overwrittenThrough
    }

    /// Generates the next record of the current boot. `live` says whether it is to be sent now, because a
    /// RESUME of this boot is streaming.
    package mutating func generate() -> (record: BLERecord, live: Bool) {
        let index = boots.count - 1
        let sequence = boots[index].nextSequence
        boots[index].nextSequence += 1
        let record = generator.next(bootID: boots[index].id, sequence: sequence)
        if buffer.count >= configuration.bufferCapacity {
            let overwritten = buffer.removeFirst()
            boots[overwritten.boot].overwrittenThrough = overwritten.sequence
            overwrittenRecords.append(overwritten.record.id)
        }
        buffer.append(Held(boot: index, sequence: sequence, record: record))
        guard let streaming, streaming.bootID == boots[index].id, sequence > streaming.sequence else {
            return (record, false)
        }
        self.streaming = WirePosition(bootID: streaming.bootID, sequence: sequence)
        return (record, true)
    }

    package mutating func handle(_ command: DeviceCommand) -> [Output] {
        switch command {
        case .statusRequest:
            return [.status(status)]
        case let .ack(cursor):
            return acknowledge(cursor, command)
        case let .resume(cursor):
            return resume(after: cursor, command)
        }
    }

    package mutating func reboot() {
        boots.append(Boot(id: newBootID()))
        streaming = nil
    }

    /// Ends live streaming, as the link is gone.
    package mutating func disconnected() {
        streaming = nil
    }

    // MARK: - Commands

    /// Cumulative and never backward. Frees the boot's records through the ACK and clears its overwrite
    /// once the ACK reaches it. When that leaves the boot with no unacknowledged history, the status of
    /// the boot that now has the oldest is sent unasked.
    private mutating func acknowledge(_ cursor: Data, _ command: DeviceCommand) -> [Output] {
        let index = statusBoot
        let boot = boots[index]
        let last = max(boot.acknowledged, boot.overwrittenThrough, buffer.last { $0.boot == index }?.sequence ?? 0)
        guard let position = ReferenceWireFormat.position(fromCursor: cursor), position.bootID == boot.id,
              position.sequence <= last else {
            ignoredCommands.append(command)
            return []
        }
        guard position.sequence >= boot.acknowledged else {
            ignoredCommands.append(command)
            return []
        }
        guard position.sequence > boot.acknowledged else { return [] }
        boots[index].acknowledged = position.sequence
        buffer.removeAll { $0.boot == index && $0.sequence <= position.sequence }
        if boot.overwrittenThrough <= position.sequence {
            boots[index].overwrittenThrough = 0
        }
        let next = statusBoot
        return next == index ? [] : [.status(status(of: next))]
    }

    private mutating func resume(after cursor: Data?, _ command: DeviceCommand) -> [Output] {
        let index = statusBoot
        var after: UInt32 = 0
        if let cursor {
            guard let position = ReferenceWireFormat.position(fromCursor: cursor), position.bootID == boots[index].id else {
                ignoredCommands.append(command)
                return []
            }
            after = position.sequence
        }
        let records = buffer.filter { $0.boot == index && $0.sequence > after }
        streaming = WirePosition(bootID: boots[index].id, sequence: max(after, records.last?.sequence ?? 0))
        return records.map { .record($0.record) }
    }

    // MARK: - Boots

    /// The oldest boot with unacknowledged history, or the current boot.
    private var statusBoot: Int {
        boots.indices.first { index in
            boots[index].overwrittenThrough > 0 || buffer.contains { $0.boot == index }
        } ?? boots.count - 1
    }

    private func status(of index: Int) -> DeviceStatus {
        let held = buffer.filter { $0.boot == index }
        let overwritten = boots[index].overwrittenThrough
        let available = held.first.flatMap { first in held.last.map { first.sequence ... $0.sequence } }
        return DeviceStatus(bootID: boots[index].id, available: available, overwrittenThrough: overwritten == 0 ? nil : overwritten)
    }

    /// Eight bytes from the seeded generator, drawn again in the unlikely case they repeat a boot ID.
    private mutating func newBootID() -> BootID {
        while true {
            let value = bootIDs.next()
            let id = BootID(rawValue: Data((0 ..< 8).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }))
            if !boots.contains(where: { $0.id == id }) { return id }
        }
    }
}
