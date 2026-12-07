//
//  SimulatedDeviceTests.swift
//  BLESyncSDK
//
//  Created by Devang on 07/12/26.
//

import BLESyncSimulator
import XCTest
@testable import BLESyncSDK

final class SimulatedDeviceTests: XCTestCase {
    private func makeDevice(capacity: Int = 100, seed: UInt64 = 1) throws -> SimulatedDevice {
        var configuration = SimulationConfiguration()
        configuration.bufferCapacity = capacity
        return try XCTUnwrap(SimulatedDevice(configuration: configuration, seed: seed))
    }

    @discardableResult
    private func generate(_ device: inout SimulatedDevice, _ count: Int) -> [BLERecord] {
        (0 ..< count).map { _ in device.generate().record }
    }

    private func cursor(_ device: SimulatedDevice, _ sequence: UInt32, boot: BootID? = nil) -> Data {
        ReferenceWireFormat.cursor(for: WirePosition(bootID: boot ?? device.bootID, sequence: sequence))!
    }

    private func sequences(_ outputs: [SimulatedDevice.Output]) -> [UInt32] {
        outputs.compactMap {
            guard case let .record(record) = $0 else { return nil }
            return ReferenceWireFormat.sequence(of: record.id.recordID)
        }
    }

    private func status(_ boot: BootID, _ available: ClosedRange<UInt32>?, _ overwritten: UInt32? = nil) -> DeviceStatus {
        DeviceStatus(bootID: boot, available: available, overwrittenThrough: overwritten)
    }

    func testRecordsHaveConsecutiveSequencesAndTheSameSeedGivesTheSameRecords() throws {
        var first = try makeDevice()
        var second = try makeDevice()
        var other = try makeDevice(seed: 2)
        let records = generate(&first, 5)
        XCTAssertEqual(records.map { ReferenceWireFormat.sequence(of: $0.id.recordID) }, [1, 2, 3, 4, 5])
        XCTAssertTrue(records.allSatisfy { $0.id.bootID == first.bootID })
        XCTAssertEqual(generate(&second, 5), records)
        XCTAssertNotEqual(generate(&other, 5), records)
        XCTAssertNil(SimulatedDevice(configuration: { var c = SimulationConfiguration(); c.bufferCapacity = 0; return c }(), seed: 1))
    }

    func testStatusShowsTheHeldRangeOrNothing() throws {
        var device = try makeDevice()
        XCTAssertEqual(device.handle(.statusRequest), [.status(status(device.bootID, nil))])
        generate(&device, 3)
        XCTAssertEqual(device.handle(.statusRequest), [.status(status(device.bootID, 1 ... 3))])
    }

    func testCumulativeAckFreesRecordsAndNeverMovesBackward() throws {
        var device = try makeDevice()
        let records = generate(&device, 5)
        XCTAssertEqual(device.handle(.ack(cursor: cursor(device, 3))), [])
        XCTAssertEqual(device.heldRecords, Array(records[3...]))
        XCTAssertEqual(device.handle(.ack(cursor: cursor(device, 3))), [])
        XCTAssertEqual(device.ignoredCommands, [], "repeating the last ACK is not ignored")

        let lower = DeviceCommand.ack(cursor: cursor(device, 2))
        XCTAssertEqual(device.handle(lower), [])
        XCTAssertEqual(device.ignoredCommands, [lower])
        XCTAssertEqual(device.heldRecords, Array(records[3...]))
        XCTAssertEqual(device.status, status(device.bootID, 4 ... 5))

        // Had the lower ACK moved the position back, repeating ACK 3 would be taken as progress instead of
        // a repeat, and ACK 2 would no longer be below the acknowledged position.
        XCTAssertEqual(device.handle(.ack(cursor: cursor(device, 3))), [])
        XCTAssertEqual(device.handle(lower), [])
        XCTAssertEqual(device.ignoredCommands, [lower, lower])

        _ = device.handle(.ack(cursor: cursor(device, 5)))
        XCTAssertEqual(device.handle(lower), [])
        XCTAssertEqual(device.handle(.ack(cursor: cursor(device, 5))), [])
        XCTAssertEqual(device.ignoredCommands, [lower, lower, lower], "only the lower ACKs are ignored")
        XCTAssertEqual(device.heldRecords, [])
    }

