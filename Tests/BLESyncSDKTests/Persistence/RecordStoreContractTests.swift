//
//  RecordStoreContractTests.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

import XCTest
@testable import BLESyncSDK

typealias StoreOpener = @Sendable (_ previous: (any RecordStore)?) async -> any RecordStore

/// Behaviour every `RecordStore` must share. Runs once per subclass; the base suite is skipped.
class RecordStoreContractTests: XCTestCase {
    override class var defaultTestSuite: XCTestSuite {
        self == RecordStoreContractTests.self ? XCTestSuite(name: "RecordStoreContractTests") : super.defaultTestSuite
    }

    func makeOpener() throws -> StoreOpener {
        preconditionFailure("Subclasses provide the store")
    }

    private let cursorA = Data([0xA1])
    private let cursorB = Data([0xB2])

    func testCallsBeforeRecoverThrow() async throws {
        let store = try await makeOpener()(nil)
        await assertThrows(.notRecovered) { _ = try await store.commit([.record(makeRecord(1))], deviceCursor: nil) }
        await assertThrows(.notRecovered) { _ = try await store.entries(after: nil, limit: 1) }
        await assertThrows(.notRecovered) { try await store.markProcessed(through: position(1)) }
    }

    func testFreshStoreIsEmpty() async throws {
        let store = try await makeOpener()(nil)
        let state = try await store.recover()
        XCTAssertEqual(state, StoreState(deviceCursor: nil, processedThrough: nil, nextPosition: position(1), pendingCount: 0))
        let actual = try await store.entries(after: nil, limit: 10)
        XCTAssertEqual(actual, [])
    }

    func testCommitSurvivesReopen() async throws {
        let open = try makeOpener()
        let store = await open(nil)
        _ = try await store.recover()
        let contents: [SyncItem.Content] = [
            .record(makeRecord(1)),
            .record(makeRecord(2, payload: [])),
            .recordsLost(DataLossReport(lastRecordBeforeLoss: makeRecord(2).id)),
        ]
        let receipt = try await store.commit(contents, deviceCursor: cursorA)
        XCTAssertEqual(receipt, CommitReceipt(deviceCursor: cursorA, lastPosition: position(3), pendingCount: 3, duplicatesSkipped: 0))

        let reopened = await open(store)
        let state = try await reopened.recover()
        XCTAssertEqual(state, StoreState(deviceCursor: cursorA, processedThrough: nil, nextPosition: position(4), pendingCount: 3))
        let items = try await reopened.entries(after: nil, limit: 10)
        XCTAssertEqual(items.map(\.content), contents)
        XCTAssertEqual(items.map(\.position), [position(1), position(2), position(3)])
    }

    func testDuplicateRecordsAreSkipped() async throws {
        let open = try makeOpener()
        let store = await open(nil)
        _ = try await store.recover()
        _ = try await store.commit([.record(makeRecord(1))], deviceCursor: nil)

        let receipt = try await store.commit([.record(makeRecord(1)), .record(makeRecord(2)), .record(makeRecord(2))], deviceCursor: nil)
        XCTAssertEqual(receipt.duplicatesSkipped, 2)
        XCTAssertEqual(receipt.lastPosition, position(2))

        let reopened = await open(store)
        _ = try await reopened.recover()
        let replay = try await reopened.commit([.record(makeRecord(1)), .record(makeRecord(2))], deviceCursor: nil)
        XCTAssertEqual(replay, CommitReceipt(deviceCursor: nil, lastPosition: nil, pendingCount: 2, duplicatesSkipped: 2))
        let actual = try await reopened.recover().nextPosition
        XCTAssertEqual(actual, position(3))
    }

    func testRecordsWithSameRecordIDInDifferentBootsAreDistinct() async throws {
        let store = try await makeOpener()(nil)
        _ = try await store.recover()
        let receipt = try await store.commit([.record(makeRecord(1, boot: 1)), .record(makeRecord(1, boot: 2))], deviceCursor: nil)
        XCTAssertEqual(receipt.duplicatesSkipped, 0)
        XCTAssertEqual(receipt.lastPosition, position(2))
    }

