//
//  InvariantCheckerTests.swift
//  BLESyncSDK
//
//  Created by Devang on 07/12/26.
//

import BLESyncSimulator
import XCTest
@testable import BLESyncSDK

/// `SimulationHarness.violations(settled:)` against runs broken on purpose by committing to the store
/// directly, with the engine never started.
final class InvariantCheckerTests: XCTestCase {
    private func harness(capacity: Int = 1_000, maxPending: Int = 1_000) throws -> SimulationHarness {
        var simulation = SimulationConfiguration()
        simulation.bufferCapacity = capacity
        return try SimulationHarness(simulation: simulation) { $0.maxPendingEntries = maxPending }
    }

    private func commit(_ h: SimulationHarness, _ contents: [SyncItem.Content]) async throws {
        _ = try await h.store.inner.recover()
        _ = try await h.store.inner.commit(contents, deviceCursor: nil)
    }

    private let lost = SyncItem.Content.recordsLost(DataLossReport(lastRecordBeforeLoss: nil))

    func testASyncedRunHasNoViolations() async throws {
        let h = try harness()
        let generated = await h.generate(3)
        await h.start()
        await h.run {
            let held = await h.transport.device.heldRecords
            let contents = try? await h.contents()
            return held.isEmpty && contents == generated.map(SyncItem.Content.record)
        }
        let found = try await h.violations(settled: true)
        XCTAssertEqual(found, [])
        await h.engine.stop()
    }

    func testRecordsNeverStoredAndAnUnacknowledgedDeviceAreReported() async throws {
        let h = try harness()
        _ = await h.generate(3)
        let open = try await h.violations(settled: false)
        XCTAssertEqual(open, ["3 records neither stored nor reported lost, generated indices [0, 1, 2]"])
        let settled = try await h.violations(settled: true)
        XCTAssertEqual(settled, open + ["the device still holds 3 unacknowledged records"])
    }

    /// The store itself drops a record ID it already holds, so only order and origin can be broken here.
    func testReorderedAndUnknownRecordsAreReported() async throws {
        let h = try harness()
        let generated = await h.generate(3)
        var stranger = try XCTUnwrap(SimulatedDevice(configuration: SimulationConfiguration(), seed: 99))
        let unknown = stranger.generate().record
        try await commit(h, [generated[0], generated[2], generated[1], unknown].map(SyncItem.Content.record))
        let found = try await h.violations(settled: false)
        XCTAssertEqual(found, [
            "lineage 0: generated index 1 after 2",
            "lineage 0: a record the device never generated",
            "1 records neither stored nor reported lost, generated indices [1]",
        ])
    }

    func testALossMarkerWithoutAnOverwriteIsReported() async throws {
        let h = try harness()
        let generated = await h.generate(3)
        try await commit(h, [.record(generated[0]), lost] + generated[1...].map(SyncItem.Content.record))
        let found = try await h.violations(settled: false)
        XCTAssertEqual(found, ["lineage 0: 1 loss markers before generated index 1 cover 0 overwritten records"])
    }

    /// Overwritten records count as accounted for only inside a gap with a marker, and a gap holds no
    /// more markers than overwritten records.
    func testOverwrittenRecordsMustBeCoveredByAtMostAsManyMarkers() async throws {
        let h = try harness(capacity: 2)
        let generated = await h.generate(4)
        let survivors = generated[2...].map(SyncItem.Content.record)
        try await commit(h, survivors)
        let uncovered = try await h.violations(settled: false)
        XCTAssertEqual(uncovered, ["2 records neither stored nor reported lost, generated indices [0, 1]"])

        let covered = try harness(capacity: 2)
        _ = await covered.generate(4)
        try await commit(covered, [lost, lost] + survivors)
        let fine = try await covered.violations(settled: false)
        XCTAssertEqual(fine, [])

        let excess = try harness(capacity: 2)
        _ = await excess.generate(4)
        try await commit(excess, [lost, lost, lost] + survivors)
        let found = try await excess.violations(settled: false)
        XCTAssertEqual(found, ["lineage 0: 3 loss markers before generated index 2 cover 2 overwritten records"])
    }

    func testUndurableAcksRejectedWritesAndAFullBacklogAreReported() async throws {
        let h = try harness(maxPending: 1)
        let generated = await h.generate(2)
        try await commit(h, generated.map(SyncItem.Content.record))
        h.ledger.checkAck(Data([1]))
        _ = try await h.transport.connect(to: h.transport.peripheral)
        try await h.transport.send(Data([0x7F]))
        let found = try await h.violations(settled: false)
        XCTAssertEqual(found, [
            "1 ACKs named a cursor no commit or recovery had returned",
            "1 writes were not reference commands",
            "2 unprocessed entries, above 1",
        ])
    }
}
