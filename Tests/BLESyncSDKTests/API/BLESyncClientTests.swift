//
//  BLESyncClientTests.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

import Foundation
import XCTest
@testable import BLESyncSDK

final class BLESyncClientTests: XCTestCase {
    private let deviceA = BLEDevice(id: UUID(), name: "A")
    private let deviceB = BLEDevice(id: UUID(), name: "B")

    private func directory() throws -> URL {
        let directory = try makeTemporaryDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func harness(
        inner: RecordStore = InMemoryRecordStore(),
        directory: URL? = nil,
        maxPendingItems: Int = 1_000
    ) throws -> Harness {
        try Harness(inner: inner, directory: directory ?? self.directory(), maxPendingItems: maxPendingItems)
    }

    // MARK: - Configuration

    func testInvalidConfigurationIsRejectedBeforeCreatingTheDirectory() throws {
        let missing = try directory().appendingPathComponent("never", isDirectory: true)
        for configuration in [
            configuration(missing, maxPendingItems: 0),
            configuration(missing, maxPendingItems: -1),
            configuration(URL(string: "https://example.com/store")!, maxPendingItems: 10),
        ] {
            XCTAssertThrowsError(try makeClient(configuration)) {
                XCTAssertEqual($0 as? SyncError, .invalidConfiguration)
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
    }

    func testValidConfigurationCreatesTheDirectory() throws {
        let directory = try directory().appendingPathComponent("a/b", isDirectory: true)
        _ = try makeClient(configuration(directory, maxPendingItems: 1))
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path))
    }

    func testUncreatableDirectoryFailsPersistence() throws {
        let file = try directory().appendingPathComponent("file")
        try Data([1]).write(to: file)
        XCTAssertThrowsError(try makeClient(configuration(file.appendingPathComponent("store"), maxPendingItems: 10))) {
            XCTAssertEqual($0 as? SyncError, .persistenceFailed)
        }
    }

    // MARK: - Lifecycle

    func testRecordsAreDeliveredAndAcknowledgmentSurvivesReopen() async throws {
        let directory = try directory()
        let file = FileRecordStore(directory: directory)
        let h = try harness(inner: file, directory: directory)
        try await h.startSyncing(deviceA)
        for sequence: UInt32 in 1 ... 3 {
            await h.push(wireRecord(sequence))
        }

        let items = h.client.items
        var iterator = items.makeAsyncIterator()
        var delivered: [SyncItem] = []
        for _ in 0 ..< 3 {
            delivered.append(try await nextItem(&iterator))
        }
        XCTAssertEqual(delivered.map(\.content), (1 ... 3).map { .record(wireRecord($0)) })
        try await items.markProcessed(through: delivered[1])
        await h.client.stop()

        await file.simulateTermination()
        let reopened = FileRecordStore(directory: directory)
        let processed = try await reopened.recover().processedThrough
        XCTAssertEqual(processed, position(2))
    }

    func testStartAndStopAreIdempotent() async throws {
        let h = try harness()
        await h.client.stop()
        try await h.startSyncing(deviceA)
        try await h.client.start(device: deviceA)
        let connects = await h.connects()
        XCTAssertEqual(connects, 1)

        await h.client.stop()
        await h.client.stop()
        let stopped = await h.client.state
        XCTAssertEqual(stopped, .idle)

        try await h.startSyncing(deviceA)
        let reconnects = await h.connects()
        XCTAssertEqual(reconnects, 2)
    }

    func testItemsStayReadableAfterStopAndAcknowledgingDoesNotReconnect() async throws {
        let h = try harness(maxPendingItems: 2)
        try await h.startSyncing(deviceA)
        await h.push(wireRecord(1))
        await h.push(wireRecord(2))
        await waitUntil { await h.client.state == .paused }
        await h.client.stop()

        let items = h.client.items
        var iterator = items.makeAsyncIterator()
        _ = try await iterator.next()
        let second = try await nextItem(&iterator)
        XCTAssertEqual(second.content, .record(wireRecord(2)))
        try await items.markProcessed(through: second)
        await h.client.maintenanceFinished()

        let connects = await h.connects()
        XCTAssertEqual(connects, 1)
        let state = await h.client.state
        XCTAssertEqual(state, .idle)
    }

    func testReleasingTheClientStopsSyncAndEndsStateStreams() async throws {
        let transport = ScriptedTransport()
        await transport.respond(answerStatus)
        var client: BLESyncClient? = try makeClient(configuration(try directory(), maxPendingItems: 10), transport: transport)
        weak let released = client
        try await client?.start(device: deviceA)
        await waitUntil { await transport.sends.count == 2 }
        let observed = await client?.states
        let stream = try XCTUnwrap(observed)
        let ended = Flag()
        Task {
            for await _ in stream {}
            await ended.set()
        }

        client = nil

        XCTAssertNil(released)
        await waitUntil { await transport.events.last == .disconnect }
        await waitUntil { await ended.isSet }
    }

    // MARK: - State subscribers

    func testNewSubscriberGetsTheLatestStateFirst() async throws {
        let h = try harness()
        let before = await first(of: await h.client.states)
        XCTAssertEqual(before, .idle)

        try await h.startSyncing(deviceA)
        _ = await states(in: await h.client.states, until: .syncing)
        let after = await first(of: await h.client.states)
        XCTAssertEqual(after, .syncing)
    }

    func testSubscribersOnEitherSideOfATransitionStartCorrectly() async throws {
        let h = try harness()
        let early = await h.client.states
        let earlyStates = Task { await states(in: early, until: .syncing) }

        try await h.startSyncing(deviceA)
        let seen = await earlyStates.value
        XCTAssertEqual(seen.first, .idle)
        XCTAssertEqual(seen.last, .syncing)
        let late = await first(of: await h.client.states)
        XCTAssertEqual(late, .syncing)
    }

    func testEndedSubscribersAreRemoved() async throws {
        let h = try harness()
        let iterated = await h.client.states
        let reader = Task { for await _ in iterated {} }
        _ = await h.client.states
        let registered = await h.client.subscriberCount
        XCTAssertEqual(registered, 2)

        reader.cancel()
        await waitUntil { await h.client.subscriberCount == 0 }
        try await h.startSyncing(deviceA)
        let remaining = await h.client.subscriberCount
        XCTAssertEqual(remaining, 0)
    }

    // MARK: - Device binding

    func testFirstDeviceBindsAndAnotherIsRejectedAfterStop() async throws {
        let h = try harness()
        try await h.startSyncing(deviceA)
        await h.client.stop()

        await assertStart(h.client, deviceB, throws: .deviceMismatch)
        let connects = await h.connects()
        XCTAssertEqual(connects, 1)
        let state = await h.client.state
        XCTAssertEqual(state, .idle)
        let bound = try String(decoding: Data(contentsOf: h.directory.appendingPathComponent(DeviceBinding.fileName)), as: UTF8.self)
        XCTAssertEqual(bound, deviceA.id.uuidString)
    }

    func testAnotherDeviceWhileRunningIsRejectedAndSyncContinues() async throws {
        let h = try harness()
        try await h.startSyncing(deviceA)

        await assertStart(h.client, deviceB, throws: .deviceMismatch)
        let state = await h.client.state
        XCTAssertEqual(state, .syncing)
        let connects = await h.connects()
        XCTAssertEqual(connects, 1)
    }

    func testBindingSurvivesRelaunch() async throws {
        let directory = try directory()
        let first = try harness(directory: directory)
        try await first.startSyncing(deviceA)
        await first.client.stop()

        let relaunched = try harness(directory: directory)
        await assertStart(relaunched.client, deviceB, throws: .deviceMismatch)
        try await relaunched.startSyncing(deviceA)
    }

    func testConcurrentStartsWithDifferentDevicesBindOnlyOne() async throws {
        let (h, a, b) = (try harness(), deviceA, deviceB)
        async let first = startError(h.client, a)
        async let second = startError(h.client, b)
        let results = await [first, second]

        XCTAssertEqual(results.filter { $0 == nil }.count, 1)
        XCTAssertEqual(results.filter { $0 == .deviceMismatch }.count, 1)
    }

    func testUnreadableBindingFailsPersistence() async throws {
        let h = try harness()
        try Data("corrupt".utf8).write(to: h.directory.appendingPathComponent(DeviceBinding.fileName))

        await assertStart(h.client, deviceA, throws: .persistenceFailed)
        let connects = await h.connects()
        XCTAssertEqual(connects, 0)
    }

    func testSecondClientOnADirectoryInUseFails() async throws {
        let directory = try directory()
        let first = try harness(inner: FileRecordStore(directory: directory), directory: directory)
        try await first.startSyncing(deviceA)

        let second = try harness(inner: FileRecordStore(directory: directory), directory: directory)
        await assertStart(second.client, deviceA, throws: .persistenceFailed)
        let connects = await second.connects()
        XCTAssertEqual(connects, 0)
    }

    // MARK: - Persistence failures

    func testStartFailsWhenTheStoreCannotBeOpened() async throws {
        let h = try harness()
        await h.store.failRecoveries(1)

        await assertStart(h.client, deviceA, throws: .persistenceFailed)
        let connects = await h.connects()
        XCTAssertEqual(connects, 0)
        try await h.startSyncing(deviceA)
    }

    func testCommitFailureIsReportedThroughState() async throws {
        let inner = InMemoryRecordStore()
        let h = try harness(inner: inner)
        try await h.startSyncing(deviceA)
        await inner.failNextCommit(with: .io(errno: EIO))
        await h.push(wireRecord(1))

        await waitUntil { await h.client.state == .failed(.persistenceFailed) }
    }

    // MARK: - Backpressure

    func testIntakeResumesOnceHalfTheBacklogIsProcessed() async throws {
        let h = try harness(maxPendingItems: 4)
        try await h.startSyncing(deviceA)
        for sequence: UInt32 in 1 ... 4 {
            await h.push(wireRecord(sequence))
        }
        await waitUntil { await h.client.state == .paused }
        let items = h.client.items
        var iterator = items.makeAsyncIterator()
        let first = try await nextItem(&iterator)
        let second = try await nextItem(&iterator)

        try await items.markProcessed(through: first)
        await h.client.maintenanceFinished()
        let stillPaused = await h.client.state
        XCTAssertEqual(stillPaused, .paused)
        let connects = await h.connects()
        XCTAssertEqual(connects, 1)

        try await items.markProcessed(through: second)
        await waitUntil { await h.connects() == 2 }
        await waitUntil { await h.client.state == .syncing }
    }

    func testPauseObservedAfterEverythingWasProcessedStillResumes() async throws {
        let h = try harness(maxPendingItems: 1)
        try await h.startSyncing(deviceA)
        await h.store.commitGate.close()
        await h.push(wireRecord(1))
        await h.store.commitGate.arrived()

        let items = h.client.items
        var iterator = items.makeAsyncIterator()
        let item = try await nextItem(&iterator)
        try await items.markProcessed(through: item)
        await h.client.maintenanceFinished()
        let running = await h.client.state
        XCTAssertEqual(running, .syncing)

        await h.store.commitGate.open()
        await waitUntil { await h.connects() == 2 }
    }

    func testFullBacklogAtStartResumesWhenDrained() async throws {
        let inner = InMemoryRecordStore()
        _ = try await inner.recover()
        _ = try await inner.commit([.record(wireRecord(1)), .record(wireRecord(2))], deviceCursor: wireCursor(2))
        let h = try harness(inner: inner, maxPendingItems: 2)

        try await h.client.start(device: deviceA)
        await h.waitForPausedMaintenance()
        let connects = await h.connects()
        XCTAssertEqual(connects, 0)

        let items = h.client.items
        var iterator = items.makeAsyncIterator()
        _ = try await iterator.next()
        let last = try await nextItem(&iterator)
        try await items.markProcessed(through: last)
        await waitUntil { await h.connects() == 1 }
    }

    // MARK: - Maintenance

    func testBacklogReadFailureNeitherResumesNorCompacts() async throws {
        let h = try harness(maxPendingItems: 2)
        try await h.startSyncing(deviceA)
        await h.push(wireRecord(1))
        await h.push(wireRecord(2))
        await h.waitForPausedMaintenance()
        let items = h.client.items
        var iterator = items.makeAsyncIterator()
        let first = try await nextItem(&iterator)
        let second = try await nextItem(&iterator)

        await h.store.failRecoveries(1)
        try await items.markProcessed(through: first)
        await h.client.maintenanceFinished()
        XCTAssertTrue(h.log.events.contains("maintenance_state_unavailable"))
        let paused = await h.client.state
        XCTAssertEqual(paused, .paused)
        let connects = await h.connects()
        XCTAssertEqual(connects, 1)
        let attempts = await h.store.compactAttempts
        XCTAssertEqual(attempts, 0)

        try await items.markProcessed(through: second)
        await waitUntil { await h.connects() == 2 }
    }

    func testCompactionRunsOncePerThreshold() async throws {
        let h = try await seededHarness(count: 5, maxPendingItems: 2)
        let compactions = try await acknowledgeEach(4, in: h) { await h.store.compactions }
        XCTAssertEqual(compactions, [0, 1, 1, 2])
    }

    func testFailedCompactionKeepsTheBaseline() async throws {
        let h = try await seededHarness(count: 5, maxPendingItems: 2)
        await h.store.failNextCompaction()
        let attempts = try await acknowledgeEach(4, in: h) { await h.store.compactAttempts }
        let compactions = await h.store.compactions

        XCTAssertEqual(attempts, [0, 1, 2, 2])
        XCTAssertEqual(compactions, 1)
        XCTAssertEqual(h.log.events.filter { $0 == "compaction_failed" }.count, 1)
    }

    /// The test store suspends inside `compact()` without blocking its actor, so this shows only that the
    /// client's maintenance worker never holds up acknowledgments. `FileRecordStore` compacts synchronously
    /// inside its actor, so there an acknowledgment write can wait for a running compaction.
    func testAcknowledgmentsDuringCompactionAreRecheckedAfterIt() async throws {
        let h = try await seededHarness(count: 5, maxPendingItems: 2)
        let items = h.client.items
        var iterator = items.makeAsyncIterator()
        var delivered: [SyncItem] = []
        for _ in 0 ..< 4 {
            delivered.append(try await nextItem(&iterator))
        }
        await h.store.compactGate.close()
        try await items.markProcessed(through: delivered[1])
        await h.store.compactGate.arrived()

        let acknowledged = Flag()
        let later = [delivered[2], delivered[3]]
        let acknowledging = Task {
            for item in later {
                try await items.markProcessed(through: item)
            }
            await acknowledged.set()
        }
        await waitUntil { await acknowledged.isSet }
        try await acknowledging.value
        let held = await h.store.compactAttempts
        XCTAssertEqual(held, 1)

        await h.store.compactGate.open()
        await h.client.maintenanceFinished()
        let compactions = await h.store.compactions
        XCTAssertEqual(compactions, 2)
        let overlapping = await h.store.maxActiveCompactions
        XCTAssertEqual(overlapping, 1)
    }

    func testFileStoreCompactionKeepsUnprocessedItems() async throws {
        let directory = try directory()
        let file = FileRecordStore(directory: directory)
        _ = try await file.recover()
        for id: UInt8 in 1 ... 5 {
            _ = try await file.commit([.record(makeRecord(id))], deviceCursor: nil)
        }
        let h = try harness(inner: file, directory: directory, maxPendingItems: 2)
        _ = try await acknowledgeEach(4, in: h) { () }

        let compactions = await h.store.compactions
        XCTAssertEqual(compactions, 2)
        let logged = logEntries(try logBytes(in: directory)).compactMap { entry -> StorePosition? in
            guard case let .record(_, position) = entry else { return nil }
            return position
        }
        XCTAssertEqual(logged, [position(3), position(4), position(5)])

        await file.simulateTermination()
        var reopened = ItemDelivery(store: FileRecordStore(directory: directory)).items.makeAsyncIterator()
        let next = try await reopened.next()
        XCTAssertEqual(next?.content, .record(makeRecord(5)))
    }

    // MARK: - Discovery

    func testDiscoveryPassesDevicesAndStopsScanningWhenTheLoopEnds() async throws {
        let h = try harness()
        await h.transport.scriptDiscovery([deviceA, deviceB])
        let stopped = Flag()
        let stops = Task {
            for await _ in h.transport.scanStops {
                await stopped.set()
                return
            }
        }

        var found: BLEDevice?
        for try await device in h.client.discoverDevices() {
            found = device
            break
        }

        XCTAssertEqual(found, deviceA)
        await waitUntil { await stopped.isSet }
        stops.cancel()
    }

    func testDiscoveryMapsTransportErrors() async throws {
        let h = try harness()
        for (transportError, expected) in [
            (TransportError.bluetoothUnavailable(.unauthorized), SyncError.bluetoothUnavailable(.unauthorized)),
            (TransportError.connectionLost, SyncError.connectionFailed),
        ] {
            await h.transport.scriptDiscovery([deviceA], then: transportError)
            var found: [BLEDevice] = []
            do {
                for try await device in h.client.discoverDevices() {
                    found.append(device)
                }
                XCTFail("Expected \(expected)")
            } catch {
                XCTAssertEqual(error as? SyncError, expected)
            }
            XCTAssertEqual(found, [deviceA])
        }
    }

    // MARK: - Helpers

    private func configuration(_ directory: URL, maxPendingItems: Int) -> SyncConfiguration {
        SyncConfiguration(
            serviceUUID: UUID(),
            notifyCharacteristicUUID: UUID(),
            writeCharacteristicUUID: UUID(),
            storageDirectory: directory,
            maxPendingItems: maxPendingItems
        )
    }

    private func makeClient(_ configuration: SyncConfiguration, transport: ScriptedTransport = ScriptedTransport()) throws -> BLESyncClient {
        try BLESyncClient(configuration: configuration, transport: transport, store: InMemoryRecordStore(),
                          sleeper: ManualSleeper(), log: RecordingLogSink())
    }

    /// A client over `count` stored records that is never started.
    private func seededHarness(count: UInt8, maxPendingItems: Int) async throws -> Harness {
        let inner = InMemoryRecordStore()
        _ = try await inner.recover()
        for id in 1 ... count {
            _ = try await inner.commit([.record(makeRecord(id))], deviceCursor: nil)
        }
        return try harness(inner: inner, maxPendingItems: maxPendingItems)
    }

    /// Acknowledges the first `count` items one at a time, sampling `value` after each maintenance pass.
    private func acknowledgeEach<T>(_ count: Int, in h: Harness, _ value: () async -> T) async throws -> [T] {
        let items = h.client.items
        var iterator = items.makeAsyncIterator()
        var samples: [T] = []
        for _ in 0 ..< count {
            let item = try await nextItem(&iterator)
            try await items.markProcessed(through: item)
            await h.client.maintenanceFinished()
            samples.append(await value())
        }
        return samples
    }

    private func assertStart(
        _ client: BLESyncClient,
        _ device: BLEDevice,
        throws expected: SyncError,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let error = await startError(client, device)
        XCTAssertEqual(error, expected, file: file, line: line)
    }
}

private struct Harness {
    let directory: URL
    let transport = ScriptedTransport()
    let store: ProbeStore
    let log = RecordingLogSink()
    let client: BLESyncClient