    func testAnAckForAnotherBootBeyondTheLastSequenceOrNotACursorIsIgnored() throws {
        var device = try makeDevice()
        let records = generate(&device, 3)
        let commands: [DeviceCommand] = [
            .ack(cursor: cursor(device, 2, boot: BootID(rawValue: Data([9])))),
            .ack(cursor: cursor(device, 4)),
            .ack(cursor: Data([0xFF])),
        ]
        for command in commands {
            XCTAssertEqual(device.handle(command), [])
        }
        XCTAssertEqual(device.heldRecords, records)
        XCTAssertEqual(device.ignoredCommands, commands)
    }

    func testResumeSendsTheHeldRecordsAfterTheCursorOfTheStatusBoot() throws {
        var device = try makeDevice()
        generate(&device, 5)
        _ = device.handle(.ack(cursor: cursor(device, 1)))
        XCTAssertEqual(sequences(device.handle(.resume(after: nil))), [2, 3, 4, 5])
        XCTAssertEqual(sequences(device.handle(.resume(after: cursor(device, 3)))), [4, 5])
        XCTAssertEqual(sequences(device.handle(.resume(after: cursor(device, 1)))), [2, 3, 4, 5])
        XCTAssertEqual(sequences(device.handle(.resume(after: cursor(device, 9)))), [])
        let foreign = DeviceCommand.resume(after: cursor(device, 1, boot: BootID(rawValue: Data([9]))))
        XCTAssertEqual(device.handle(foreign), [])
        XCTAssertEqual(device.ignoredCommands, [foreign])
    }

    /// Live streaming follows the latest RESUME, sends each record once, never acknowledged records, and
    /// stops when the link drops.
    func testRecordsGeneratedAfterAResumeAreSentLive() throws {
        var device = try makeDevice()
        generate(&device, 2)
        XCTAssertFalse(device.generate().live)
        XCTAssertEqual(sequences(device.handle(.resume(after: cursor(device, 1)))), [2, 3])
        XCTAssertEqual((0 ..< 2).map { _ in device.generate().live }, [true, true])
        _ = device.handle(.ack(cursor: cursor(device, 5)))
        XCTAssertTrue(device.generate().live)
        XCTAssertEqual(sequences(device.handle(.resume(after: cursor(device, 5)))), [6])

        device.disconnected()
        XCTAssertFalse(device.generate().live)
        XCTAssertEqual(sequences(device.handle(.resume(after: nil))), [6, 7])
        XCTAssertTrue(device.generate().live)
    }

    func testAFullBufferOverwritesTheOldestRecordAndReportsIt() throws {
        var device = try makeDevice(capacity: 3)
        let records = generate(&device, 5)
        XCTAssertEqual(device.heldRecords, Array(records[2...]))
        XCTAssertEqual(device.status, status(device.bootID, 3 ... 5, 2))
        XCTAssertEqual(device.overwrittenThrough(for: device.bootID), 2)
        XCTAssertEqual(device.overwrittenRecords, records.prefix(2).map(\.id))
    }

    /// Records freed by an ACK leave room, so the next records overwrite nothing.
    func testAcknowledgedRecordsAreNeverReportedOverwritten() throws {
        var device = try makeDevice(capacity: 3)
        generate(&device, 3)
        _ = device.handle(.ack(cursor: cursor(device, 3)))
        generate(&device, 3)
        XCTAssertEqual(device.status, status(device.bootID, 4 ... 6))
        XCTAssertNil(device.overwrittenThrough(for: device.bootID))
        XCTAssertEqual(device.overwrittenRecords, [])
    }

    func testTheOverwriteClearsOnlyOnceAnAckReachesIt() throws {
        var device = try makeDevice(capacity: 3)
        generate(&device, 6)
        XCTAssertEqual(device.status, status(device.bootID, 4 ... 6, 3))
        _ = device.handle(.ack(cursor: cursor(device, 2)))
        XCTAssertEqual(device.status, status(device.bootID, 4 ... 6, 3))
        _ = device.handle(.ack(cursor: cursor(device, 3)))
        XCTAssertEqual(device.status, status(device.bootID, 4 ... 6))

        var past = try makeDevice(capacity: 3)
        generate(&past, 6)
        _ = past.handle(.ack(cursor: cursor(past, 5)))
        XCTAssertEqual(past.status, status(past.bootID, 6 ... 6))
    }

