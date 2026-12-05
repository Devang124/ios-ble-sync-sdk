//
//  ItemDeliveryTests.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

import XCTest
@testable import BLESyncSDK

final class ItemDeliveryTests: XCTestCase {
    // MARK: - Reading

    func testItemsArriveInStoreOrderAcrossBatches() async throws {
        let store = ProbeStore()
        let loss = DataLossReport(lastRecordBeforeLoss: wireRecord(1).id)
        try await store.add([.record(wireRecord(1)), .recordsLost(loss), .record(wireRecord(5)), .record(wireRecord(6)), .record(wireRecord(7))])
        let items = ItemDelivery(store: store, batchSize: 2).items

        var iterator = items.makeAsyncIterator()
        var contents: [SyncItem.Content] = []
        for _ in 0 ..< 5 {
            contents.append(try await XCTUnwrapAsync(await iterator.next()).content)
        }
        XCTAssertEqual(contents, [.record(wireRecord(1)), .recordsLost(loss), .record(wireRecord(5)), .record(wireRecord(6)), .record(wireRecord(7))])
        let limits = await store.readLimits
        XCTAssertEqual(limits, [2, 2, 2])
    }

    func testReadsHappenOnlyOnDemand() async throws {
        let store = ProbeStore()
        try await store.addRecords(1 ... 10)
        let items = ItemDelivery(store: store, batchSize: 4).items
        var iterator = items.makeAsyncIterator()
        let beforeNext = await store.readLimits
        XCTAssertEqual(beforeNext, [])

        for _ in 0 ..< 4 {
            _ = try await iterator.next()
        }
        let afterFour = await store.readLimits
        XCTAssertEqual(afterFour, [4])
        _ = try await iterator.next()
        let afterFive = await store.readLimits
        XCTAssertEqual(afterFive, [4, 4])
    }

    func testLargeBacklogIsReadInBoundedBatches() async throws {
        let store = ProbeStore()
        try await store.addRecords(1 ... 10_000)
        let items = ItemDelivery(store: store, batchSize: 8).items
        var iterator = items.makeAsyncIterator()
        for sequence: UInt32 in 1 ... 100 {
            let item = try await iterator.next()
            XCTAssertEqual(item?.content, .record(wireRecord(sequence)))
        }
        let limits = await store.readLimits
        XCTAssertEqual(limits.count, 13)
        XCTAssertEqual(limits.max(), 8)
    }

    // MARK: - Acknowledgment

    func testReceivingDoesNotMarkProcessed() async throws {
        let directory = try makeTemporaryDirectory()
        let store = FileRecordStore(directory: directory)
        _ = try await store.recover()
        for sequence: UInt32 in 1 ... 3 {
            _ = try await store.commit([.record(wireRecord(sequence))], deviceCursor: nil)
        }
        var first = ItemDelivery(store: store).items.makeAsyncIterator()
        for _ in 0 ..< 3 {
            _ = try await first.next()
        }

        await store.simulateTermination()
        var reopened = ItemDelivery(store: FileRecordStore(directory: directory)).items.makeAsyncIterator()
        let item = try await reopened.next()
        XCTAssertEqual(item?.content, .record(wireRecord(1)))
    }

    func testCumulativeAcknowledgmentSurvivesReopen() async throws {
        let directory = try makeTemporaryDirectory()
        let store = FileRecordStore(directory: directory)
        _ = try await store.recover()
        for sequence: UInt32 in 1 ... 4 {
            _ = try await store.commit([.record(wireRecord(sequence))], deviceCursor: nil)
        }
        let items = ItemDelivery(store: store).items
        var iterator = items.makeAsyncIterator()
        var third: SyncItem?
        for _ in 0 ..< 3 {
            third = try await iterator.next()
        }
        try await items.markProcessed(through: try XCTUnwrap(third))
        let checkpoint = try await store.recover().processedThrough
        XCTAssertEqual(checkpoint, position(3))

        await store.simulateTermination()
        var reopened = ItemDelivery(store: FileRecordStore(directory: directory)).items.makeAsyncIterator()
        let next = try await reopened.next()
        XCTAssertEqual(next?.content, .record(wireRecord(4)))
    }

