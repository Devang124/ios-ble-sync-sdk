//
//  SimulationHarness.swift
//  BLESyncSDK
//
//  Created by Devang on 07/12/26.
//

import BLESyncSimulator
import Foundation
import XCTest
@testable import BLESyncSDK

/// Cursors that are durable in a store directory: returned by a successful commit or by recovery. Shared by
/// every store a harness opens, so an ACK after a restart is checked against what the files hold.
final class CommitLedger: @unchecked Sendable {
    private let lock = NSLock()
    private var cursors: Set<Data> = []
    private var acks: [Data] = []
    private var violations: [Data] = []

    func recordDurable(_ cursor: Data?) {
        guard let cursor else { return }
        locked { _ = cursors.insert(cursor) }
    }

    func checkAck(_ cursor: Data) {
        locked {
            acks.append(cursor)
            if !cursors.contains(cursor) {
                violations.append(cursor)
            }
        }
    }

    var ackCount: Int { locked { acks.count } }
    /// ACKs whose cursor no successful commit or recovery had returned when they were written.
    var undurableAcks: [Data] { locked { violations } }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

/// `FileRecordStore` that notes in a ledger every cursor it has made durable.
final class CommitTrackingStore: RecordStore, @unchecked Sendable {
    let inner: FileRecordStore
    private let ledger: CommitLedger

    init(directory: URL, ledger: CommitLedger) {
        inner = FileRecordStore(directory: directory)
        self.ledger = ledger
    }

    func recover() async throws -> StoreState {
        let state = try await inner.recover()
        ledger.recordDurable(state.deviceCursor)
        return state
    }

    func commit(_ contents: [SyncItem.Content], deviceCursor: Data?) async throws -> CommitReceipt {
        let receipt = try await inner.commit(contents, deviceCursor: deviceCursor)
        ledger.recordDurable(receipt.deviceCursor)
        return receipt
    }

    func entries(after position: StorePosition?, limit: Int) async throws -> [SyncItem] {
        try await inner.entries(after: position, limit: limit)
    }

    func markProcessed(through position: StorePosition) async throws {
        try await inner.markProcessed(through: position)
    }

    func compact() async throws {
        try await inner.compact()
    }
}

/// The real `SyncEngine` and `FileRecordStore` against a `SimulatedTransport`, all on one `VirtualSleeper`.
/// Every ACK the engine writes is checked against the ledger before the device sees it.
final class SimulationHarness: @unchecked Sendable {
    let sleeper: VirtualSleeper
    let ledger: CommitLedger
    let transport: SimulatedTransport
    private let configuration: SyncEngine.Configuration
    private var directories: [URL] = []
    private(set) var store: CommitTrackingStore
    private(set) var engine: SyncEngine

    init(
        seed: UInt64 = 1,
        simulation: SimulationConfiguration = SimulationConfiguration(),
        faults: FaultConfiguration = FaultConfiguration(),
        bufferLimit: Int = 64,
        configure: (inout SyncEngine.Configuration) -> Void = { _ in }
    ) throws {
        let sleeper = VirtualSleeper()
        let ledger = CommitLedger()
        self.sleeper = sleeper
        self.ledger = ledger
        let device = try XCTUnwrap(SimulatedDevice(configuration: simulation, seed: seed))
        transport = try XCTUnwrap(SimulatedTransport(device: device, faults: faults, seed: seed, sleeper: sleeper, bufferLimit: bufferLimit) { command in
            if case let .ack(cursor) = command {
                ledger.checkAck(cursor)
            }
        })
        var configuration = SyncEngine.Configuration()
        configure(&configuration)
        self.configuration = configuration
        let directory = try makeTemporaryDirectory()
        directories.append(directory)
        store = CommitTrackingStore(directory: directory, ledger: ledger)
        engine = SyncEngine(transport: transport, store: store, sleeper: sleeper, log: RecordingLogSink(), configuration: configuration)
    }