    func testARebootStartsANewBootAtSequenceOneAndKeepsUnacknowledgedRecords() throws {
        var device = try makeDevice()
        let first = device.bootID
        let before = generate(&device, 2)
        device.reboot()
        XCTAssertNotEqual(device.bootID, first)
        let after = generate(&device, 2)
        XCTAssertEqual(after.map { ReferenceWireFormat.sequence(of: $0.id.recordID) }, [1, 2])
        XCTAssertEqual(device.heldRecords, before + after)
        XCTAssertEqual(device.status, status(first, 1 ... 2))
    }

    func testBootIDsAreNeverReusedAndAreDeterministic() throws {
        var device = try makeDevice()
        var again = try makeDevice()
        var ids = [device.bootID]
        for _ in 0 ..< 200 {
            device.reboot()
            again.reboot()
            ids.append(device.bootID)
            XCTAssertEqual(again.bootID, device.bootID)
        }
        XCTAssertEqual(Set(ids).count, ids.count)
        XCTAssertTrue(ids.allSatisfy { $0.rawValue.count == 8 })
    }

    /// Only the status boot accepts ACK and RESUME; once it is fully acknowledged the next boot's status
    /// is sent unasked.
    func testAFullyAcknowledgedBootAnnouncesTheNextBoot() throws {
        var device = try makeDevice()
        let first = device.bootID
        generate(&device, 2)
        device.reboot()
        let second = device.bootID
        generate(&device, 3)
        let early = DeviceCommand.ack(cursor: cursor(device, 1, boot: second))
        XCTAssertEqual(device.handle(early), [])
        XCTAssertEqual(device.ignoredCommands, [early])
        XCTAssertEqual(device.handle(.ack(cursor: cursor(device, 1, boot: first))), [])
        XCTAssertEqual(device.handle(.ack(cursor: cursor(device, 2, boot: first))), [.status(status(second, 1 ... 3))])
        XCTAssertEqual(sequences(device.handle(.resume(after: nil))), [1, 2, 3])
        XCTAssertEqual(device.handle(.ack(cursor: cursor(device, 3, boot: second))), [])
        XCTAssertEqual(device.status, status(second, nil))
    }

    // MARK: - Overwrites across boots

    func testOverwritesTakeTheOldestBootFirst() throws {
        var device = try makeDevice(capacity: 4)
        let first = device.bootID
        let old = generate(&device, 3)
        device.reboot()
        let second = device.bootID
        let new = generate(&device, 3)
        XCTAssertEqual(device.heldRecords, Array(old[2...]) + new)
        XCTAssertEqual(device.overwrittenThrough(for: first), 2)
        XCTAssertNil(device.overwrittenThrough(for: second))
        XCTAssertEqual(device.status, status(first, 3 ... 3, 2))

        let later = generate(&device, 2)
        XCTAssertEqual(device.overwrittenThrough(for: first), 3)
        XCTAssertEqual(device.overwrittenThrough(for: second), 1)
        XCTAssertEqual(device.status, status(first, nil, 3))
        XCTAssertEqual(device.overwrittenRecords, (old + [new[0]]).map(\.id))
        XCTAssertEqual(device.heldRecords, Array(new[1...]) + later)
    }

    /// A tombstone's boot clears only with an ACK of its last sequence, and that ACK does not touch the
    /// next boot's overwrite.
    func testATombstoneClearsOnlyItsOwnBoot() throws {
        var device = try makeDevice(capacity: 2)
        let first = device.bootID
        generate(&device, 2)
        device.reboot()
        let second = device.bootID
        generate(&device, 3)
        XCTAssertEqual(device.status, status(first, nil, 2))
        XCTAssertEqual(device.overwrittenThrough(for: second), 1)

        XCTAssertEqual(device.handle(.ack(cursor: cursor(device, 1, boot: first))), [])
        XCTAssertEqual(device.status, status(first, nil, 2))
        let beyond = DeviceCommand.ack(cursor: cursor(device, 3, boot: first))
        XCTAssertEqual(device.handle(beyond), [])
        XCTAssertEqual(device.ignoredCommands, [beyond])
        XCTAssertEqual(device.handle(.ack(cursor: cursor(device, 2, boot: first))), [.status(status(second, 2 ... 3, 1))])
        XCTAssertNil(device.overwrittenThrough(for: first))
        XCTAssertEqual(device.overwrittenThrough(for: second), 1)

        XCTAssertEqual(device.handle(.ack(cursor: cursor(device, 1, boot: second))), [])
        XCTAssertEqual(device.status, status(second, 2 ... 3))
    }
}