    func testInvalidAcknowledgmentsAreRejected() async throws {
        let store = ProbeStore()
        try await store.addRecords(1 ... 4)
        let items = ItemDelivery(store: store).items
        var iterator = items.makeAsyncIterator()
        let first = try await XCTUnwrapAsync(await iterator.next())
        let second = try await XCTUnwrapAsync(await iterator.next())
        let third = try await XCTUnwrapAsync(await iterator.next())

        try await items.markProcessed(through: second)
        await assertRejected(items, second)
        await assertRejected(items, first)
        let unstamped = try await store.inner.entries(after: position(2), limit: 1)[0]
        await assertRejected(items, unstamped)
        try await items.markProcessed(through: third)

        let calls = await store.acknowledgments
        XCTAssertEqual(calls, [position(2), position(3)])
    }

    func testFetchedButUndeliveredItemIsRejected() async throws {
        let store = ProbeStore()
        try await store.addRecords(1 ... 3)
        let items = ItemDelivery(store: store, batchSize: 4).items
        var iterator = items.makeAsyncIterator()
        let first = try await XCTUnwrapAsync(await iterator.next())
        let buffered = SyncItem(content: .record(wireRecord(2)), position: position(2), stamp: first.stamp)

        await assertRejected(items, buffered)
        let calls = await store.acknowledgments
        XCTAssertEqual(calls, [])
        let limits = await store.readLimits
        XCTAssertEqual(limits, [4])

        let second = try await XCTUnwrapAsync(await iterator.next())
        XCTAssertEqual(second.position, position(2))
        try await items.markProcessed(through: second)
        let checkpoint = try await store.inner.recover().processedThrough
        XCTAssertEqual(checkpoint, position(2))
    }

    func testItemFromAnotherDeliveryIsRejected() async throws {
        let storeA = ProbeStore()
        let storeB = ProbeStore()
        try await storeA.addRecords(1 ... 2)
        try await storeB.addRecords(1 ... 2)
        let itemsA = ItemDelivery(store: storeA).items
        let itemsB = ItemDelivery(store: storeB).items
        var iteratorA = itemsA.makeAsyncIterator()
        var iteratorB = itemsB.makeAsyncIterator()
        let itemA = try await XCTUnwrapAsync(await iteratorA.next())
        let itemB = try await XCTUnwrapAsync(await iteratorB.next())
        XCTAssertEqual(itemA.position, itemB.position)
        XCTAssertEqual(itemA.content, itemB.content)

        await assertRejected(itemsA, itemB)
        await assertRejected(itemsB, itemA)
        let untouchedA = try await storeA.inner.recover().processedThrough
        let untouchedB = try await storeB.inner.recover().processedThrough
        XCTAssertNil(untouchedA)
        XCTAssertNil(untouchedB)

        try await itemsA.markProcessed(through: itemA)
        try await itemsB.markProcessed(through: itemB)
    }

    func testItemFromAPreviousConsumerIsRejected() async throws {
        let store = ProbeStore()
        try await store.addRecords(1 ... 2)
        let items = ItemDelivery(store: store).items
        let itemA: SyncItem
        do {
            var consumerA = items.makeAsyncIterator()
            itemA = try await XCTUnwrapAsync(await consumerA.next())
        }

        let consumerB = Task { () throws -> SyncItem? in
            var iterator = items.makeAsyncIterator()
            return try await iterator.next()
        }
        let itemB = try await XCTUnwrapAsync(try await value(of: consumerB))
        XCTAssertEqual(itemB.position, position(1))
        XCTAssertEqual(itemB.content, .record(wireRecord(1)))
        XCTAssertEqual(itemB.position, itemA.position)
        XCTAssertNotEqual(itemB, itemA)

        await assertRejected(items, itemA)
        let rejectedCalls = await store.acknowledgments
        XCTAssertEqual(rejectedCalls, [])
        let untouched = try await store.inner.recover().processedThrough
        XCTAssertNil(untouched)

        try await items.markProcessed(through: itemB)
        let checkpoint = try await store.inner.recover().processedThrough
        XCTAssertEqual(checkpoint, position(1))
    }

