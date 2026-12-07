//
//  SimulationIntegrationTests.swift
//  BLESyncSDK
//
//  Created by Devang on 07/12/26.
//

import BLESyncSimulator
import XCTest
@testable import BLESyncSDK

/// The real engine and file store against the simulated device. Assertions are on outcomes and invariants,
/// not on command timelines, which depend on how tasks interleave with virtual time. `finish()` checks in
/// every test that each ACK named a durable cursor and no record was stored twice.
final class SimulationIntegrationTests: XCTestCase {
    private func lossy(_ configure: (inout FaultConfiguration) -> Void) -> FaultConfiguration {
        var faults = FaultConfiguration()
        faults.chunkLength = 16 ... 32
        configure(&faults)
        return faults
    }

    private func capacity(_ records: Int) -> SimulationConfiguration {
        var configuration = SimulationConfiguration()
        configuration.bufferCapacity = records
        return configuration
    }

    /// Runs until the store holds exactly `expected` and the device has been acknowledged through all of it.
    private func syncAll(_ h: SimulationHarness, _ expected: [SyncItem.Content], file: StaticString = #filePath, line: UInt = #line) async {
        await h.run(file: file, line: line) {
            let held = await h.transport.device.heldRecords
            let contents = try? await h.contents()
            return held.isEmpty && contents == expected
        }
        let contents = try? await h.contents()
        XCTAssertEqual(contents, expected, file: file, line: line)
    }

    private func records(_ records: [BLERecord]) -> [SyncItem.Content] {
        records.map(SyncItem.Content.record)
    }

    private let lost = SyncItem.Content.recordsLost(DataLossReport(lastRecordBeforeLoss: nil))

    // MARK: - Delivery

    func testNormalSyncDeliversEveryRecordOnceInOrderIncludingLiveRecords() async throws {
        let h = try SimulationHarness()
        let first = await h.generate(10)
        await h.start()
        await syncAll(h, records(first))
        let live = await h.generate(5)
        await syncAll(h, records(first + live))
        try await h.finish()
    }

    func testFragmentedRecordsAreReassembled() async throws {
        let h = try SimulationHarness(faults: lossy { $0.chunkLength = 13 ... 40 })
        let generated = await h.generate(20)
        await h.start()
        await syncAll(h, records(generated))
        try await h.finish()
    }

    func testDuplicatedAndReorderedFramesDeliverEachRecordOnce() async throws {
        let h = try SimulationHarness(seed: 2, faults: lossy {
            $0.duplicate = 0.3
            $0.reorder = 0.3
        })
        let generated = await h.generate(30)
        await h.start()
        await syncAll(h, records(generated))
        try await h.finish()
    }

    func testDroppedFramesAreRecoveredWithoutALossReport() async throws {
        let h = try SimulationHarness(seed: 3, faults: lossy { $0.drop = 0.1 })
        let generated = await h.generate(30)
        await h.start()
        await syncAll(h, records(generated))
        try await h.finish()
    }

    func testCorruptedRecordsAreRecovered() async throws {
        let h = try SimulationHarness(seed: 4, faults: lossy { $0.corrupt = 0.2 })
        let generated = await h.generate(30)
        await h.start()
        await syncAll(h, records(generated))
        try await h.finish()
    }

    func testDelayedFramesAreRecovered() async throws {
        let h = try SimulationHarness(seed: 5, faults: lossy { $0.delay = 0.2 })
        let generated = await h.generate(30)
        await h.start()
        await syncAll(h, records(generated))
        try await h.finish()
    }

    /// A notification buffer of four frames drops most of each RESUME's answer; the engine still gets
    /// every record, a few at a time, and nothing it holds grows past the limits.
    func testAFullNotificationBufferIsRecovered() async throws {
        let h = try SimulationHarness(seed: 6, faults: lossy { _ in }, bufferLimit: 4)
        let generated = await h.generate(20)
        await h.start()
        await syncAll(h, records(generated))
        try await h.finish()
    }

    // MARK: - Link and device lifecycle

    func testDisconnectsAndFailedConnectsResumeWithoutDuplicates() async throws {
        let h = try SimulationHarness(seed: 7, faults: lossy {
            $0.disconnect = 0.03
            $0.connectFailure = 0.2
        })
        let first = await h.generate(15)
        await h.start()
        await h.run { await h.committedCount() >= 5 }
        await h.transport.loseLink()
        let second = await h.generate(15)
        await syncAll(h, records(first + second))
        try await h.finish()
    }

    func testARebootDuringSyncContinuesInTheNewBoot() async throws {
        let h = try SimulationHarness(seed: 8)
        let old = await h.generate(10)
        await h.start()
        await h.run { await h.committedCount() >= 3 }
        await h.transport.reboot()
        let new = await h.generate(4)
        XCTAssertNotEqual(new[0].id.bootID, old[0].id.bootID)
        await syncAll(h, records(old + new))
        try await h.finish()
    }

