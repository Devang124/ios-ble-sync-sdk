//
//  FileRecordStoreRecoveryTests.swift
//  BLESyncSDK
//
//  Created by Devang on 05/12/26.
//

import XCTest
@testable import BLESyncSDK

final class FileRecordStoreRecoveryTests: XCTestCase {
    private let cursorA = Data([0xA1])
    private let cursorB = Data([0xB2])
    private let maxBody = LogFormat.defaultMaxBodyLength

    private var stateA: StoreState {
        StoreState(deviceCursor: cursorA, processedThrough: nil, nextPosition: position(3), pendingCount: 2)
    }

    private func directory() throws -> URL {
        let directory = try makeTemporaryDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    /// Writes batch A (records 1-2, cursor A) and batch B (record 3 and a loss marker, cursor B).
    /// Returns the full log and the log length after batch A.
    private func makeTwoBatchLog() async throws -> (bytes: [UInt8], endOfA: Int) {
        let directory = try directory()
        let store = FileRecordStore(directory: directory)
        _ = try await store.recover()
        _ = try await store.commit([.record(makeRecord(1)), .record(makeRecord(2))], deviceCursor: cursorA)
        let endOfA = try logBytes(in: directory).count
        _ = try await store.commit(
            [.record(makeRecord(3)), .recordsLost(DataLossReport(lastRecordBeforeLoss: makeRecord(3).id))],
            deviceCursor: cursorB
        )
        return (try logBytes(in: directory), endOfA)
    }

    private func recover(_ bytes: [UInt8]) async throws -> (state: StoreState, directory: URL) {
        let directory = try directory()
        try writeLog(bytes, in: directory)
        let state = try await FileRecordStore(directory: directory).recover()
        return (state, directory)
    }

    private func assertCorrupted(_ bytes: [UInt8], file: StaticString = #filePath, line: UInt = #line) async throws {
        let directory = try directory()
        try writeLog(bytes, in: directory)
        let store = FileRecordStore(directory: directory)
        await assertThrows(.corrupted, file: file, line: line) { _ = try await store.recover() }
        XCTAssertEqual(try logBytes(in: directory), bytes, "Corrupted log must not be modified", file: file, line: line)
        await assertThrows(.notRecovered, file: file, line: line) { _ = try await store.entries(after: nil, limit: 1) }
    }

    func testCrashAtEveryOffsetOfLastBatch() async throws {
        let (full, endOfA) = try await makeTwoBatchLog()
        for cut in endOfA ..< full.count {
            let (state, directory) = try await recover(Array(full.prefix(cut)))
            XCTAssertEqual(state, stateA, "cut at \(cut)")
            XCTAssertEqual(try logBytes(in: directory).count, endOfA, "cut at \(cut)")
        }

        let (state, directory) = try await recover(full)
        XCTAssertEqual(state, StoreState(deviceCursor: cursorB, processedThrough: nil, nextPosition: position(5), pendingCount: 4))
        XCTAssertEqual(try logBytes(in: directory), full)
    }

    func testRecoveredStoreContinuesAfterTruncatedTail() async throws {
        let (full, endOfA) = try await makeTwoBatchLog()
        let directory = try directory()
        try writeLog(Array(full.prefix(endOfA + 20)), in: directory)
        let store = FileRecordStore(directory: directory)
        _ = try await store.recover()
        let receipt = try await store.commit([.record(makeRecord(9))], deviceCursor: nil)
        XCTAssertEqual(receipt.lastPosition, position(3))
        let items = try await store.entries(after: nil, limit: 10)
        XCTAssertEqual(items.map(\.content), [.record(makeRecord(1)), .record(makeRecord(2)), .record(makeRecord(9))])
    }

    func testZeroFilledTailIsTruncated() async throws {
        let (full, endOfA) = try await makeTwoBatchLog()
        let bytes = Array(full.prefix(endOfA)) + [UInt8](repeating: 0, count: 4096)
        let (state, directory) = try await recover(bytes)
        XCTAssertEqual(state, stateA)
        XCTAssertEqual(try logBytes(in: directory).count, endOfA)
    }

    func testCompleteEntriesWithoutCommitMarkerAreDiscarded() async throws {
        let (full, endOfA) = try await makeTwoBatchLog()
        let orphan = try LogFormat.encode(.record(makeRecord(3), position: position(3)), maxBodyLength: maxBody)
        let (state, directory) = try await recover(Array(full.prefix(endOfA)) + orphan)
        XCTAssertEqual(state, stateA)
        XCTAssertEqual(try logBytes(in: directory).count, endOfA)
    }

    func testCorruptionIsReportedAndFileIsLeftUntouched() async throws {
        let (full, _) = try await makeTwoBatchLog()

        var flippedMarker = full
        flippedMarker[full.count - LogFormat.checksumLength - 1] ^= 0x01
        try await assertCorrupted(flippedMarker)

        var flippedMiddle = full
        flippedMiddle[LogFormat.fileHeader.count + LogFormat.frameHeaderLength + 2] ^= 0x01
        try await assertCorrupted(flippedMiddle)

        try await assertCorrupted(full + [0x13, 0x37, 0x00])

        let unknownKind: [UInt8] = {
            var frame: [UInt8] = [0xE5, 0xB1, 0x09, 0, 0, 0, 0]
            let crc = CRC32.checksum(frame[2...])
            frame += (0 ..< 4).map { UInt8(truncatingIfNeeded: crc >> (8 * $0)) }
            return frame
        }()
        try await assertCorrupted(full + unknownKind)

        var badHeader = full
        badHeader[0] = 0x00
        try await assertCorrupted(badHeader)
        try await assertCorrupted([0x42, 0x4C, 0x53, 0x58])
    }

    func testSequencingViolationsAreCorruption() async throws {
        let (full, endOfA) = try await makeTwoBatchLog()
        let prefix = Array(full.prefix(endOfA))
        let commit = try LogFormat.encode(.commit(deviceCursor: nil), maxBodyLength: maxBody)

        let gap = try LogFormat.encode(.record(makeRecord(7), position: position(7)), maxBodyLength: maxBody)
        try await assertCorrupted(prefix + gap + commit)

        let replay = try LogFormat.encode(.record(makeRecord(1), position: position(1)), maxBodyLength: maxBody)
        try await assertCorrupted(prefix + replay + commit)

        let beyondEnd = try LogFormat.encode(.checkpoint(processedThrough: position(3)), maxBodyLength: maxBody)
        try await assertCorrupted(prefix + beyondEnd)

        let insideBatch = try LogFormat.encode(.checkpoint(processedThrough: position(1)), maxBodyLength: maxBody)
        let pending = try LogFormat.encode(.record(makeRecord(3), position: position(3)), maxBodyLength: maxBody)
        try await assertCorrupted(prefix + pending + insideBatch + commit)
    }

    func testShortOrEmptyFileIsInitialized() async throws {
        for bytes in [[], Array(LogFormat.fileHeader.prefix(3)), [UInt8](repeating: 0, count: 5)] {
            let (state, directory) = try await recover(bytes)
            XCTAssertEqual(state, StoreState(deviceCursor: nil, processedThrough: nil, nextPosition: position(1), pendingCount: 0))
            XCTAssertEqual(try logBytes(in: directory), LogFormat.fileHeader)
        }
    }

    func testDurableCheckpointFollowsSynchronization() async throws {
        let directory = try directory()
        let store = FileRecordStore(directory: directory)
        _ = try await store.recover()
        _ = try await store.commit([.record(makeRecord(1)), .record(makeRecord(2))], deviceCursor: nil)
        _ = try await store.entries(after: nil, limit: 2)

        try await store.markProcessed(through: position(2))
        let actual1 = try await store.recover().processedThrough
        XCTAssertEqual(actual1, position(2))
        let durableBeforeSync = await store.durableProcessedThrough
        XCTAssertNil(durableBeforeSync)

        let copy = try self.directory()
        try writeLog(try logBytes(in: directory), in: copy)
        let reopenedBeforeSync = FileRecordStore(directory: copy)
        let actual2 = try await reopenedBeforeSync.recover().processedThrough
        XCTAssertEqual(actual2, position(2))
        let durableAfterRecovery = await reopenedBeforeSync.durableProcessedThrough
        XCTAssertEqual(durableAfterRecovery, position(2))

        _ = try await store.commit([.record(makeRecord(3))], deviceCursor: nil)
        let durableAfterCommit = await store.durableProcessedThrough
        XCTAssertEqual(durableAfterCommit, position(2))
    }

    func testLostCheckpointRedeliversItems() async throws {
        let directory = try directory()
        let store = FileRecordStore(directory: directory)
        _ = try await store.recover()
        _ = try await store.commit([.record(makeRecord(1)), .record(makeRecord(2))], deviceCursor: nil)
        let committed = try logBytes(in: directory)
        _ = try await store.entries(after: nil, limit: 2)
        try await store.markProcessed(through: position(2))
        XCTAssertGreaterThan(try logBytes(in: directory).count, committed.count)

        let (state, recoveredDirectory) = try await recover(committed)
        XCTAssertNil(state.processedThrough)
        let reopened = FileRecordStore(directory: recoveredDirectory)
        _ = try await reopened.recover()
        let actual = try await reopened.entries(after: nil, limit: 5).map(\.position)
        XCTAssertEqual(actual, [position(1), position(2)])
    }

    func testEmptyCommitWithoutCursorWritesNothing() async throws {
        let directory = try directory()
        let store = FileRecordStore(directory: directory)
        _ = try await store.recover()
        _ = try await store.commit([.record(makeRecord(1))], deviceCursor: nil)
        let before = try logBytes(in: directory)
        _ = try await store.commit([], deviceCursor: nil)
        _ = try await store.commit([.record(makeRecord(1))], deviceCursor: nil)
        XCTAssertEqual(try logBytes(in: directory), before)
    }
}
