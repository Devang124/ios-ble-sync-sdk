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

/// Moves `sleeper` to its next deadline whenever `condition` does not hold within `window` seconds of real
/// time. Returns whether it held before `maxSteps` such moves.
func driveVirtualTime(
    _ sleeper: VirtualSleeper,
    window: TimeInterval = 0.05,
    maxSteps: Int,
    until condition: @Sendable () async -> Bool
) async -> Bool {
    for _ in 0 ... maxSteps {
        let deadline = Date().addingTimeInterval(window)
        while true {
            if await condition() { return true }
            guard Date() < deadline else { break }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        if let next = await sleeper.nextDeadline {
            await sleeper.advance(to: next)
        }
    }
    return false
}

/// The real `SyncEngine` and `FileRecordStore` against a `SimulatedTransport`, all on one `VirtualSleeper`.
/// Every ACK the engine writes is checked against the ledger before the device sees it. The harness keeps
/// what each store lineage has held, including what was processed or left behind by a reinstall or a
/// restore, so `violations(settled:)` can check a whole run against what the device generated.
final class SimulationHarness: @unchecked Sendable {
    let sleeper: VirtualSleeper
    let ledger: CommitLedger
    let transport: SimulatedTransport
    let configuration: SyncEngine.Configuration
    private let window: TimeInterval
    /// Every directory the harness made, removed when it is released.
    private var directories: [URL] = []
    private(set) var directory: URL
    private(set) var store: CommitTrackingStore
    private(set) var engine: SyncEngine
    /// Every record the device generated, in generation order.
    private(set) var generated: [BLERecord] = []
    /// Items marked processed, per store directory, in store order.
    private var processed: [URL: [SyncItem.Content]] = [:]
    /// The full contents of store lineages left behind by a restart in another directory.
    private var retired: [[SyncItem.Content]] = []

    init(
        seed: UInt64 = 1,
        simulation: SimulationConfiguration = SimulationConfiguration(),
        faults: FaultConfiguration = FaultConfiguration(),
        bufferLimit: Int = 64,
        logLimit: Int? = nil,
        window: TimeInterval = 0.05,
        configure: (inout SyncEngine.Configuration) -> Void = { _ in }
    ) throws {
        let sleeper = VirtualSleeper()
        let ledger = CommitLedger()
        self.sleeper = sleeper
        self.ledger = ledger
        self.window = window
        let device = try XCTUnwrap(SimulatedDevice(configuration: simulation, seed: seed))
        transport = try XCTUnwrap(SimulatedTransport(device: device, faults: faults, seed: seed, sleeper: sleeper, bufferLimit: bufferLimit, logLimit: logLimit) { command in
            if case let .ack(cursor) = command {
                ledger.checkAck(cursor)
            }
        })
        var configuration = SyncEngine.Configuration()
        configure(&configuration)
        self.configuration = configuration
        let directory = try makeTemporaryDirectory()
        directories.append(directory)
        self.directory = directory
        store = CommitTrackingStore(directory: directory, ledger: ledger)
        engine = SyncEngine(transport: transport, store: store, sleeper: sleeper, log: RecordingLogSink(), configuration: configuration)
    }

    deinit {
        for directory in directories {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    func start() async {
        await engine.start(device: transport.peripheral)
    }

    func generate(_ count: Int) async -> [BLERecord] {
        let records = await transport.generate(count)
        generated += records
        return records
    }

    /// Ends the engine as process termination would, then starts a new engine and store on `directory`,
    /// by default the current one.
    func restart(in directory: URL? = nil) async throws {
        await engine.stop()
        let next = directory ?? self.directory
        if next != self.directory {
            retired.append(try await lineage())
        }
        await store.inner.simulateTermination()
        self.directory = next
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
        processed[copy] = processed[directory]
        return copy
    }

    /// Lets the engine work and moves virtual time to the next deadline whenever `condition` does not hold
    /// within the harness's real-time window. Fails after `maxSteps` such moves.
    @discardableResult
    func run(
        maxSteps: Int = 400,
        file: StaticString = #filePath,
        line: UInt = #line,
        until condition: @Sendable () async -> Bool
    ) async -> Bool {
        let held = await drive(maxSteps: maxSteps, until: condition)
        if !held {
            XCTFail("condition not met within \(maxSteps) steps of virtual time", file: file, line: line)
        }
        return held
    }

    /// `run` without failing: whether `condition` held within `maxSteps` moves of virtual time.
    func drive(maxSteps: Int, until condition: @Sendable () async -> Bool) async -> Bool {
        await driveVirtualTime(sleeper, window: window, maxSteps: maxSteps, until: condition)
    }

    /// Records committed to the current store and not yet processed, in store order.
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

    /// The current store's unprocessed items, in store order.
    func contents() async throws -> [SyncItem.Content] {
        try await unprocessed().map(\.content)
    }

    /// Marks everything committed so far as processed, as a consumer that has caught up.
    func processAll() async throws {
        let items = try await unprocessed()
        guard let last = items.last else { return }
        try await store.inner.markProcessed(through: last.position)
        processed[directory, default: []] += items.map(\.content)
    }

    func compact() async throws {
        _ = try await store.inner.recover()
        try await store.inner.compact()
    }

    /// Unprocessed entries in the current store.
    func pendingCount() async throws -> Int {
        try await store.inner.recover().pendingCount
    }

    /// Bytes of the current store directory.
    func storeSize() throws -> Int {
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])
        return try files.reduce(0) { $0 + (try $1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
    }

    /// Stops the engine and checks the invariants every simulated run must keep: every ACK named a durable
    /// cursor, the engine wrote only reference commands, no record was stored twice, and
    /// `violations(settled: false)` finds nothing.
    func finish(file: StaticString = #filePath, line: UInt = #line) async throws {
        await engine.stop()
        let found = try await violations(settled: false)
        XCTAssertEqual(found, [], file: file, line: line)
        XCTAssertEqual(ledger.undurableAcks, [], "ACK before commit", file: file, line: line)
        XCTAssertGreaterThan(ledger.ackCount, 0, "no ACK checked", file: file, line: line)
        let rejected = await transport.rejectedWrites
        XCTAssertEqual(rejected, [], file: file, line: line)
        let ids = try await committedRecords().map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count, "a record was stored twice", file: file, line: line)
    }

    /// Checks the whole run against what the device generated and overwrote, across every store lineage:
    ///
    /// - every ACK named a durable cursor and every write was a reference command;
    /// - a lineage holds each record at most once, in generation order;
    /// - a loss marker sits only in a gap that holds records the device overwrote and this lineage never
    ///   got, with no more markers than such records: the engine reports a boot's loss again only once the
    ///   device has overwritten past the previous report. A marker does not carry the sequence it reports
    ///   through, so a second report of the same overwrite inside such a gap is not detected;
    /// - every generated record was stored by some lineage or was overwritten inside a marked gap;
    /// - the current store holds at most `maxPendingEntries` unprocessed entries.
    ///
    /// With `settled`, also that the device holds nothing unacknowledged and reports no overwrite.
    func violations(settled: Bool) async throws -> [String] {
        var found: [String] = []
        if !ledger.undurableAcks.isEmpty {
            found.append("\(ledger.undurableAcks.count) ACKs named a cursor no commit or recovery had returned")
        }
        let rejected = await transport.rejectedWriteTotal
        if rejected > 0 {
            found.append("\(rejected) writes were not reference commands")
        }
        let device = await transport.device
        let overwritten = Set(device.overwrittenRecords)
        let index = Dictionary(uniqueKeysWithValues: generated.enumerated().map { ($1.id, $0) })
        var stored: Set<BLERecord.ID> = []
        var covered: Set<BLERecord.ID> = []
        for (number, items) in (retired + [try await lineage()]).enumerated() {
            var last = -1
            var markers = 0
            func closeGap(before next: Int) {
                guard markers > 0 else { return }
                let lost = generated[(last + 1) ..< next].filter { overwritten.contains($0.id) }
                if markers > lost.count {
                    found.append("lineage \(number): \(markers) loss markers before generated index \(next) cover \(lost.count) overwritten records")
                }
                covered.formUnion(lost.map(\.id))
                markers = 0
            }
            for item in items {
                switch item {
                case .recordsLost:
                    markers += 1
                case let .record(record):
                    guard let position = index[record.id] else {
                        found.append("lineage \(number): a record the device never generated")
                        continue
                    }
                    guard position > last else {
                        found.append("lineage \(number): generated index \(position) after \(last)")
                        continue
                    }
                    closeGap(before: position)
                    last = position
                    stored.insert(record.id)
                }
            }
            closeGap(before: generated.count)
        }
        let missing = generated.filter { !stored.contains($0.id) && !covered.contains($0.id) }
        if !missing.isEmpty {
            let indices = missing.compactMap { index[$0.id] }
            found.append("\(missing.count) records neither stored nor reported lost, generated indices \(indices.prefix(10))")
        }
        let pending = try await pendingCount()
        if pending > configuration.maxPendingEntries {
            found.append("\(pending) unprocessed entries, above \(configuration.maxPendingEntries)")
        }
        if settled {
            if !device.heldRecords.isEmpty {
                found.append("the device still holds \(device.heldRecords.count) unacknowledged records")
            }
            if let through = device.status.overwrittenThrough {
                found.append("the device still reports an overwrite through \(through)")
            }
        }
        return found
    }

    /// Everything the current store's lineage has held: what was processed, then what is unprocessed.
    private func lineage() async throws -> [SyncItem.Content] {
        try await processed[directory, default: []] + contents()
    }

    /// Recovers the store first if the engine has not yet, as reading needs a recovered store.
    private func unprocessed() async throws -> [SyncItem] {
        _ = try await store.inner.recover()
        var items: [SyncItem] = []
        while true {
            let next = try await store.inner.entries(after: items.last?.position, limit: 100)
            guard !next.isEmpty else { return items }
            items += next
        }
    }
}