    // MARK: - Overwrites and loss reports

    /// Records 1-3 are overwritten before the phone connects: one loss marker, then 4-8, and the device
    /// clears its overwrite once the marker's ACK arrives.
    func testABufferOverwriteIsReportedOnce() async throws {
        let h = try SimulationHarness(simulation: capacity(5))
        let generated = await h.generate(8)
        let boot = generated[0].id.bootID
        await h.start()
        await syncAll(h, [lost] + records(Array(generated[3...])))
        let overwritten = await h.transport.device.overwrittenThrough(for: boot)
        XCTAssertNil(overwritten)
        try await h.finish()
    }

    /// Boot 1's first two records are overwritten by boot 2's: boot 1 reports its loss, its last record
    /// follows, then boot 2 is announced and synced with no loss of its own.
    func testOverwritesAcrossBootsAreReportedForTheirOwnBoot() async throws {
        let h = try SimulationHarness(simulation: capacity(4))
        let old = await h.generate(3)
        await h.transport.reboot()
        let new = await h.generate(3)
        let device = await h.transport.device
        XCTAssertEqual(device.overwrittenThrough(for: old[0].id.bootID), 2)
        XCTAssertNil(device.overwrittenThrough(for: new[0].id.bootID))
        await h.start()
        await syncAll(h, [lost] + records([old[2]] + new))
        try await h.finish()
    }

    /// The marker is committed before its ACK, the ACK clears the device's overwrite, and an install that
    /// starts afterwards sees no loss.
    func testTheOverwriteReportLifecycle() async throws {
        let h = try SimulationHarness(simulation: capacity(5))
        let generated = await h.generate(8)
        await h.start()
        await syncAll(h, [lost] + records(Array(generated[3...])))
        let commands = await h.transport.commands
        let firstAck = commands.first { if case .ack = $0 { return true } else { return false } }
        XCTAssertEqual(firstAck, .ack(cursor: ReferenceWireFormat.cursor(for: WirePosition(bootID: generated[0].id.bootID, sequence: 3))!))
        let cleared = await h.transport.device.status
        XCTAssertNil(cleared.overwrittenThrough)

        try await h.restart(in: h.freshDirectory())
        let later = await h.generate(1)
        await syncAll(h, records(later))
        try await h.finish()
    }

    // MARK: - Overwrites while connected

    /// Records the device already streamed are overwritten before their ACK. The phone received them, so
    /// no loss is reported, and the ACK past the overwrite clears it.
    func testAnOverwriteOfStreamedRecordsReportsNoLoss() async throws {
        let h = try SimulationHarness(simulation: capacity(5))
        let first = await h.generate(3)
        await h.start()
        await syncAll(h, records(first))
        let streamed = await h.generate(8)
        let overwritten = await h.transport.device.overwrittenThrough(for: first[0].id.bootID)
        XCTAssertEqual(overwritten, 6)
        await syncAll(h, records(first + streamed))
        let cleared = await h.transport.device.status
        XCTAssertNil(cleared.overwrittenThrough)
        try await h.finish()
    }

    /// The link stays up but loses every frame while the device overwrites records the phone never got.
    /// The next status poll reports the overwrite: one loss marker, committed before the ACK that clears
    /// it, then the records that survived.
    func testAnOverwriteWhileConnectedIsReportedOnceBeforeItsAck() async throws {
        let h = try SimulationHarness(simulation: capacity(5))
        let first = await h.generate(3)
        await h.start()
        await syncAll(h, records(first))
        await h.transport.blockFrames(true)
        let unseen = await h.generate(8)
        let connected = await h.transport.isConnected
        XCTAssertTrue(connected)
        await h.transport.blockFrames(false)
        let boot = first[0].id.bootID
        let reported = await h.transport.device.overwrittenThrough(for: boot)
        XCTAssertEqual(reported, 6)

        let marker = SyncItem.Content.recordsLost(DataLossReport(lastRecordBeforeLoss: first[2].id))
        await syncAll(h, records(first) + [marker] + records(Array(unseen[3...])))
        let clearingAck = DeviceCommand.ack(cursor: try XCTUnwrap(ReferenceWireFormat.cursor(for: WirePosition(bootID: boot, sequence: 6))))
        let commands = await h.transport.commands
        XCTAssertEqual(commands.filter { $0 == clearingAck }.count, 1)
        let cleared = await h.transport.device.overwrittenThrough(for: boot)
        XCTAssertNil(cleared)
        try await h.finish()
    }

