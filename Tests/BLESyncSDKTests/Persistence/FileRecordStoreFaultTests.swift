//
//  FileRecordStoreFaultTests.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

import XCTest
@testable import BLESyncSDK

/// Each test prepares a log with records 1-2 using an unhooked store, then reopens it with scripted faults.
/// Recovery of a clean log uses open 1, read 1, sync 1 and syncDirectory 1; later calls start at 2.
final class FileRecordStoreFaultTests: XCTestCase {
    private let cursor = Data([0xC1])

    private func preparedDirectory() async throws -> URL {
        let directory = try makeTemporaryDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let store = FileRecordStore(directory: directory)
        _ = try await store.recover()
        _ = try await store.commit([.record(makeRecord(1)), .record(makeRecord(2))], deviceCursor: nil)
        return directory
    }

    private func reopenedContents(
        _ directory: URL,
        after previous: FileRecordStore
    ) async throws -> (state: StoreState, records: [SyncItem.Content]) {
        await previous.simulateTermination()
        let store = FileRecordStore(directory: directory)
        let state = try await store.recover()
        return (state, try await store.entries(after: nil, limit: 100).map(\.content))
    }

    func testShortWritesAreCompleted() async throws {
        let directory = try await preparedDirectory()
        let plan = FaultPlan()
        plan.inject(.shortWrite(bytesWritten: 3), on: .write, call: 1)
        plan.inject(.shortWrite(bytesWritten: 1), on: .write, call: 2)
        let store = FileRecordStore(directory: directory, faultHook: plan.hook)
        _ = try await store.recover()

        let receipt = try await store.commit([.record(makeRecord(3))], deviceCursor: cursor)
        XCTAssertEqual(receipt.lastPosition, position(3))
        let reopened = try await reopenedContents(directory, after: store)
        XCTAssertEqual(reopened.state.deviceCursor, cursor)
        XCTAssertEqual(reopened.records.last, .record(makeRecord(3)))
    }

    func testInterruptedWritesAreRetried() async throws {
        let directory = try await preparedDirectory()
        let plan = FaultPlan()
        plan.inject(.partialWrite(bytesWritten: 5, errno: EINTR), on: .write, call: 1)
        plan.inject(.fail(errno: EINTR), on: .write, call: 2)
        let store = FileRecordStore(directory: directory, faultHook: plan.hook)
        _ = try await store.recover()

        _ = try await store.commit([.record(makeRecord(3))], deviceCursor: nil)
        let actual = try await reopenedContents(directory, after: store).records.count
        XCTAssertEqual(actual, 3)
    }

    func testFailedWriteIsRolledBackAndStoreStaysUsable() async throws {
        let directory = try await preparedDirectory()
        let sizeBefore = try logBytes(in: directory).count
        let plan = FaultPlan()
        plan.inject(.partialWrite(bytesWritten: 10, errno: ENOSPC), on: .write, call: 1)
        let store = FileRecordStore(directory: directory, faultHook: plan.hook)
        _ = try await store.recover()

        await assertThrows(.io(errno: ENOSPC)) { _ = try await store.commit([.record(makeRecord(3))], deviceCursor: self.cursor) }
        XCTAssertEqual(try logBytes(in: directory).count, sizeBefore)
        let actual = try await store.recover().deviceCursor
        XCTAssertNil(actual)

        let receipt = try await store.commit([.record(makeRecord(3))], deviceCursor: cursor)
        XCTAssertEqual(receipt.lastPosition, position(3))
        let reopened = try await reopenedContents(directory, after: store)
        XCTAssertEqual(reopened.state.nextPosition, position(4))
        XCTAssertEqual(reopened.state.deviceCursor, cursor)
    }

    func testRollbackFailureMakesStoreUnavailable() async throws {
        let directory = try await preparedDirectory()
        let plan = FaultPlan()
        plan.inject(.partialWrite(bytesWritten: 10, errno: EIO), on: .write, call: 1)
        plan.inject(.fail(errno: EIO), on: .truncate, call: 1)
        let store = FileRecordStore(directory: directory, faultHook: plan.hook)
        _ = try await store.recover()

        await assertThrows(.io(errno: EIO)) { _ = try await store.commit([.record(makeRecord(3))], deviceCursor: nil) }
        await assertThrows(.unavailable) { _ = try await store.recover() }
        await assertThrows(.unavailable) { _ = try await store.commit([.record(makeRecord(4))], deviceCursor: nil) }
        await assertThrows(.unavailable) { _ = try await store.entries(after: nil, limit: 1) }
        await assertThrows(.unavailable) { try await store.markProcessed(through: position(1)) }

        let reopened = try await reopenedContents(directory, after: store)
        XCTAssertEqual(reopened.state.nextPosition, position(3))
    }

