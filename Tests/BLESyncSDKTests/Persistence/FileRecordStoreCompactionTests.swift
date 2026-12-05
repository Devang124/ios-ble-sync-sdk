//
//  FileRecordStoreCompactionTests.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

import XCTest
@testable import BLESyncSDK

/// Crash tests build the on-disk layout a crash would leave, then recover with a new store instance.
/// A hooked store recovering a prepared log uses open 1, read 1, sync 1, syncDirectory 1 and remove 1;
/// compacting it then uses reads 2-3, open 2, write 1, sync 2, rename 1, syncDirectory 2 and, on failure, remove 2.
final class FileRecordStoreCompactionTests: XCTestCase {
    private let cursorA = Data([0xA1])
    private let cursorB = Data([0xB2])
    private let maxBody = LogFormat.defaultMaxBodyLength

    /// State of the prepared log: records 1-3, durable checkpoint 2, cursor B.
    private var preparedState: StoreState {
        StoreState(deviceCursor: cursorB, processedThrough: position(2), nextPosition: position(4), pendingCount: 1)
    }

    private func directory() throws -> URL {
        let directory = try makeTemporaryDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func preparedDirectory() async throws -> URL {
        let directory = try directory()
        let store = FileRecordStore(directory: directory)
        _ = try await store.recover()
        _ = try await store.commit((1 ... 3).map { .record(makeRecord($0)) }, deviceCursor: cursorA)
        _ = try await store.entries(after: nil, limit: 3)
        try await store.markProcessed(through: position(2))
        _ = try await store.commit([], deviceCursor: cursorB)
        return directory
    }

    /// The prepared log before and after compaction.
    private func preparedLogs() async throws -> (original: [UInt8], compacted: [UInt8]) {
        let directory = try await preparedDirectory()
        let original = try logBytes(in: directory)
        let store = FileRecordStore(directory: directory)
        _ = try await store.recover()
        try await store.compact()
        return (original, try logBytes(in: directory))
    }

    private func writeTemporaryLog(_ bytes: [UInt8], in directory: URL) throws {
        try Data(bytes).write(to: directory.appendingPathComponent(FileRecordStore.temporaryFileName))
    }

    private func temporaryLogBytes(in directory: URL) throws -> [UInt8] {
        try [UInt8](Data(contentsOf: directory.appendingPathComponent(FileRecordStore.temporaryFileName)))
    }

    private func encode(_ entries: [LogFormat.Entry]) throws -> [UInt8] {
        try entries.reduce(LogFormat.fileHeader) { $0 + (try LogFormat.encode($1, maxBodyLength: maxBody)) }
    }

    private func assertCorrupted(_ bytes: [UInt8], file: StaticString = #filePath, line: UInt = #line) async throws {
        let directory = try directory()
        try writeLog(bytes, in: directory)
        let store = FileRecordStore(directory: directory)
        await assertThrows(.corrupted, file: file, line: line) { _ = try await store.recover() }
        XCTAssertEqual(try logBytes(in: directory), bytes, file: file, line: line)
    }

    // MARK: - Compaction

    func testCompactionDropsOnlyDurablyProcessedEntries() async throws {
        let directory = try directory()
        let store = FileRecordStore(directory: directory)
        _ = try await store.recover()
        _ = try await store.commit((1 ... 3).map { .record(makeRecord($0)) }, deviceCursor: cursorA)
        _ = try await store.entries(after: nil, limit: 3)
        try await store.markProcessed(through: position(2))
        let durableBefore = await store.durableProcessedThrough
        XCTAssertNil(durableBefore)

        try await store.compact()
        XCTAssertEqual(try logEntries(logBytes(in: directory)), [
            .snapshot(nextPosition: position(4), processedThrough: nil, deviceCursor: cursorA),
            .record(makeRecord(1), position: position(1)),
            .record(makeRecord(2), position: position(2)),
            .record(makeRecord(3), position: position(3)),
            .commit(deviceCursor: nil),
            .checkpoint(processedThrough: position(2)),
        ])
        let durableAfter = await store.durableProcessedThrough
        XCTAssertEqual(durableAfter, position(2))

        try await store.compact()
        XCTAssertEqual(try logEntries(logBytes(in: directory)), [
            .snapshot(nextPosition: position(4), processedThrough: position(2), deviceCursor: cursorA),
            .record(makeRecord(3), position: position(3)),
            .commit(deviceCursor: nil),
        ])
        XCTAssertFalse(temporaryLogExists(in: directory))
    }

    func testRecoveryWithCarriedCheckpointKeepsRetainedRecordsForDuplicates() async throws {
        let directory = try directory()
        let store = FileRecordStore(directory: directory)
        _ = try await store.recover()
        _ = try await store.commit((1 ... 3).map { .record(makeRecord($0)) }, deviceCursor: nil)
        _ = try await store.entries(after: nil, limit: 3)
        try await store.markProcessed(through: position(2))
        try await store.compact()

        await store.simulateTermination()
        let reopened = FileRecordStore(directory: directory)
        let state = try await reopened.recover()
        XCTAssertEqual(state, StoreState(deviceCursor: nil, processedThrough: position(2), nextPosition: position(4), pendingCount: 1))
        let durable = await reopened.durableProcessedThrough
        XCTAssertEqual(durable, position(2))
        let items = try await reopened.entries(after: nil, limit: 10)
        XCTAssertEqual(items.map(\.position), [position(3)])
        let receipt = try await reopened.commit([.record(makeRecord(1)), .record(makeRecord(2))], deviceCursor: nil)
        XCTAssertEqual(receipt.duplicatesSkipped, 2)
    }

    func testDuplicateDetectionCoversOnlyRetainedRecords() async throws {
        let directory = try await preparedDirectory()
        let store = FileRecordStore(directory: directory)
        _ = try await store.recover()
        try await store.compact()
        let receipt = try await store.commit([.record(makeRecord(1)), .record(makeRecord(3))], deviceCursor: nil)
        XCTAssertEqual(receipt.duplicatesSkipped, 1)
        XCTAssertEqual(receipt.lastPosition, position(4))
    }

    func testCompactionBoundsLogSize() async throws {
        let directory = try directory()
        let store = FileRecordStore(directory: directory)
        _ = try await store.recover()
        _ = try await store.commit((1 ... 50).map { .record(makeRecord($0, payload: [UInt8](repeating: 7, count: 64))) }, deviceCursor: nil)
        _ = try await store.entries(after: nil, limit: 50)
        try await store.markProcessed(through: position(50))
        try await store.compact()
        try await store.compact()

        let expected = try encode([
            .snapshot(nextPosition: position(51), processedThrough: position(50), deviceCursor: nil),
            .commit(deviceCursor: nil),
        ])
        XCTAssertEqual(try logBytes(in: directory), expected)
    }

    // MARK: - Crash layouts

    func testPartialTemporaryFileIsDiscarded() async throws {
        let (original, compacted) = try await preparedLogs()
        for length in [0, 5, LogFormat.fileHeader.count + 3, compacted.count / 2, compacted.count - 1] {
            let directory = try directory()
            try writeLog(original, in: directory)
            try writeTemporaryLog(Array(compacted.prefix(length)), in: directory)
            let state = try await FileRecordStore(directory: directory).recover()
            XCTAssertEqual(state, preparedState)
            XCTAssertEqual(try logBytes(in: directory), original)
            XCTAssertFalse(temporaryLogExists(in: directory))
        }
    }

    func testCompleteTemporaryFileIsNeverPromoted() async throws {
        let (original, compacted) = try await preparedLogs()
        let directory = try directory()
        try writeLog(original, in: directory)
        try writeTemporaryLog(compacted, in: directory)
        let store = FileRecordStore(directory: directory)
        let state = try await store.recover()
        XCTAssertEqual(state, preparedState)
        XCTAssertEqual(try logBytes(in: directory), original)
        XCTAssertFalse(temporaryLogExists(in: directory))
        let items = try await store.entries(after: nil, limit: 10)
        XCTAssertEqual(items.map(\.position), [position(3)])
    }

    func testCrashAfterRenameRecoversCompactedLog() async throws {
        let (_, compacted) = try await preparedLogs()
        let directory = try directory()
        try writeLog(compacted, in: directory)
        let store = FileRecordStore(directory: directory)
        let state = try await store.recover()
        XCTAssertEqual(state, preparedState)
        XCTAssertEqual(try logBytes(in: directory), compacted)
        let items = try await store.entries(after: nil, limit: 10)
        XCTAssertEqual(items.map(\.content), [.record(makeRecord(3))])
    }

    func testTemporaryFileWithoutLogIsCorruption() async throws {
        let (_, compacted) = try await preparedLogs()
        let directory = try directory()
        try writeTemporaryLog(compacted, in: directory)
        let store = FileRecordStore(directory: directory)
        await assertThrows(.corrupted) { _ = try await store.recover() }
        XCTAssertEqual(try temporaryLogBytes(in: directory), compacted)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(FileRecordStore.fileName).path))
    }

    func testCorruptedLogKeepsTemporaryFile() async throws {
        let (original, compacted) = try await preparedLogs()
        let directory = try directory()
        var damaged = original
        damaged[LogFormat.fileHeader.count + LogFormat.frameHeaderLength] ^= 0x01
        try writeLog(damaged, in: directory)
        try writeTemporaryLog(compacted, in: directory)
        await assertThrows(.corrupted) { _ = try await FileRecordStore(directory: directory).recover() }
        XCTAssertEqual(try logBytes(in: directory), damaged)
        XCTAssertEqual(try temporaryLogBytes(in: directory), compacted)
    }

    // MARK: - Snapshot validation

    func testTruncatedCompactedLogIsNeverSilentlyEmptied() async throws {
        let (_, compacted) = try await preparedLogs()
        for cut in (LogFormat.fileHeader.count + 1) ..< compacted.count {
            try await assertCorrupted(Array(compacted.prefix(cut)))
        }

        let directory = try directory()
        try writeLog(LogFormat.fileHeader, in: directory)
        let state = try await FileRecordStore(directory: directory).recover()
        XCTAssertEqual(state, StoreState(deviceCursor: nil, processedThrough: nil, nextPosition: position(1), pendingCount: 0))
        XCTAssertEqual(try logBytes(in: directory), LogFormat.fileHeader)
    }

    func testPartialSnapshotPrefixesAfterHeaderAreCorruption() async throws {
        try await assertCorrupted(LogFormat.fileHeader + [0xE5])
        try await assertCorrupted(LogFormat.fileHeader + [0xE5, 0xB1])
        try await assertCorrupted(LogFormat.fileHeader + [0xE5, 0xB1, 0x05])
    }

    func testIncompleteRecordTailsAreStillTruncated() async throws {
        let committed = try encode([.record(makeRecord(1), position: position(1)), .commit(deviceCursor: nil)])
        let first = try encode([.record(makeRecord(1), position: position(1))])
        let next = try LogFormat.encode(.record(makeRecord(2), position: position(2)), maxBodyLength: maxBody)

        for length in 1 ..< next.count {
            let directory = try directory()
            try writeLog(committed + next.prefix(length), in: directory)
            let state = try await FileRecordStore(directory: directory).recover()
            XCTAssertEqual(state.nextPosition, position(2), "length \(length)")
            XCTAssertEqual(try logBytes(in: directory), committed, "length \(length)")
        }

        for cut in (LogFormat.fileHeader.count + 3) ..< first.count {
            let directory = try directory()
            try writeLog(Array(first.prefix(cut)), in: directory)
            let state = try await FileRecordStore(directory: directory).recover()
            XCTAssertEqual(state.nextPosition, position(1), "cut \(cut)")
            XCTAssertEqual(try logBytes(in: directory), LogFormat.fileHeader, "cut \(cut)")
        }
    }

    func testValidSnapshotWithLaterCheckpointAndBatch() async throws {
        let bytes = try encode([
            .snapshot(nextPosition: position(4), processedThrough: position(2), deviceCursor: cursorA),
            .record(makeRecord(3), position: position(3)),
            .commit(deviceCursor: nil),
            .checkpoint(processedThrough: position(3)),
            .record(makeRecord(4), position: position(4)),
            .commit(deviceCursor: cursorB),
        ])
        let directory = try directory()
        try writeLog(bytes, in: directory)
        let store = FileRecordStore(directory: directory)
        let state = try await store.recover()
        XCTAssertEqual(state, StoreState(deviceCursor: cursorB, processedThrough: position(3), nextPosition: position(5), pendingCount: 1))
        let items = try await store.entries(after: nil, limit: 10)
        XCTAssertEqual(items.map(\.position), [position(4)])
        let receipt = try await store.commit([.record(makeRecord(3))], deviceCursor: nil)
        XCTAssertEqual(receipt.duplicatesSkipped, 1)
    }

    func testInvalidSnapshotsAreCorruption() async throws {
        let snapshot = LogFormat.Entry.snapshot(nextPosition: position(4), processedThrough: position(2), deviceCursor: nil)
        let record3 = LogFormat.Entry.record(makeRecord(3), position: position(3))
        let commit = LogFormat.Entry.commit(deviceCursor: nil)

        try await assertCorrupted(encode([commit, snapshot, record3, commit]))
        try await assertCorrupted(encode([snapshot, record3, commit, snapshot, commit]))
        try await assertCorrupted(encode([snapshot, .record(makeRecord(4), position: position(4)), commit]))
        try await assertCorrupted(encode([snapshot, commit]))
        try await assertCorrupted(encode([snapshot, record3, .record(makeRecord(4), position: position(4)), commit]))
        try await assertCorrupted(encode([snapshot, record3]))
        try await assertCorrupted(encode([snapshot, record3]) + [UInt8](repeating: 0, count: 32))
        try await assertCorrupted(encode([snapshot, .checkpoint(processedThrough: position(2)), record3, commit]))
        try await assertCorrupted(encode([snapshot, record3, commit, .checkpoint(processedThrough: position(4))]))
        try await assertCorrupted(encode([snapshot, record3, commit, .checkpoint(processedThrough: position(1))]))
    }

    // MARK: - Faults

    private func assertFailedCompactionLeavesLogIntact(
        _ action: FaultAction,
        on operation: FaultPlan.Operation,
        call: Int,
        throws expected: StoreError,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let directory = try await preparedDirectory()
        let original = try logBytes(in: directory)
        let plan = FaultPlan()
        plan.inject(action, on: operation, call: call)
        let store = FileRecordStore(directory: directory, faultHook: plan.hook)
        _ = try await store.recover()

        await assertThrows(expected, file: file, line: line) { try await store.compact() }
        XCTAssertEqual(try logBytes(in: directory), original, file: file, line: line)
        XCTAssertFalse(temporaryLogExists(in: directory), file: file, line: line)

        let receipt = try await store.commit([.record(makeRecord(4))], deviceCursor: nil)
        XCTAssertEqual(receipt.lastPosition, position(4), file: file, line: line)
        try await store.compact()
        await store.simulateTermination()
        let state = try await FileRecordStore(directory: directory).recover()
        XCTAssertEqual(state, StoreState(deviceCursor: cursorB, processedThrough: position(2), nextPosition: position(5), pendingCount: 2), file: file, line: line)
    }

    func testFailuresBeforeRenameLeaveLogIntact() async throws {
        try await assertFailedCompactionLeavesLogIntact(.fail(errno: EIO), on: .read, call: 2, throws: .io(errno: EIO))
        try await assertFailedCompactionLeavesLogIntact(.fail(errno: EMFILE), on: .open, call: 2, throws: .io(errno: EMFILE))
        try await assertFailedCompactionLeavesLogIntact(.partialWrite(bytesWritten: 10, errno: ENOSPC), on: .write, call: 1, throws: .io(errno: ENOSPC))
        try await assertFailedCompactionLeavesLogIntact(.fail(errno: EIO), on: .sync, call: 2, throws: .io(errno: EIO))
        try await assertFailedCompactionLeavesLogIntact(.fail(errno: EIO), on: .rename, call: 1, throws: .io(errno: EIO))
    }

    func testTemporaryFileLeftByFailedCleanupIsRemovedByRecovery() async throws {
        let directory = try await preparedDirectory()
        let original = try logBytes(in: directory)
        let plan = FaultPlan()
        plan.inject(.fail(errno: ENOSPC), on: .write, call: 1)
        plan.inject(.fail(errno: EIO), on: .remove, call: 2)
        let store = FileRecordStore(directory: directory, faultHook: plan.hook)
        _ = try await store.recover()

        await assertThrows(.io(errno: ENOSPC)) { try await store.compact() }
        XCTAssertTrue(temporaryLogExists(in: directory))
        let receipt = try await store.commit([.record(makeRecord(4))], deviceCursor: nil)
        XCTAssertEqual(receipt.lastPosition, position(4))

        await store.simulateTermination()
        let reopened = FileRecordStore(directory: directory)
        _ = try await reopened.recover()
        XCTAssertFalse(temporaryLogExists(in: directory))
        XCTAssertEqual(Array(try logBytes(in: directory).prefix(original.count)), original)
    }

    func testRecoveryToleratesTemporaryFileCleanupFailure() async throws {
        let directory = try await preparedDirectory()
        let original = try logBytes(in: directory)
        try writeTemporaryLog([0x01, 0x02, 0x03], in: directory)
        let plan = FaultPlan()
        plan.inject(.fail(errno: EIO), on: .remove, call: 1)
        let store = FileRecordStore(directory: directory, faultHook: plan.hook)

        let state = try await store.recover()
        XCTAssertEqual(state, preparedState)
        XCTAssertTrue(temporaryLogExists(in: directory))
        XCTAssertEqual(try logBytes(in: directory), original)

        try await store.compact()
        XCTAssertFalse(temporaryLogExists(in: directory))
        await store.simulateTermination()
        let compactedState = try await FileRecordStore(directory: directory).recover()
        XCTAssertEqual(compactedState, preparedState)
    }

    func testDirectorySyncFailureAfterRenameIsFailStop() async throws {
        let directory = try await preparedDirectory()
        let plan = FaultPlan()
        plan.inject(.fail(errno: EIO), on: .syncDirectory, call: 2)
        let store = FileRecordStore(directory: directory, faultHook: plan.hook)
        _ = try await store.recover()

        await assertThrows(.io(errno: EIO)) { try await store.compact() }
        await assertThrows(.unavailable) { _ = try await store.recover() }
        await assertThrows(.unavailable) { _ = try await store.commit([.record(makeRecord(4))], deviceCursor: nil) }
        await assertThrows(.unavailable) { _ = try await store.entries(after: nil, limit: 1) }
        await assertThrows(.unavailable) { try await store.markProcessed(through: position(3)) }
        await assertThrows(.unavailable) { try await store.compact() }
        XCTAssertFalse(temporaryLogExists(in: directory))

        await store.simulateTermination()
        let reopened = FileRecordStore(directory: directory)
        let state = try await reopened.recover()
        XCTAssertEqual(state, preparedState)
        XCTAssertEqual(logEntries(try logBytes(in: directory)).first,
                       .snapshot(nextPosition: position(4), processedThrough: position(2), deviceCursor: cursorB))
        let items = try await reopened.entries(after: nil, limit: 10)
        XCTAssertEqual(items.map(\.position), [position(3)])
    }
}