    func testNilCursorKeepsPreviousCursor() async throws {
        let open = try makeOpener()
        let store = await open(nil)
        _ = try await store.recover()
        _ = try await store.commit([.record(makeRecord(1))], deviceCursor: cursorA)
        let receipt = try await store.commit([.record(makeRecord(2))], deviceCursor: nil)
        XCTAssertEqual(receipt.deviceCursor, cursorA)

        let reopened = await open(store)
        let actual = try await reopened.recover().deviceCursor
        XCTAssertEqual(actual, cursorA)
    }

    func testEmptyBatchWithCursorUpdatesOnlyTheCursor() async throws {
        let open = try makeOpener()
        let store = await open(nil)
        _ = try await store.recover()
        _ = try await store.commit([.record(makeRecord(1))], deviceCursor: cursorA)
        let receipt = try await store.commit([], deviceCursor: cursorB)
        XCTAssertEqual(receipt, CommitReceipt(deviceCursor: cursorB, lastPosition: nil, pendingCount: 1, duplicatesSkipped: 0))

        let reopened = await open(store)
        let state = try await reopened.recover()
        XCTAssertEqual(state, StoreState(deviceCursor: cursorB, processedThrough: nil, nextPosition: position(2), pendingCount: 1))
    }

    func testEmptyBatchWithoutCursorChangesNothing() async throws {
        let open = try makeOpener()
        let store = await open(nil)
        _ = try await store.recover()
        _ = try await store.commit([.record(makeRecord(1))], deviceCursor: cursorA)
        let receipt = try await store.commit([], deviceCursor: nil)
        XCTAssertEqual(receipt, CommitReceipt(deviceCursor: cursorA, lastPosition: nil, pendingCount: 1, duplicatesSkipped: 0))

        let reopened = await open(store)
        let actual = try await reopened.recover().nextPosition
        XCTAssertEqual(actual, position(2))
    }

    func testReadsAreBoundedAndOrdered() async throws {
        let store = try await makeOpener()(nil)
        _ = try await store.recover()
        _ = try await store.commit((1 ... 5).map { .record(makeRecord($0)) }, deviceCursor: nil)

        let firstPage = try await store.entries(after: nil, limit: 2).map(\.position)
        XCTAssertEqual(firstPage, [position(1), position(2)])
        let secondPage = try await store.entries(after: position(2), limit: 2).map(\.position)
        XCTAssertEqual(secondPage, [position(3), position(4)])
        let lastPage = try await store.entries(after: position(4), limit: 10).map(\.position)
        XCTAssertEqual(lastPage, [position(5)])
        let pastEnd = try await store.entries(after: position(5), limit: 10)
        XCTAssertEqual(pastEnd, [])
        let reread = try await store.entries(after: nil, limit: 1).map(\.position)
        XCTAssertEqual(reread, [position(1)])
    }

    func testReadValidation() async throws {
        let store = try await makeOpener()(nil)
        _ = try await store.recover()
        _ = try await store.commit((1 ... 3).map { .record(makeRecord($0)) }, deviceCursor: nil)

        await assertThrows(.invalidReadRequest) { _ = try await store.entries(after: nil, limit: 0) }
        await assertThrows(.invalidReadRequest) { _ = try await store.entries(after: position(1), limit: 1) }

        _ = try await store.entries(after: nil, limit: 2)
        try await store.markProcessed(through: position(2))
        await assertThrows(.invalidReadRequest) { _ = try await store.entries(after: position(1), limit: 1) }
        let actual = try await store.entries(after: nil, limit: 5).map(\.position)
        XCTAssertEqual(actual, [position(3)])
    }