    func testSyncFailureMakesStoreUnavailableAndBatchMayReappear() async throws {
        let directory = try await preparedDirectory()
        let plan = FaultPlan()
        plan.inject(.fail(errno: EIO), on: .sync, call: 2)
        let store = FileRecordStore(directory: directory, faultHook: plan.hook)
        _ = try await store.recover()

        await assertThrows(.io(errno: EIO)) { _ = try await store.commit([.record(makeRecord(3))], deviceCursor: self.cursor) }
        await assertThrows(.unavailable) { _ = try await store.commit([.record(makeRecord(3))], deviceCursor: self.cursor) }

        let reopened = try await reopenedContents(directory, after: store)
        XCTAssertEqual(reopened.state.deviceCursor, cursor)
        XCTAssertEqual(reopened.records.last, .record(makeRecord(3)))
    }

    func testOpenFailureCanBeRetried() async throws {
        let directory = try await preparedDirectory()
        let plan = FaultPlan()
        plan.inject(.fail(errno: EMFILE), on: .open, call: 1)
        let store = FileRecordStore(directory: directory, faultHook: plan.hook)

        await assertThrows(.io(errno: EMFILE)) { _ = try await store.recover() }
        let actual = try await store.recover().nextPosition
        XCTAssertEqual(actual, position(3))
    }

    func testRecoverySyncFailuresCanBeRetried() async throws {
        let directory = try await preparedDirectory()
        let plan = FaultPlan()
        plan.inject(.fail(errno: EIO), on: .sync, call: 1)
        plan.inject(.fail(errno: EIO), on: .syncDirectory, call: 1)
        let store = FileRecordStore(directory: directory, faultHook: plan.hook)

        await assertThrows(.io(errno: EIO)) { _ = try await store.recover() }
        await assertThrows(.notRecovered) { _ = try await store.entries(after: nil, limit: 1) }
        await assertThrows(.io(errno: EIO)) { _ = try await store.recover() }
        let actual = try await store.recover().nextPosition
        XCTAssertEqual(actual, position(3))
    }

    func testRecoveryTruncateFailureCanBeRetried() async throws {
        let directory = try await preparedDirectory()
        try writeLog(try logBytes(in: directory) + [0xE5, 0xB1, 0x01], in: directory)
        let plan = FaultPlan()
        plan.inject(.fail(errno: EIO), on: .truncate, call: 1)
        let store = FileRecordStore(directory: directory, faultHook: plan.hook)

        await assertThrows(.io(errno: EIO)) { _ = try await store.recover() }
        let actual = try await store.recover().nextPosition
        XCTAssertEqual(actual, position(3))
    }

    func testReadFailureKeepsStoreUsable() async throws {
        let directory = try await preparedDirectory()
        let plan = FaultPlan()
        plan.inject(.fail(errno: EIO), on: .read, call: 2)
        let store = FileRecordStore(directory: directory, faultHook: plan.hook)
        _ = try await store.recover()

        await assertThrows(.io(errno: EIO)) { _ = try await store.entries(after: nil, limit: 5) }
        await assertThrows(.invalidProcessedPosition) { try await store.markProcessed(through: position(1)) }
        let actual = try await store.entries(after: nil, limit: 5).map(\.position)
        XCTAssertEqual(actual, [position(1), position(2)])
    }

    func testFailedCheckpointWriteIsRolledBack() async throws {
        let directory = try await preparedDirectory()
        let sizeBefore = try logBytes(in: directory).count
        let plan = FaultPlan()
        plan.inject(.partialWrite(bytesWritten: 4, errno: ENOSPC), on: .write, call: 1)
        let store = FileRecordStore(directory: directory, faultHook: plan.hook)
        _ = try await store.recover()
        _ = try await store.entries(after: nil, limit: 5)

        await assertThrows(.io(errno: ENOSPC)) { try await store.markProcessed(through: position(2)) }
        XCTAssertEqual(try logBytes(in: directory).count, sizeBefore)
        let actual1 = try await store.recover().processedThrough
        XCTAssertNil(actual1)

        try await store.markProcessed(through: position(2))
        let actual2 = try await reopenedContents(directory, after: store).state.processedThrough
        XCTAssertEqual(actual2, position(2))
    }
}
