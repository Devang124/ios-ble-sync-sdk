//
//  SyncEngineCoreBluetoothTests.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

import XCTest
@testable import BLESyncSDK

/// `SyncEngine` over the real `CoreBluetoothTransport`, with `FakeCentral` standing in for CoreBluetooth.
/// Conditions are awaited with `waitUntil` and `stop()` with `bounded`; `start(device:)`, state reads and
/// store reads return without waiting on the transport.
final class SyncEngineCoreBluetoothTests: XCTestCase {
    func testHandshakeRecordAndAcknowledgement() async throws {
        let h = try await harness()
        await h.engine.start(device: h.device)
        await waitUntil { h.sent == [.statusRequest, .resume(after: nil)] }
        await waitUntil { await h.engine.state == .syncing }

        h.push(wireRecord(1))
        await waitUntil { h.sent.last == .ack(cursor: wireCursor(1)) }
        let contents = try await h.store.entries(after: nil, limit: 10).map(\.content)
        XCTAssertEqual(contents, [.record(wireRecord(1))])
    }

    func testLostConnectionReconnectsAndResumesFromTheDurableCursor() async throws {
        let h = try await harness()
        await h.engine.start(device: h.device)
        await waitUntil { await h.engine.state == .syncing }
        h.push(wireRecord(1))
        await waitUntil { h.sent.last == .ack(cursor: wireCursor(1)) }

        h.fake.emit(.disconnected(h.peripheral))
        await waitUntil { await h.sleeper.pending.contains(100) }
        await h.sleeper.wake(nanoseconds: 100)
        await waitUntil { h.sent.count == 6 }
        XCTAssertEqual(h.sent.suffix(3), [.statusRequest, .ack(cursor: wireCursor(1)), .resume(after: wireCursor(1))])
        XCTAssertEqual(h.fake.count(.connect(h.peripheral)), 2)
        XCTAssertEqual(h.fake.count(.cancel(h.peripheral)), 0)
    }

    func testLateDisconnectCallbackAfterTheTimeoutDoesNotEndTheNextSession() async throws {
        let h = try await harness(silent: true, acknowledgesDisconnects: false)
        await h.engine.start(device: h.device)
        await waitUntil { h.sent == [.statusRequest] }
        await h.timeOutHandshakeAndDisconnect()

        await waitUntil { await h.sleeper.pending.contains(100) }
        await h.sleeper.wake(nanoseconds: 100)
        await waitUntil { h.fake.count(.cancel(h.peripheral)) == 2 }
        XCTAssertEqual(h.fake.count(.connect(h.peripheral)), 1)

        h.answerStatus()
        h.fake.emit(.disconnected(h.peripheral))
        await waitUntil { await h.engine.state == .syncing }
        XCTAssertEqual(h.fake.count(.connect(h.peripheral)), 2)
        h.push(wireRecord(1))
        await waitUntil { h.sent.last == .ack(cursor: wireCursor(1)) }
        let state = await h.engine.state
        XCTAssertEqual(state, .syncing)
    }

    func testMissingDisconnectCallbackExhaustsReconnectsWithoutConnectingAgain() async throws {
        let h = try await harness(silent: true, acknowledgesDisconnects: false)
        await h.engine.start(device: h.device)
        await waitUntil { h.sent == [.statusRequest] }
        await h.timeOutHandshakeAndDisconnect()

        for (attempt, delay): (Int, UInt64) in [(1, 100), (2, 200)] {
            await waitUntil { await h.sleeper.pending.contains(delay) }
            await h.sleeper.wake(nanoseconds: delay)
            await waitUntil { h.fake.count(.cancel(h.peripheral)) == attempt + 1 }
            await waitUntil { await h.sleeper.pending.contains(handshakeTimeout) }
            await h.sleeper.wake(nanoseconds: handshakeTimeout)
        }
        await waitUntil { await h.engine.state == .failed(.reconnectAttemptsExhausted) }
        XCTAssertEqual(h.fake.count(.connect(h.peripheral)), 1)
        XCTAssertEqual(h.sent, [.statusRequest])
        let pending = await h.sleeper.pending
        XCTAssertEqual(pending, [])

        h.answerStatus()
        h.fake.emit(.disconnected(h.peripheral))
        await h.engine.start(device: h.device)
        await waitUntil { await h.engine.state == .syncing }
        XCTAssertEqual(h.fake.count(.connect(h.peripheral)), 2)
    }

    func testCommandTooLongFailsWithoutReconnecting() async throws {
        let h = try await harness()
        h.fake.maximumWriteLength = 1
        await h.engine.start(device: h.device)
        await waitUntil { await h.engine.state == .failed(.connectionFailed) }

        XCTAssertEqual(h.fake.count(.connect(h.peripheral)), 1)
        XCTAssertEqual(h.fake.writes, [])
        XCTAssertTrue(h.log.events.contains("command_too_long"))
        let backoff = await h.sleeper.requests.filter { $0 != handshakeTimeout && $0 != disconnectTimeout && $0 != pollInterval }
        XCTAssertEqual(backoff, [])
    }

    func testStopDuringSetupDisconnectsAndReturnsIdle() async throws {
        let h = try await harness()
        h.fake.simulation.completesSetup = false
        await h.engine.start(device: h.device)
        await waitUntil { h.fake.count(.connect(h.peripheral)) == 1 }
        h.fake.emit(.connected(h.peripheral))

        try await bounded("engine stop during setup", h.stop())
        let state = await h.engine.state
        XCTAssertEqual(state, .idle)
        XCTAssertEqual(h.fake.count(.cancel(h.peripheral)), 1)
        await waitUntil { await h.sleeper.pending.isEmpty }
    }
}