    func testConsumerGenerationNeverWraps() async throws {
        let store = ProbeStore()
        try await store.addRecords(1 ... 1)
        let items = ItemDelivery(store: store, lastGeneration: .max - 1).items
        let last: SyncItem
        do {
            var consumer = items.makeAsyncIterator()
            last = try await XCTUnwrapAsync(await consumer.next())
        }
        XCTAssertEqual(last.stamp?.consumer, .max)

        var next = items.makeAsyncIterator()
        await assertThrowsSyncError(.consumerAlreadyActive) { _ = try await next.next() }
        try await items.markProcessed(through: last)
        let checkpoint = try await store.inner.recover().processedThrough
        XCTAssertEqual(checkpoint, position(1))
    }

    func testIteratorCopiesShareOneConsumer() async throws {
        let store = ProbeStore()
        try await store.addRecords(1 ... 2)
        let items = ItemDelivery(store: store).items
        var original = items.makeAsyncIterator()
        var copy = original
        let first = try await XCTUnwrapAsync(await original.next())
        let second = try await XCTUnwrapAsync(await copy.next())
        XCTAssertEqual(first.position, position(1))
        XCTAssertEqual(second.position, position(2))
        XCTAssertEqual(first.stamp, second.stamp)
        try await items.markProcessed(through: second)
    }

    func testLatestConsumersItemsStayAcknowledgeableAfterTheLoopEnds() async throws {
        let store = ProbeStore()
        try await store.addRecords(1 ... 3)
        let items = ItemDelivery(store: store).items
        var last: SyncItem?
        for try await item in items {
            last = item
            if item.position == position(2) { break }
        }
        try await items.markProcessed(through: try XCTUnwrap(last))
        let checkpoint = try await store.inner.recover().processedThrough
        XCTAssertEqual(checkpoint, position(2))
    }

    func testAcknowledgmentFailureKeepsProgress() async throws {
        let store = ProbeStore()
        try await store.addRecords(1 ... 2)
        let items = ItemDelivery(store: store).items
        var iterator = items.makeAsyncIterator()
        let first = try await XCTUnwrapAsync(await iterator.next())
        await store.failNextAcknowledgment()

        await assertThrowsSyncError(.persistenceFailed) { try await items.markProcessed(through: first) }
        let untouched = try await store.inner.recover().processedThrough
        XCTAssertNil(untouched)
        try await items.markProcessed(through: first)
        let checkpoint = try await store.inner.recover().processedThrough
        XCTAssertEqual(checkpoint, position(1))
    }

    func testOverlappingAcknowledgmentIsRejected() async throws {
        let store = ProbeStore()
        try await store.addRecords(1 ... 2)
        let items = ItemDelivery(store: store).items
        var iterator = items.makeAsyncIterator()
        let first = try await XCTUnwrapAsync(await iterator.next())
        let second = try await XCTUnwrapAsync(await iterator.next())

        await store.acknowledgeGate.close()
        let pending = Task { try await items.markProcessed(through: first) }
        await store.acknowledgeGate.arrived()
        await assertRejected(items, second)
        await store.acknowledgeGate.open()
        try await value(of: pending)

        let checkpoint = try await store.inner.recover().processedThrough
        XCTAssertEqual(checkpoint, position(1))
        let calls = await store.acknowledgments
        XCTAssertEqual(calls, [position(1)])
    }

    // MARK: - Consumers and cancellation

    func testSecondConsumerIsRejectedUntilTheFirstIsDropped() async throws {
        let store = ProbeStore()
        try await store.addRecords(1 ... 2)
        let delivery = ItemDelivery(store: store)
        let items = delivery.items
        let stale: SyncItem
        do {
            var first = items.makeAsyncIterator()
            stale = try await XCTUnwrapAsync(await first.next())
            var second = items.makeAsyncIterator()
            await assertThrowsSyncError(.consumerAlreadyActive) { _ = try await second.next() }
            let afterRejection = try await second.next()
            XCTAssertNil(afterRejection)
        }

        let replacement = Task { () throws -> [StorePosition?] in
            var iterator = items.makeAsyncIterator()
            var positions: [StorePosition?] = []
            for _ in 0 ..< 3 {
                positions.append(try await iterator.next()?.position)
            }
            return positions
        }
        try await store.addRecords(3 ... 3)
        await delivery.itemsCommitted()
        let positions = try await value(of: replacement)
        XCTAssertEqual(positions, [position(1), position(2), position(3)])
        await assertRejected(items, stale)
    }