    init(inner: RecordStore, directory: URL, maxPendingItems: Int) throws {
        self.directory = directory
        store = ProbeStore(inner: inner)
        client = try BLESyncClient(
            configuration: SyncConfiguration(
                serviceUUID: UUID(),
                notifyCharacteristicUUID: UUID(),
                writeCharacteristicUUID: UUID(),
                storageDirectory: directory,
                maxPendingItems: maxPendingItems
            ),
            transport: transport,
            store: store,
            sleeper: ManualSleeper(),
            log: log
        )
    }

    /// Starts the client and waits until the engine has answered the device's status with a RESUME.
    func startSyncing(_ device: BLEDevice) async throws {
        await transport.respond(answerStatus)
        let resumes = await transport.sends.filter { if case .resume = $0 { return true } else { return false } }.count
        try await client.start(device: device)
        await waitUntil {
            await transport.sends.filter { if case .resume = $0 { return true } else { return false } }.count > resumes
        }
    }

    func push(_ record: BLERecord) async {
        for frame in recordFrames(record) {
            await transport.push(frame)
        }
    }

    func connects() async -> Int {
        await transport.events.filter { $0 == .connect }.count
    }

    /// Waits until the client has seen `.paused` and finished the maintenance pass it requested.
    func waitForPausedMaintenance() async {
        _ = await states(in: await client.states, until: .paused)
        await client.maintenanceFinished()
    }
}

private let answerStatus: @Sendable (DeviceCommand) -> [Data] = {
    $0 == .statusRequest ? [statusFrame(boot: 1, available: 1 ... 4)] : []
}

/// Forwards to `inner`. Can fail recoveries and compactions, hold each commit after it is stored,
/// and hold compactions before they start; the gates suspend without blocking this actor.
private actor ProbeStore: RecordStore {
    let inner: RecordStore
    let commitGate = Gate()
    let compactGate = Gate()
    private(set) var compactAttempts = 0
    private(set) var compactions = 0
    private(set) var maxActiveCompactions = 0
    private var activeCompactions = 0
    private var recoveriesToFail = 0
    private var failCompaction = false

    init(inner: RecordStore) {
        self.inner = inner
    }

    func failRecoveries(_ count: Int) {
        recoveriesToFail = count
    }

    func failNextCompaction() {
        failCompaction = true
    }

    func recover() async throws -> StoreState {
        if recoveriesToFail > 0 {
            recoveriesToFail -= 1
            throw StoreError.unavailable
        }
        return try await inner.recover()
    }

    func commit(_ contents: [SyncItem.Content], deviceCursor: Data?) async throws -> CommitReceipt {
        let receipt = try await inner.commit(contents, deviceCursor: deviceCursor)
        await commitGate.pass()
        return receipt
    }

    func entries(after position: StorePosition?, limit: Int) async throws -> [SyncItem] {
        try await inner.entries(after: position, limit: limit)
    }

    func markProcessed(through position: StorePosition) async throws {
        try await inner.markProcessed(through: position)
    }

    func compact() async throws {
        compactAttempts += 1
        activeCompactions += 1
        maxActiveCompactions = max(maxActiveCompactions, activeCompactions)
        defer { activeCompactions -= 1 }
        await compactGate.pass()
        if failCompaction {
            failCompaction = false
            throw StoreError.io(errno: EIO)
        }
        try await inner.compact()
        compactions += 1
    }
}

/// When closed, holds every caller of `pass()` until `open()`.
private actor Gate {
    private var closed = false
    private var held: [CheckedContinuation<Void, Never>] = []
    private var arrivals: [CheckedContinuation<Void, Never>] = []

    func close() {
        closed = true
    }

    func open() {
        closed = false
        held.forEach { $0.resume() }
        held = []
    }

    func pass() async {
        guard closed else { return }
        arrivals.forEach { $0.resume() }
        arrivals = []
        await withCheckedContinuation { held.append($0) }
    }

    /// Returns once a caller is held.
    func arrived() async {
        guard held.isEmpty else { return }
        await withCheckedContinuation { arrivals.append($0) }
    }
}

private actor Flag {
    private(set) var isSet = false

    func set() {
        isSet = true
    }
}

private func startError(_ client: BLESyncClient, _ device: BLEDevice) async -> SyncError? {
    do {
        try await client.start(device: device)
        return nil
    } catch {
        return error as? SyncError
    }
}

private func nextItem(_ iterator: inout SyncItems.Iterator, file: StaticString = #filePath, line: UInt = #line) async throws -> SyncItem {
    let item = try await iterator.next()
    return try XCTUnwrap(item, file: file, line: line)
}

private func first(of stream: AsyncStream<SyncState>, file: StaticString = #filePath, line: UInt = #line) async -> SyncState? {
    await states(in: stream, until: nil, file: file, line: line).first
}

/// Reads `stream` until it yields `target`, or only its first state when `target` is nil.
/// Fails the test instead of waiting more than 5 seconds.
private func states(
    in stream: AsyncStream<SyncState>,
    until target: SyncState?,
    file: StaticString = #filePath,
    line: UInt = #line
) async -> [SyncState] {
    let reader = Task {
        var seen: [SyncState] = []
        for await state in stream {
            seen.append(state)
            if target == nil || state == target { return (seen, true) }
        }
        return (seen, false)
    }
    let timeout = Task {
        try await Task.sleep(nanoseconds: 5_000_000_000)
        reader.cancel()
    }
    let (seen, found) = await reader.value
    timeout.cancel()
    if !found {
        XCTFail("expected state not observed; saw \(seen)", file: file, line: line)
    }
    return seen
}

/// Polls in real time; the engine's own timers are driven by `ManualSleeper`.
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