    func testCheckpointRules() async throws {
        let open = try makeOpener()
        let store = await open(nil)
        _ = try await store.recover()
        _ = try await store.commit((1 ... 3).map { .record(makeRecord($0)) }, deviceCursor: nil)

        await assertThrows(.invalidProcessedPosition) { try await store.markProcessed(through: position(1)) }
        _ = try await store.entries(after: nil, limit: 2)
        await assertThrows(.invalidProcessedPosition) { try await store.markProcessed(through: position(3)) }
        try await store.markProcessed(through: position(2))
        try await store.markProcessed(through: position(1))
        let actual1 = try await store.recover().processedThrough
        XCTAssertEqual(actual1, position(2))

        let reopened = await open(store)
        let state = try await reopened.recover()
        XCTAssertEqual(state, StoreState(deviceCursor: nil, processedThrough: position(2), nextPosition: position(4), pendingCount: 1))
        let actual2 = try await reopened.entries(after: nil, limit: 5).map(\.position)
        XCTAssertEqual(actual2, [position(3)])
    }

    func testUnprocessedItemsAreRedeliveredAfterReopen() async throws {
        let open = try makeOpener()
        let store = await open(nil)
        _ = try await store.recover()
        _ = try await store.commit((1 ... 2).map { .record(makeRecord($0)) }, deviceCursor: nil)
        _ = try await store.entries(after: nil, limit: 5)

        let reopened = await open(store)
        _ = try await reopened.recover()
        await assertThrows(.invalidProcessedPosition) { try await reopened.markProcessed(through: position(1)) }
        let actual = try await reopened.entries(after: nil, limit: 5).map(\.position)
        XCTAssertEqual(actual, [position(1), position(2)])
    }

    func testCompactBeforeRecoverThrows() async throws {
        let store = try await makeOpener()(nil)
        await assertThrows(.notRecovered) { try await store.compact() }
    }

    func testCompactingEmptyStore() async throws {
        let open = try makeOpener()
        let store = await open(nil)
        _ = try await store.recover()
        try await store.compact()
        let receipt = try await store.commit([.record(makeRecord(1))], deviceCursor: nil)
        XCTAssertEqual(receipt.lastPosition, position(1))

        let reopened = await open(store)
        let state = try await reopened.recover()
        XCTAssertEqual(state, StoreState(deviceCursor: nil, processedThrough: nil, nextPosition: position(2), pendingCount: 1))
    }

    func testCompactionWithNothingProcessedKeepsEverything() async throws {
        let open = try makeOpener()
        let store = await open(nil)
        _ = try await store.recover()
        let contents: [SyncItem.Content] = (1 ... 3).map { .record(makeRecord($0)) }
        _ = try await store.commit(contents, deviceCursor: cursorA)
        try await store.compact()

        let reopened = await open(store)
        let state = try await reopened.recover()
        XCTAssertEqual(state, StoreState(deviceCursor: cursorA, processedThrough: nil, nextPosition: position(4), pendingCount: 3))
        let items = try await reopened.entries(after: nil, limit: 10)
        XCTAssertEqual(items.map(\.content), contents)
        XCTAssertEqual(items.map(\.position), [position(1), position(2), position(3)])
    }

    func testCompactionAfterPartialProcessingPreservesState() async throws {
        let open = try makeOpener()
        let store = await open(nil)
        _ = try await store.recover()
        let lost = SyncItem.Content.recordsLost(DataLossReport(lastRecordBeforeLoss: makeRecord(2).id))
        _ = try await store.commit([.record(makeRecord(1)), .record(makeRecord(2)), lost, .record(makeRecord(4))], deviceCursor: cursorA)
        _ = try await store.entries(after: nil, limit: 2)
        try await store.markProcessed(through: position(2))
        _ = try await store.commit([], deviceCursor: cursorB)
        try await store.compact()

        let expected = StoreState(deviceCursor: cursorB, processedThrough: position(2), nextPosition: position(5), pendingCount: 2)
        let state = try await store.recover()
        XCTAssertEqual(state, expected)
        let items = try await store.entries(after: nil, limit: 10)
        XCTAssertEqual(items.map(\.content), [lost, .record(makeRecord(4))])
        XCTAssertEqual(items.map(\.position), [position(3), position(4)])

        let receipt = try await store.commit([.record(makeRecord(4)), .record(makeRecord(5))], deviceCursor: nil)
        XCTAssertEqual(receipt.duplicatesSkipped, 1)
        XCTAssertEqual(receipt.lastPosition, position(5))

        let reopened = await open(store)
        let reopenedState = try await reopened.recover()
        XCTAssertEqual(reopenedState, StoreState(deviceCursor: cursorB, processedThrough: position(2), nextPosition: position(6), pendingCount: 3))
        let reopenedItems = try await reopened.entries(after: nil, limit: 10)
        XCTAssertEqual(reopenedItems.map(\.position), [position(3), position(4), position(5)])
    }