    func testWaitingConsumerResumesAfterACommit() async throws {
        let store = ProbeStore()
        let delivery = ItemDelivery(store: store)
        let items = delivery.items
        await store.readGate.close()
        let waiting = Task {
            var iterator = items.makeAsyncIterator()
            return try await iterator.next()
        }
        await store.readGate.arrived()
        await store.readGate.open()

        try await store.addRecords(1 ... 1)
        await delivery.itemsCommitted()
        let item = try await value(of: waiting)
        XCTAssertEqual(item?.content, .record(wireRecord(1)))
    }

    func testCommitDuringAnEmptyReadIsNotLost() async throws {
        let store = ProbeStore()
        let delivery = ItemDelivery(store: store)
        let items = delivery.items
        await store.readGate.close()
        let waiting = Task {
            var iterator = items.makeAsyncIterator()
            return try await iterator.next()
        }
        await store.readGate.arrived()
        try await store.addRecords(1 ... 1)
        await delivery.itemsCommitted()
        await store.readGate.open()

        let item = try await value(of: waiting)
        XCTAssertEqual(item?.content, .record(wireRecord(1)))
        let reads = await store.readLimits.count
        XCTAssertEqual(reads, 2)
    }

    func testCancellingAWaitingConsumerReturnsNil() async throws {
        let store = ProbeStore()
        let delivery = ItemDelivery(store: store)
        let items = delivery.items
        let waiting = Task {
            var iterator = items.makeAsyncIterator()
            return try await iterator.next()
        }
        await delivery.consumerWaits()
        waiting.cancel()
        let result = try await value(of: waiting)
        XCTAssertNil(result)

        try await store.addRecords(1 ... 1)
        var next = items.makeAsyncIterator()
        let item = try await next.next()
        XCTAssertEqual(item?.content, .record(wireRecord(1)))
        let calls = await store.acknowledgments
        XCTAssertEqual(calls, [])
    }

    func testCancellationDuringAReadDeliversNothing() async throws {
        let store = ProbeStore()
        try await store.addRecords(1 ... 2)
        let items = ItemDelivery(store: store).items
        await store.readGate.close()
        let reading = Task {
            var iterator = items.makeAsyncIterator()
            return try await iterator.next()
        }
        await store.readGate.arrived()
        reading.cancel()
        var other = items.makeAsyncIterator()
        await assertThrowsSyncError(.consumerAlreadyActive) { _ = try await other.next() }
        await store.readGate.open()
        let result = try await value(of: reading)
        XCTAssertNil(result)

        var next = items.makeAsyncIterator()
        let item = try await next.next()
        XCTAssertEqual(item?.position, position(1))
        let calls = await store.acknowledgments
        XCTAssertEqual(calls, [])
    }

    func testCancellationDuringAcknowledgmentReportsTheStoreResult() async throws {
        let store = ProbeStore()
        try await store.addRecords(1 ... 2)
        let items = ItemDelivery(store: store).items
        var iterator = items.makeAsyncIterator()
        let first = try await XCTUnwrapAsync(await iterator.next())
        let second = try await XCTUnwrapAsync(await iterator.next())

        await store.acknowledgeGate.close()
        let acknowledging = Task { () throws -> Bool in
            try await items.markProcessed(through: first)
            do {
                try await items.markProcessed(through: second)
                return false
            } catch is CancellationError {
                return true
            }
        }
        await store.acknowledgeGate.arrived()
        acknowledging.cancel()
        await store.acknowledgeGate.open()
        let laterCallCancelled = try await value(of: acknowledging)
        XCTAssertEqual(laterCallCancelled, true)

        let checkpoint = try await store.inner.recover().processedThrough
        XCTAssertEqual(checkpoint, position(1))
        let calls = await store.acknowledgments
        XCTAssertEqual(calls, [position(1)])
    }