    deinit {
        for directory in directories {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    var directory: URL { directories[directories.count - 1] }

    func start() async {
        await engine.start(device: transport.peripheral)
    }

    func generate(_ count: Int) async -> [BLERecord] {
        await transport.generate(count)
    }

    /// Ends the engine as process termination would, then starts a new engine and store on `directory`,
    /// by default the current one.
    func restart(in directory: URL? = nil) async throws {
        await engine.stop()
        await store.inner.simulateTermination()
        let next = directory ?? self.directory
        if next != self.directory {
            directories.append(next)
        }
        store = CommitTrackingStore(directory: next, ledger: ledger)
        engine = SyncEngine(transport: transport, store: store, sleeper: sleeper, log: RecordingLogSink(), configuration: configuration)
        await start()
    }

    /// A new empty directory, as after the app is deleted and installed again.
    func freshDirectory() throws -> URL {
        let directory = try makeTemporaryDirectory()
        directories.append(directory)
        return directory
    }

    /// A copy of the current directory, as a backup taken now. Take it while the engine is stopped.
    func backup() throws -> URL {
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("BLESyncSDKTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.copyItem(at: directory, to: copy)
        directories.append(copy)
        return copy
    }

    /// Lets the engine work and moves virtual time to the next deadline whenever `condition` does not hold
    /// within a short real-time wait. Fails after `maxSteps` such moves.
    @discardableResult
    func run(
        maxSteps: Int = 400,
        file: StaticString = #filePath,
        line: UInt = #line,
        until condition: @Sendable () async -> Bool
    ) async -> Bool {
        for _ in 0 ... maxSteps {
            if await holds(within: 0.05, condition) { return true }
            if let next = await sleeper.nextDeadline {
                await sleeper.advance(to: next)
            }
        }
        XCTFail("condition not met within \(maxSteps) steps of virtual time", file: file, line: line)
        return false
    }

    /// Records committed to the current store, in store order.
    func committedRecords() async throws -> [BLERecord] {
        try await contents().compactMap {
            guard case let .record(record) = $0 else { return nil }
            return record
        }
    }

    /// Records committed to the current store so far, or 0 while it cannot be read.
    func committedCount() async -> Int {
        (try? await committedRecords().count) ?? 0
    }

    /// Everything in the current store, in store order. Marks it delivered, as the consumer would.
    func contents() async throws -> [SyncItem.Content] {
        var contents: [SyncItem.Content] = []
        var last: StorePosition?
        while true {
            let items = try await store.inner.entries(after: last, limit: 100)
            guard let final = items.last else { return contents }
            contents += items.map(\.content)
            last = final.position
        }
    }

    /// Marks everything committed so far as processed, as a consumer that has caught up.
    func processAll() async throws {
        var last: StorePosition?
        while true {
            let items = try await store.inner.entries(after: last, limit: 100)
            guard let final = items.last else { break }
            last = final.position
        }
        if let last {
            try await store.inner.markProcessed(through: last)
        }
    }

    /// Stops the engine and checks the invariants every simulated run must keep: every ACK named a durable
    /// cursor, the engine wrote only reference commands, and no record was stored twice.
    func finish(file: StaticString = #filePath, line: UInt = #line) async throws {
        await engine.stop()
        XCTAssertEqual(ledger.undurableAcks, [], "ACK before commit", file: file, line: line)
        XCTAssertGreaterThan(ledger.ackCount, 0, "no ACK checked", file: file, line: line)
        let rejected = await transport.rejectedWrites
        XCTAssertEqual(rejected, [], file: file, line: line)
        let ids = try await committedRecords().map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count, "a record was stored twice", file: file, line: line)
    }

    /// Whether `condition` holds within `seconds` of real time.
    private func holds(within seconds: TimeInterval, _ condition: @Sendable () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !(await condition()) {
            guard Date() < deadline else { return false }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return true
    }
}