// MARK: - Helpers

private extension SyncEngineCoreBluetoothTests {
    /// A harness whose engine is stopped when the test ends. Power loss first releases any `disconnect()`
    /// still waiting for a callback, since `disconnect()` ignores cancellation. Teardown then waits for that
    /// stop and every earlier one; if any is still suspended it fails, releases everything a stop can wait
    /// on and fails again unless they all return.
    func harness(silent: Bool = false, acknowledgesDisconnects: Bool = true) async throws -> Harness {
        let harness = try await Harness(silent: silent, acknowledgesDisconnects: acknowledgesDisconnects)
        addTeardownBlock {
            if harness.fake.created > 0 {
                harness.fake.emit(.stateChanged(.poweredOff))
            }
            _ = harness.stop()
            let stopped = Task { [stops = harness.stops.all] in
                for stop in stops {
                    await stop.value
                }
            }
            do {
                try await bounded("engine stop at teardown", stopped)
            } catch is BoundedWaitTimeout {
                await harness.release()
                try await bounded("engine stop after release", stopped)
            }
        }
        return harness
    }
}

private let handshakeTimeout: UInt64 = 999_000_000_000
private let disconnectTimeout: UInt64 = 5_000
private let pollInterval: UInt64 = 777_000_000_000

private struct Harness {
    let peripheral = UUID()
    let fake = FakeCentral()
    let store = InMemoryRecordStore()
    let sleeper = ManualSleeper()
    let log = RecordingLogSink()
    let stops = StopTasks()
    let engine: SyncEngine

    var device: BLEDevice { BLEDevice(id: peripheral, name: nil) }

    /// Commands the peripheral received, decoded.
    var sent: [DeviceCommand] { fake.writes.compactMap(ReferenceWireFormat.decodeCommand) }

    init(silent: Bool = false, acknowledgesDisconnects: Bool = true) async throws {
        _ = try await store.recover()
        fake.known = [peripheral]
        fake.simulation = FakeCentral.Simulation(
            completesSetup: true,
            acknowledgesWrites: true,
            acknowledgesDisconnects: acknowledgesDisconnects
        )
        let transport = CoreBluetoothTransport(
            configuration: SyncConfiguration(
                serviceUUID: UUID(),
                notifyCharacteristicUUID: UUID(),
                writeCharacteristicUUID: UUID(),
                storageDirectory: URL(fileURLWithPath: NSTemporaryDirectory())
            ),
            sleeper: sleeper,
            log: log,
            disconnectTimeoutNanoseconds: disconnectTimeout,
            makeDriver: fake.makeDriver
        )
        var configuration = SyncEngine.Configuration()
        configuration.handshakeTimeoutNanoseconds = handshakeTimeout
        configuration.progressPollNanoseconds = pollInterval
        configuration.reconnectPolicy = ReconnectPolicy(baseDelayNanoseconds: 100, maxDelayNanoseconds: 1_000, maxAttempts: 2)
        engine = SyncEngine(transport: transport, store: store, sleeper: sleeper, log: log, configuration: configuration)
        if !silent {
            answerStatus()
        }
    }

    /// Starts `engine.stop()` in a task that teardown verifies has returned.
    func stop() -> Task<Void, Never> {
        let task = Task { [engine] in await engine.stop() }
        stops.add(task)
        return task
    }

    /// Ends every wait a suspended `stop()` can be behind: the peripheral's disconnect callback, power loss,
    /// and every pending timer.
    func release() async {
        if fake.created > 0 {
            fake.emit(.disconnected(peripheral))
            fake.emit(.stateChanged(.poweredOff))
        }
        for duration in Set(await sleeper.pending) {
            await sleeper.wake(nanoseconds: duration)
        }
    }

    func answerStatus() {
        let status = statusFrame(boot: 1, available: 1 ... 1)
        fake.simulation.responder = { ReferenceWireFormat.decodeCommand($0) == .statusRequest ? [status] : [] }
    }

    func push(_ record: BLERecord) {
        for frame in recordFrames(record) {
            fake.emit(.valueUpdated(peripheral, frame))
        }
    }

    /// Fires the handshake watchdog of a silent session, then the disconnect timeout that both the watchdog's
    /// and the session's own `disconnect()` wait on when the cancel is never answered.
    func timeOutHandshakeAndDisconnect() async {
        await waitUntil { await sleeper.pending.contains(handshakeTimeout) }
        await sleeper.wake(nanoseconds: handshakeTimeout)
        await waitUntil { await sleeper.pending.filter { $0 == disconnectTimeout }.count == 2 }
        await sleeper.wake(nanoseconds: disconnectTimeout)
    }
}

/// `engine.stop()` tasks a test started.
private final class StopTasks: @unchecked Sendable {
    private let lock = NSLock()
    private var tasks: [Task<Void, Never>] = []

    var all: [Task<Void, Never>] {
        lock.lock()
        defer { lock.unlock() }
        return tasks
    }

    func add(_ task: Task<Void, Never>) {
        lock.lock()
        tasks.append(task)
        lock.unlock()
    }
}

/// Polls in real time for at most `timeout` seconds; timers are driven by `ManualSleeper`.
private func waitUntil(
    timeout: TimeInterval = 5,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ condition: @Sendable () async -> Bool
) async {
    let deadline = Date().addingTimeInterval(timeout)
    while !(await condition()) {
        guard Date() < deadline else {
            XCTFail("condition not met in time", file: file, line: line)
            return
        }
        try? await Task.sleep(nanoseconds: 1_000_000)
    }
}