    func testCancelledTaskAcknowledgesNothing() async throws {
        let store = ProbeStore()
        try await store.addRecords(1 ... 1)
        let items = ItemDelivery(store: store).items
        var iterator = items.makeAsyncIterator()
        let first = try await XCTUnwrapAsync(await iterator.next())

        let start = Gate()
        await start.close()
        let acknowledging = Task { () throws -> Bool in
            await start.pass()
            do {
                try await items.markProcessed(through: first)
                return false
            } catch is CancellationError {
                return true
            }
        }
        await start.arrived()
        acknowledging.cancel()
        await start.open()
        let cancelled = try await value(of: acknowledging)
        XCTAssertEqual(cancelled, true)
        let calls = await store.acknowledgments
        XCTAssertEqual(calls, [])
    }

    func testAcknowledgmentFinishingDuringANewClaim() async throws {
        let store = ProbeStore()
        try await store.addRecords(1 ... 4)
        let items = ItemDelivery(store: store).items
        let second: SyncItem
        do {
            var consumerA = items.makeAsyncIterator()
            _ = try await consumerA.next()
            second = try await XCTUnwrapAsync(await consumerA.next())
        }

        await store.acknowledgeGate.close()
        let acknowledging = Task { try await items.markProcessed(through: second) }
        await store.acknowledgeGate.arrived()
        let consumingB = Task {
            var consumerB = items.makeAsyncIterator()
            return try await consumerB.next()
        }
        await store.acknowledgeGate.open()
        try await acknowledging.value

        let first = try await value(of: consumingB)
        XCTAssertEqual(first?.position, position(3))
        let starts = await store.readStarts
        XCTAssertEqual(starts, [nil, position(2)])
    }

    func testStoreReadFailureEndsTheConsumer() async throws {
        let store = ProbeStore()
        try await store.addRecords(1 ... 1)
        let items = ItemDelivery(store: store).items
        await store.failNextRead()
        var failed = items.makeAsyncIterator()
        await assertThrowsSyncError(.persistenceFailed) { _ = try await failed.next() }
        let afterFailure = try await failed.next()
        XCTAssertNil(afterFailure)

        var next = items.makeAsyncIterator()
        let item = try await next.next()
        XCTAssertEqual(item?.content, .record(wireRecord(1)))
    }

    // MARK: - Compaction and the device cursor

    func testCompactionBetweenReadsAndAcknowledgments() async throws {
        let directory = try makeTemporaryDirectory()
        let file = FileRecordStore(directory: directory)
        let memory = ProbeStore()
        for store in [file as RecordStore, memory] {
            _ = try await store.recover()
            for sequence: UInt32 in 1 ... 5 {
                _ = try await store.commit([.record(wireRecord(sequence))], deviceCursor: nil)
            }
            let items = ItemDelivery(store: store, batchSize: 2).items
            var iterator = items.makeAsyncIterator()
            var delivered: [UInt32] = []
            for _ in 0 ..< 5 {
                let item = try await XCTUnwrapAsync(await iterator.next())
                guard case let .record(record) = item.content else { return XCTFail("expected a record") }
                delivered.append(try XCTUnwrap(ReferenceWireFormat.sequence(of: record.id.recordID)))
                if delivered.count == 2 || delivered.count == 3 {
                    try await items.markProcessed(through: item)
                    try await store.compact()
                }
            }
            XCTAssertEqual(delivered, [1, 2, 3, 4, 5])
        }

        await file.simulateTermination()
        var reopened = ItemDelivery(store: FileRecordStore(directory: directory)).items.makeAsyncIterator()
        let next = try await reopened.next()
        XCTAssertEqual(next?.content, .record(wireRecord(4)))
    }

    func testAcknowledgmentNeverChangesTheDeviceCursor() async throws {
        let store = ProbeStore()
        _ = try await store.recover()
        _ = try await store.commit([.record(wireRecord(1))], deviceCursor: wireCursor(1))
        let items = ItemDelivery(store: store).items
        var iterator = items.makeAsyncIterator()
        let item = try await XCTUnwrapAsync(await iterator.next())
        try await items.markProcessed(through: item)
        let state = try await store.inner.recover()
        XCTAssertEqual(state.deviceCursor, wireCursor(1))
        XCTAssertEqual(state.processedThrough, position(1))
    }

