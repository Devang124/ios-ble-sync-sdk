//
//  ClientSimulationTests.swift
//  BLESyncSDK
//
//  Created by Devang on 07/12/26.
//

import BLESyncSimulator
import Foundation
import XCTest
@testable import BLESyncSDK

/// `BLESyncClient` end to end: its package initializer with a `SimulatedTransport`, the real file store,
/// and a consumer reading `items` and marking them processed, as an app would.
final class ClientSimulationTests: XCTestCase {
    /// Reads `items` in a task, keeping every item it is given. Marks each processed while `processes`.
    private actor Consumer {
        private(set) var received: [SyncItem.Content] = []
        private(set) var processes = true
        private var task: Task<Void, Never>?

        func start(_ items: SyncItems) {
            task = Task {
                do {
                    for try await item in items {
                        received.append(item.content)
                        while !processes {
                            try await Task.sleep(nanoseconds: 1_000_000)
                        }
                        try await items.markProcessed(through: item)
                    }
                } catch {}
            }
        }

        func setProcesses(_ processes: Bool) {
            self.processes = processes
        }

        func stop() {
            task?.cancel()
        }
    }

    private struct Rig {
        let sleeper: VirtualSleeper
        let transport: SimulatedTransport
        let client: BLESyncClient
        let consumer: Consumer
        let directory: URL
    }

    private func makeRig(
        simulation: SimulationConfiguration = SimulationConfiguration(),
        faults: FaultConfiguration = FaultConfiguration(),
        maxPendingItems: Int = 1_000,
        transport existing: (SimulatedTransport, VirtualSleeper)? = nil
    ) async throws -> Rig {
        let sleeper = existing?.1 ?? VirtualSleeper()
        let device = try XCTUnwrap(SimulatedDevice(configuration: simulation, seed: 1))
        let transport = try existing?.0 ?? XCTUnwrap(SimulatedTransport(device: device, faults: faults, seed: 1, sleeper: sleeper))
        let directory = try makeTemporaryDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let configuration = SyncConfiguration(
            serviceUUID: UUID(),
            notifyCharacteristicUUID: UUID(),
            writeCharacteristicUUID: UUID(),
            storageDirectory: directory,
            maxPendingItems: maxPendingItems
        )
        let client = try BLESyncClient(configuration: configuration, transport: transport, sleeper: sleeper)
        let consumer = Consumer()
        await consumer.start(client.items)
        addTeardownBlock {
            await consumer.stop()
            await client.stop()
        }
        return Rig(sleeper: sleeper, transport: transport, client: client, consumer: consumer, directory: directory)
    }

    private func drive(_ rig: Rig, file: StaticString = #filePath, line: UInt = #line, until condition: @Sendable () async -> Bool) async {
        let held = await driveVirtualTime(rig.sleeper, maxSteps: 400, until: condition)
        XCTAssertTrue(held, "condition not met within 400 steps of virtual time", file: file, line: line)
    }

    /// Drives until the consumer has received `expected` and the device has been acknowledged through it.
    private func receive(_ rig: Rig, _ expected: [SyncItem.Content], file: StaticString = #filePath, line: UInt = #line) async {
        await drive(rig, file: file, line: line) {
            let received = await rig.consumer.received
            let held = await rig.transport.device.heldRecords
            return received == expected && held.isEmpty
        }
        let received = await rig.consumer.received
        XCTAssertEqual(received, expected, file: file, line: line)
    }

    private func records(_ records: [BLERecord]) -> [SyncItem.Content] {
        records.map(SyncItem.Content.record)
    }

    // MARK: - Tests

    func testDiscoveryFindsTheSimulatedDevice() async throws {
        let rig = try await makeRig()
        let found = try await take(1, from: rig.client.discoverDevices(), "discovery")
        XCTAssertEqual(found, [rig.transport.peripheral])
    }

    func testStartDeliversEveryRecordOnceAndStopReturnsToIdle() async throws {
        let rig = try await makeRig()
        let states = Task {
            var seen: [SyncState] = []
            for await state in await rig.client.states {
                seen.append(state)
                if seen.contains(.syncing), state == .idle { break }
            }
            return seen
        }
        let first = await rig.transport.generate(10)
        try await rig.client.start(device: rig.transport.peripheral)
        await receive(rig, records(first))
        let live = await rig.transport.generate(5)
        await receive(rig, records(first + live))

        await rig.client.stop()
        let state = await rig.client.state
        XCTAssertEqual(state, .idle)
        let seen = try await bounded("states", states)
        XCTAssertEqual(seen.first, .idle)
        XCTAssertEqual(seen.last, .idle)
        XCTAssertTrue(seen.contains(.syncing))
    }

    func testALossyLinkAndARebootStillDeliverEveryRecordOnceInOrder() async throws {
        var faults = FaultConfiguration()
        faults.chunkLength = 16 ... 32
        faults.drop = 0.1
        faults.duplicate = 0.1
        faults.reorder = 0.1
        faults.corrupt = 0.1
        let rig = try await makeRig(faults: faults)
        let first = await rig.transport.generate(15)
        try await rig.client.start(device: rig.transport.peripheral)
        await drive(rig) { await rig.consumer.received.count >= 5 }
        await rig.transport.reboot()
        let second = await rig.transport.generate(10)
        await receive(rig, records(first + second))
    }

    func testALossReportReachesTheConsumerBeforeTheRecordsThatSurvived() async throws {
        var simulation = SimulationConfiguration()
        simulation.bufferCapacity = 5
        let rig = try await makeRig(simulation: simulation)
        let generated = await rig.transport.generate(8)
        try await rig.client.start(device: rig.transport.peripheral)
        let lost = SyncItem.Content.recordsLost(DataLossReport(lastRecordBeforeLoss: nil))
        await receive(rig, [lost] + records(Array(generated[3...])))
        let status = await rig.transport.device.status
        XCTAssertNil(status.overwrittenThrough)
    }

    /// A new install on the same device gets only what the earlier one never acknowledged, with no loss.
    func testAReinstallReachesTheConsumerWithNoLoss() async throws {
        let rig = try await makeRig()
        let first = await rig.transport.generate(5)
        try await rig.client.start(device: rig.transport.peripheral)
        await receive(rig, records(first))
        await rig.client.stop()

        let reinstalled = try await makeRig(transport: (rig.transport, rig.sleeper))
        let later = await rig.transport.generate(2)
        try await reinstalled.client.start(device: rig.transport.peripheral)
        await receive(reinstalled, records(later))
    }

    /// The consumer holds its fourth item unprocessed: intake pauses at four pending items, the device keeps
    /// the rest, and everything follows once the consumer catches up.
    func testBackpressurePausesIntakeUntilTheConsumerCatchesUp() async throws {
        let rig = try await makeRig(maxPendingItems: 4)
        await rig.consumer.setProcesses(false)
        let generated = await rig.transport.generate(12)
        try await rig.client.start(device: rig.transport.peripheral)
        await drive(rig) { await rig.client.state == .paused }
        let received = await rig.consumer.received
        XCTAssertLessThanOrEqual(received.count, 4)
        XCTAssertEqual(received, records(Array(generated.prefix(received.count))))
        let held = await rig.transport.device.heldRecords
        XCTAssertGreaterThanOrEqual(held.count, 8)

        await rig.consumer.setProcesses(true)
        await receive(rig, records(generated))
    }
}