    func testCompactionWhenEverythingIsProcessed() async throws {
        let open = try makeOpener()
        let store = await open(nil)
        _ = try await store.recover()
        _ = try await store.commit((1 ... 2).map { .record(makeRecord($0)) }, deviceCursor: nil)
        _ = try await store.entries(after: nil, limit: 2)
        try await store.markProcessed(through: position(2))
        _ = try await store.commit([], deviceCursor: cursorA)
        try await store.compact()

        let items = try await store.entries(after: nil, limit: 10)
        XCTAssertEqual(items, [])
        let receipt = try await store.commit([.record(makeRecord(3))], deviceCursor: nil)
        XCTAssertEqual(receipt.lastPosition, position(3))

        let reopened = await open(store)
        let state = try await reopened.recover()
        XCTAssertEqual(state, StoreState(deviceCursor: cursorA, processedThrough: position(2), nextPosition: position(4), pendingCount: 1))
        let reopenedItems = try await reopened.entries(after: nil, limit: 10)
        XCTAssertEqual(reopenedItems.map(\.position), [position(3)])
    }

    func testRepeatedCompaction() async throws {
        let open = try makeOpener()
        let store = await open(nil)
        _ = try await store.recover()
        _ = try await store.commit((1 ... 3).map { .record(makeRecord($0)) }, deviceCursor: cursorA)
        try await store.compact()
        try await store.compact()
        _ = try await store.entries(after: nil, limit: 1)
        try await store.markProcessed(through: position(1))
        _ = try await store.commit([.record(makeRecord(4))], deviceCursor: nil)
        try await store.compact()
        try await store.compact()

        let reopened = await open(store)
        let state = try await reopened.recover()
        XCTAssertEqual(state, StoreState(deviceCursor: cursorA, processedThrough: position(1), nextPosition: position(5), pendingCount: 3))
        let items = try await reopened.entries(after: nil, limit: 10)
        XCTAssertEqual(items.map(\.position), [position(2), position(3), position(4)])
    }
}

final class FileRecordStoreContractTests: RecordStoreContractTests {
    override func makeOpener() throws -> StoreOpener {
        let directory = try makeTemporaryDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return { previous in
            await (previous as? FileRecordStore)?.simulateTermination()
            return FileRecordStore(directory: directory)
        }
    }
}

final class InMemoryRecordStoreContractTests: RecordStoreContractTests {
    override func makeOpener() throws -> StoreOpener {
        { previous in
            if let previous = previous as? InMemoryRecordStore {
                return await previous.reopened()
            }
            return InMemoryRecordStore()
        }
    }

    func testPositionOverflowIsReported() async throws {
        let store = InMemoryRecordStore(initialNextPosition: UInt64.max)
        _ = try await store.recover()
        await assertThrows(.positionOverflow) { _ = try await store.commit([.record(makeRecord(1))], deviceCursor: nil) }
        let receipt = try await store.commit([], deviceCursor: Data([1]))
        XCTAssertEqual(receipt.deviceCursor, Data([1]))
        let actual = try await store.recover().nextPosition
        XCTAssertEqual(actual, position(UInt64.max))
    }
}