    // MARK: - Helpers

    private func assertRejected(_ items: SyncItems, _ item: SyncItem, file: StaticString = #filePath, line: UInt = #line) async {
        await assertThrowsSyncError(.invalidProcessedItem, file: file, line: line) {
            try await items.markProcessed(through: item)
        }
    }

    private func assertThrowsSyncError(
        _ expected: SyncError,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () async throws -> Void
    ) async {
        do {
            try await body()
            XCTFail("expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? SyncError, expected, file: file, line: line)
        }
    }

    /// Awaits a task driven by gates. The timeout only bounds a hang: on time-out the test fails
    /// and the task is cancelled and abandoned.
    private func value<T: Sendable>(of task: Task<T, Error>, file: StaticString = #filePath, line: UInt = #line) async throws -> T {
        let finished = expectation(description: "task finished")
        let watcher = Task {
            defer { finished.fulfill() }
            return try await task.value
        }
        guard await XCTWaiter().fulfillment(of: [finished], timeout: 5) == .completed else {
            task.cancel()
            XCTFail("task did not finish", file: file, line: line)
            throw CancellationError()
        }
        return try await watcher.value
    }
}

private func XCTUnwrapAsync<T>(_ value: T?, file: StaticString = #filePath, line: UInt = #line) async throws -> T {
    try XCTUnwrap(value, file: file, line: line)
}

/// `InMemoryRecordStore` with recorded calls, injected failures, a gate that holds a read after the
/// store has answered it, and a gate that holds a checkpoint write before the store sees it.
private actor ProbeStore: RecordStore {
    let inner = InMemoryRecordStore()
    let readGate = Gate()
    let acknowledgeGate = Gate()
    private(set) var readLimits: [Int] = []
    private(set) var readStarts: [StorePosition?] = []
    private(set) var acknowledgments: [StorePosition] = []
    private var readFailure = false
    private var acknowledgmentFailure = false

    func add(_ contents: [SyncItem.Content]) async throws {
        _ = try await inner.recover()
        for content in contents {
            _ = try await inner.commit([content], deviceCursor: nil)
        }
    }

    func addRecords(_ sequences: ClosedRange<UInt32>) async throws {
        try await add(sequences.map { .record(wireRecord($0)) })
    }

    func failNextRead() {
        readFailure = true
    }

    func failNextAcknowledgment() {
        acknowledgmentFailure = true
    }

    func recover() async throws -> StoreState {
        try await inner.recover()
    }

    func commit(_ contents: [SyncItem.Content], deviceCursor: Data?) async throws -> CommitReceipt {
        try await inner.commit(contents, deviceCursor: deviceCursor)
    }

    func entries(after position: StorePosition?, limit: Int) async throws -> [SyncItem] {
        readLimits.append(limit)
        readStarts.append(position)
        if readFailure {
            readFailure = false
            throw StoreError.unavailable
        }
        let items = try await inner.entries(after: position, limit: limit)
        await readGate.pass()
        return items
    }

    func markProcessed(through position: StorePosition) async throws {
        acknowledgments.append(position)
        await acknowledgeGate.pass()
        if acknowledgmentFailure {
            acknowledgmentFailure = false
            throw StoreError.io(errno: 5)
        }
        try await inner.markProcessed(through: position)
    }

    func compact() async throws {
        try await inner.compact()
    }
}

/// After `close()`, holds the first caller of `pass()` until `open()`; later callers pass straight through.
/// `arrived()` returns once that caller is held.
private actor Gate {
    private var closed = false
    private var held: CheckedContinuation<Void, Never>?
    private var arrival: CheckedContinuation<Void, Never>?

    func close() {
        closed = true
    }

    func open() {
        held?.resume()
        held = nil
    }

    func pass() async {
        guard closed else { return }
        closed = false
        await withCheckedContinuation { continuation in
            held = continuation
            arrival?.resume()
            arrival = nil
        }
    }

    func arrived() async {
        guard held == nil else { return }
        await withCheckedContinuation { arrival = $0 }
    }
}