    /// While connected and losing every frame, boot 1's unacknowledged records are overwritten by boot 2's,
    /// and boot 2 overwrites its own first record. Each boot reports its overwrite once, oldest boot first.
    func testOverwritesAcrossARebootWhileConnectedAreReportedPerBoot() async throws {
        let h = try SimulationHarness(simulation: capacity(5))
        let first = await h.generate(2)
        await h.start()
        await syncAll(h, records(first))
        await h.transport.blockFrames(true)
        let unseen = await h.generate(3)
        await h.transport.reboot()
        await h.run { await h.transport.isConnected }
        let next = await h.generate(6)
        let connected = await h.transport.isConnected
        XCTAssertTrue(connected)
        let device = await h.transport.device
        XCTAssertEqual(device.overwrittenThrough(for: first[0].id.bootID), 5)
        XCTAssertEqual(device.overwrittenThrough(for: next[0].id.bootID), 1)
        XCTAssertEqual(device.overwrittenRecords, (unseen + [next[0]]).map(\.id))
        await h.transport.blockFrames(false)

        let markers = [first[1].id, nil].map { SyncItem.Content.recordsLost(DataLossReport(lastRecordBeforeLoss: $0)) }
        await syncAll(h, records(first) + markers + records(Array(next[1...])))
        try await h.finish()
    }

    /// After a reinstall the device holds only records the earlier install never received.
    func testAReinstallAfterAcknowledgedRecordsReportsNoLoss() async throws {
        let h = try SimulationHarness()
        let first = await h.generate(10)
        await h.start()
        await syncAll(h, records(first))

        try await h.restart(in: h.freshDirectory())
        let later = await h.generate(2)
        await syncAll(h, records(later))
        try await h.finish()
    }

    /// A store restored from a backup is behind what the device already freed: no loss, no RESUME loop.
    func testAStaleStoreFromABackupReportsNoLoss() async throws {
        let h = try SimulationHarness()
        let first = await h.generate(5)
        await h.start()
        await syncAll(h, records(first))
        await h.engine.stop()
        let backup = try h.backup()
        await h.start()
        let second = await h.generate(5)
        await syncAll(h, records(first + second))

        try await h.restart(in: backup)
        let later = await h.generate(2)
        await syncAll(h, records(first + later))
        try await h.finish()
    }

    // MARK: - Bounded intake and recovery

    /// Intake pauses at five unprocessed entries and resumes once they are processed; the device keeps
    /// what has not been acknowledged meanwhile. The store reads from its processed checkpoint, so the
    /// records already processed are counted here.
    func testBackpressureBoundsTheStoreUntilTheConsumerCatchesUp() async throws {
        let h = try SimulationHarness { $0.maxPendingEntries = 5 }
        let generated = await h.generate(12)
        await h.start()
        var processed: [BLERecord] = []
        for _ in 0 ..< 4 {
            let before = processed.count
            await h.run {
                let state = await h.engine.state
                let pending = await h.committedCount()
                return state == .paused || before + pending == 12
            }
            let pending = try await h.committedRecords()
            XCTAssertLessThanOrEqual(pending.count, 5)
            processed += pending
            XCTAssertEqual(processed, Array(generated.prefix(processed.count)))
            guard processed.count < 12 else { break }
            let held = await h.transport.device.heldRecords
            XCTAssertEqual(held, Array(generated[processed.count...]))
            try await h.processAll()
            await h.engine.resumeIntake()
        }
        XCTAssertEqual(processed, generated)
        try await h.finish()
    }

    /// Dropped commands lose ACKs, RESUMEs and status requests; a crash and restart in the middle redelivers
    /// only what the store does not already hold.
    func testLostCommandsAndARestartRedeliverWithoutDuplicates() async throws {
        let h = try SimulationHarness(seed: 9, faults: lossy { $0.commandDrop = 0.3 })
        let first = await h.generate(15)
        await h.start()
        await h.run { await h.committedCount() >= 8 }
        try await h.restart()
        let second = await h.generate(5)
        await syncAll(h, records(first + second))
        try await h.finish()
    }

    // MARK: - Determinism

    func testEveryFaultTogetherDeliversEveryRecordOnce() async throws {
        let contents = try await faultyRun(seed: 10)
        XCTAssertEqual(contents.count, 40)
    }

    func testTheSameSeedGivesTheSameOutcome() async throws {
        let first = try await faultyRun(seed: 11)
        let second = try await faultyRun(seed: 11)
        XCTAssertEqual(first, second)
    }

    private func faultyRun(seed: UInt64) async throws -> [SyncItem.Content] {
        let h = try SimulationHarness(seed: seed, faults: lossy {
            $0.drop = 0.05
            $0.duplicate = 0.05
            $0.reorder = 0.05
            $0.corrupt = 0.05
            $0.delay = 0.05
            $0.disconnect = 0.01
            $0.connectFailure = 0.1
            $0.commandDrop = 0.05
        })
        let first = await h.generate(20)
        await h.start()
        await h.run { await h.committedCount() >= 5 }
        await h.transport.reboot()
        let second = await h.generate(20)
        await syncAll(h, records(first + second))
        let contents = try await h.contents()
        try await h.finish()
        return contents
    }
}
